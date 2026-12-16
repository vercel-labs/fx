//! What an agent lends the `fx mcp call` bridge
//! (`src/core/tool_bridge/bridge.zig`) for its whole life: a permission
//! check and an MCP call built from the agent's state at the moment of each
//! request. A shell command's `fx mcp call` therefore meets the same rules,
//! prompt, automatic review, and MCP access as a direct call the same agent
//! makes then, a subagent included, whether or not a shell call follows the
//! command or a turn runs.
//!
//! The surface that owns the agent (the terminal app, an ACP session,
//! `fx ask`, a subagent's run) makes its `AgentCapability`, and the bridge
//! opens one `Capability` for each request.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const types = @import("../shared/types.zig");
const edit_blocks = @import("edit_blocks.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

/// Where the bridge exists. Elsewhere a command's `fx mcp call` finds no
/// shell call, and the model is not told about it.
pub const supported = switch (builtin.target.os.tag) {
    .linux, .macos => true,
    else => false,
};

/// The largest MCP result a bridge call returns: the MCP client's own limit
/// on one message (`src/mcp/io/limits.zig` `max_message_bytes`). One limit
/// for an item and for the call: a result within it comes whole, and one
/// over it comes as `too_large`, never cut.
pub const max_result_bytes: usize = 16 * 1024 * 1024;

/// fx tool's text when fx cannot take a tool call from this command: outside a
/// bash program, experimental.bash_tool off, or after the bash call returns.
pub const file_tool_unavailable_text = "fx tool: it works only inside a program that fx's bash tool started, with experimental.bash_tool on, before that bash call returns.";

/// fx tool's text when fx cannot review a change: the bash call that ran this
/// program has returned, or fx's bash tool did not start it. Nothing changed.
pub const file_change_unreviewable_text = "fx tool: fx cannot review this change because the bash call that ran this program has returned, or fx's bash tool did not start this program. Nothing changed.";

pub const Authorization = union(enum) {
    /// The check allowed the call, for the tool definition it checked. `prepared`
    /// is what the handler keeps for the call step: a file change's authority,
    /// owned by the handler; null for an MCP call.
    allow: struct { binding: ?types.McpToolBinding = null, prepared: ?*anyopaque = null },
    /// Why not, for the client: a denial, a held review, or an unknown tool.
    deny: []const u8,
    /// The check needs a person, and none can answer until a turn of the
    /// agent starts: an editor that asks only in a prompt turn, or a
    /// subagent whose parent answers only in the subagent's turn.
    needs_turn,
};

/// `fx tool edit PATH`: one or more SEARCH/REPLACE blocks for one file.
pub const EditRequest = struct {
    path: []const u8,
    blocks: []const edit_blocks.Edit,
};

/// `fx tool write PATH`: the whole content of one file.
pub const WriteRequest = struct {
    path: []const u8,
    content: []const u8,
};

/// A file change a bridge command asks for. It runs as the agent's own
/// `edit_file` or `write_file` call would.
pub const FileRequest = union(enum) {
    edit: EditRequest,
    write: WriteRequest,
};

/// Mirrors `reports.Rule` in `src/core/subagent/reports.zig`. The bridge module
/// may not import subagent code, so `src/core/tooling/bash_tool_requests.zig` checks
/// at compile time that both enums have the same fields in the same order.
pub const AgentReport = enum {
    final,
    every_turn,
    never,

    pub fn name(self: AgentReport) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?AgentReport {
        if (std.mem.eql(u8, raw, "final")) return .final;
        if (std.mem.eql(u8, raw, "every_turn")) return .every_turn;
        if (std.mem.eql(u8, raw, "never")) return .never;
        return null;
    }
};

pub const SkillOpenRequest = struct {
    name: []const u8,
    resource: ?[]const u8 = null,
};

pub const AgentMessageRequest = struct {
    agent: []const u8,
    message: []const u8,
    instructions: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    report: ?AgentReport = null,
};

/// The most domain filters a web search takes of each kind.
pub const max_domain_filters: usize = 32;

/// `fx tool web URL`: fetch one page, as the `web_fetch` tool does.
pub const WebFetchRequest = struct {
    url: []const u8,
};

/// `fx tool search QUERY`: search the web, as the `web_search` tool does. At most
/// one of the two domain lists is non-empty, since the tool takes one filter kind.
pub const WebSearchRequest = struct {
    query: []const u8,
    allowed_domains: []const []const u8 = &.{},
    blocked_domains: []const []const u8 = &.{},
};

/// The fewest and the most options an `fx tool ask` question offers, as the question tool takes them.
pub const min_ask_options: usize = 2;
pub const max_ask_options: usize = 6;

/// `fx tool ask QUESTION --option=LABEL...`: one question with its answers, as the ask_user_question tool asks it.
pub const AskRequest = struct {
    question: []const u8,
    options: []const []const u8,
};

/// `fx tool view PATH`: attach one image file, as the read_file tool attaches it.
pub const ViewRequest = struct {
    path: []const u8,
};

pub const BashToolRequest = union(enum) {
    skill_list,
    skill_open: SkillOpenRequest,
    agent_message: AgentMessageRequest,
    agent_wait,
    agent_status: ?[]const u8,
    agent_stop: []const u8,
    agent_close: []const u8,
    web_fetch: WebFetchRequest,
    web_search: WebSearchRequest,
    view: ViewRequest,
    ask: AskRequest,
    tty_start: TtyStartRequest,
    tty_send: TtySendRequest,
    tty_stop: TtyStopRequest,
};

/// `fx tool tty start CMD`: the command, and the directory it runs in, resolved by the CLI.
pub const TtyStartRequest = struct {
    command: []const u8,
    cwd: []const u8,
};

/// `fx tool tty send ID KEYS`: the bytes to type into a running terminal session. Empty keys
/// send nothing and return the screen.
pub const TtySendRequest = struct {
    session_id: []const u8,
    keys: []const u8,
};

/// `fx tool tty stop ID`: stop a running terminal session.
pub const TtyStopRequest = struct {
    session_id: []const u8,
};

/// How a call ended. `busy`: its MCP server already ran as many calls as it
/// takes at once for all of `roomWaitMs`, so the call was never sent, or its
/// target is held by another call.
/// `too_large`: the tool ran, and its answer was larger than fx takes from
/// one call (`max_result_bytes`); fx kept none of it.
pub const CallStatus = enum { ok, tool_error, failed, busy, too_large };

/// How long a request may wait for room: in the bridge's queue for a call in
/// flight, and then on its MCP server.
pub const room_wait_ms: u32 = 120_000;

/// `room_wait_ms`, or a shorter wait that `FX_TEST_MCP_CALL_ROOM_WAIT_MS`
/// names in milliseconds, for a test.
pub fn roomWaitMs() u32 {
    return parseRoomWaitMs(io_mod.getenv("FX_TEST_MCP_CALL_ROOM_WAIT_MS"));
}

fn parseRoomWaitMs(text: ?[]const u8) u32 {
    const value = text orelse return room_wait_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return room_wait_ms;
    return if (ms > 0) ms else room_wait_ms;
}

/// Says how long `ms` is: in minutes or seconds when it is a whole number of
/// them, else in milliseconds.
pub fn formatWait(ms: u32, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    if (ms % 60_000 == 0) return fmt_rt.print(writer, "{d} minute{s}", .{ ms / 60_000, if (ms == 60_000) "" else "s" });
    if (ms % 1000 == 0) return fmt_rt.print(writer, "{d} s", .{ms / 1000});
    return fmt_rt.print(writer, "{d} ms", .{ms});
}

pub const CallOutcome = struct {
    status: CallStatus,
    /// The tool's data for `ok` and `tool_error`, or what failed.
    bytes: []const u8,
    /// A one-line diagnostic for stderr, set only by a handler that has one.
    notice: ?[]const u8 = null,
};

/// A question about the MCP tools themselves: `fx mcp call list`, `search`,
/// and `help`. It reads tool metadata only, as the agent's own toolbox
/// search does, so it needs no permission check; it sees only
/// the tools the agent may use.
pub const Lookup = union(enum) {
    /// Every tool of the named server.
    list: []const u8,
    /// The tools that best match a query.
    search: []const u8,
    /// One tool's arguments and description.
    help: []const u8,
};

/// Where a call's row shows: the group of the shell call that follows its
/// command, as a direct call's row shows in its own. A call made while no
/// shell call follows shows no row.
pub const RowTarget = struct {
    shell_call: types.ToolLifecycleId,
    group: ?types.ToolPresentationGroupId = null,
};

var next_agent_id: std.atomic.Value(u32) = .init(1);

/// A new agent's id, unique in this process and never reused, so a turn of
/// an agent that ended can never wake another's requests.
pub fn nextAgentId() u32 {
    return next_agent_id.fetchAdd(1, .monotonic);
}

/// What an agent lends the bridge for its life. `context` outlives every
/// command the agent runs, and so every registration that holds this; an
/// agent that ends before its commands, such as an ACP session that closes,
/// fails each later open with `error.AgentEnded`.
pub const AgentCapability = struct {
    context: *anyopaque,
    /// From `nextAgentId`.
    id: u32,
    /// Builds the permission check and call one request uses, from the
    /// agent's state now. Valid until `arena` is freed. Allocates in `arena`.
    open_fn: *const fn (context: *anyopaque, arena: Allocator, opening: Opening) anyerror!Capability,

    pub fn open(self: AgentCapability, arena: Allocator, opening: Opening) anyerror!Capability {
        return self.open_fn(self.context, arena, opening);
    }
};

/// Where a bash program's `fx tool view` images go: the bridge adds each one as
/// its request reads it, on the request's own thread, while the program waits.
/// The bash tool's call implements it and takes the images when the program ends.
pub const ImageSink = struct {
    context: *anyopaque,
    add_fn: *const fn (context: *anyopaque, data: []const u8, mime_type: []const u8) anyerror!void,

    pub fn add(self: ImageSink, data: []const u8, mime_type: []const u8) anyerror!void {
        return self.add_fn(self.context, data, mime_type);
    }
};

/// The images a bash program's `fx tool view` requests add. The bridge's registration of the
/// program owns them, so they outlive the bash call that started the program: a shell call that
/// follows the program takes them when it returns (`take_fn`). The bridge only holds the owner;
/// the bash tool implements it, and `destroy_fn` runs when the registration ends.
pub const ImageOwner = struct {
    context: *anyopaque,
    sink: ImageSink,
    take_fn: *const fn (context: *anyopaque, alloc: std.mem.Allocator) anyerror![]types.ToolImage,
    pending_fn: *const fn (context: *anyopaque) usize,
    destroy_fn: *const fn (context: *anyopaque) void,
};

/// Makes the owner of one bash program's images, when the program registers with the bridge.
pub const ImageOwnerFactory = struct {
    context: *anyopaque,
    create_fn: *const fn (context: *anyopaque) anyerror!ImageOwner,

    pub fn create(self: ImageOwnerFactory) anyerror!ImageOwner {
        return self.create_fn(self.context);
    }
};

/// What one request's open is given besides the agent.
pub const Opening = struct {
    /// The agent's id, so an agent that serves several in turn, such as an
    /// ACP server's sessions, can tell an ended one.
    agent_id: u32,
    /// Where the call's row shows; null while no shell call follows.
    row: ?RowTarget = null,
    /// The user's requests as the turn that started the command saw them,
    /// which automatic review trusts as a direct call in that turn would.
    root_user_intent_context: []const u8 = "",
    /// Set when the agent ends (`mcp_call_bridge.agentEnded`): the check
    /// stops its automatic review and its prompt, so the agent's end, which
    /// waits for the request, does not wait for them.
    cancel: ?*std.atomic.Value(bool) = null,
    /// Whether the request's command is a bash tool program, which may change
    /// files through `fx tool` (`Facts.file_ops`).
    file_ops: bool = false,
    /// The total of the command's bridged searches, which the bash call reads
    /// when its program ends. Null when no bash call takes the usage.
    usage: ?*UsageTotal = null,
    /// Where the request's `fx tool view` images go, for a bash tool program
    /// (`Facts.images`). Null for every other command.
    images: ?ImageSink = null,
};

/// The usage a bash program's bridged searches spent, summed as each one
/// finishes. The bridge serves each request on its own thread, so each add
/// takes the lock.
pub const UsageTotal = struct {
    lock: std.Io.Mutex = .init,
    total: ?types.ToolUsage = null,

    pub fn add(self: *UsageTotal, spent: types.ToolUsage) void {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.total = sumUsage(self.total, spent);
    }

    pub fn read(self: *UsageTotal) ?types.ToolUsage {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.total;
    }
};

/// The sum of two usage totals, where a null one counts as nothing.
pub fn sumUsage(total: ?types.ToolUsage, spent: types.ToolUsage) types.ToolUsage {
    var sum = total orelse types.ToolUsage{};
    sum.input_tokens += spent.input_tokens;
    sum.output_tokens += spent.output_tokens;
    sum.web_search_requests += spent.web_search_requests;
    return sum;
}

test "a usage total sums its adds, and reads nothing until one" {
    var total: UsageTotal = .{};
    try std.testing.expect(total.read() == null);
    total.add(.{ .input_tokens = 5, .output_tokens = 7, .web_search_requests = 1 });
    total.add(.{ .input_tokens = 2, .output_tokens = 3 });
    const sum = total.read().?;
    try std.testing.expectEqual(@as(u64, 7), sum.input_tokens);
    try std.testing.expectEqual(@as(u64, 10), sum.output_tokens);
    try std.testing.expectEqual(@as(u32, 1), sum.web_search_requests);
}

/// The permission check and call of one request, as `AgentCapability.open`
/// built them.
pub const Capability = struct {
    context: *anyopaque,
    /// Decides `tool` with `arguments_json` as call `request_id`. May prompt
    /// the user and block until they answer, or answer `needs_turn` when no
    /// one can now. Allocates in `arena`.
    authorize_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        request_id: []const u8,
        tool: []const u8,
        arguments_json: []const u8,
    ) anyerror!Authorization,
    /// Decides a file change as `file` with call `request_id`. Like
    /// `authorize_fn`, it may prompt. Allocates in `arena`.
    authorize_file_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        request_id: []const u8,
        file: FileRequest,
    ) anyerror!Authorization = null,
    /// Decides a bash-tool operation (`fx tool skill`, `fx tool agent`). Null
    /// on registrations that do not run under `experimental.bash_tool`.
    authorize_bash_tool_fn: ?*const fn (
        context: *anyopaque,
        arena: Allocator,
        request_id: []const u8,
        operation: BashToolRequest,
    ) anyerror!Authorization = null,
    /// Runs an allowed call. Setting `cancel` cancels it, and the call still
    /// returns. For a file change, `allowed.prepared` names the change and the
    /// tool and arguments are empty. Allocates in `arena`.
    call_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        request_id: []const u8,
        tool: []const u8,
        arguments_json: []const u8,
        allowed: @FieldType(Authorization, "allow"),
        cancel: *std.atomic.Value(bool),
    ) anyerror!CallOutcome,
    /// Answers a lookup with text for the command: `ok`, or `failed` with
    /// why. Setting `cancel` ends it early. Allocates in `arena`.
    lookup_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        lookup: Lookup,
        cancel: *std.atomic.Value(bool),
    ) anyerror!CallOutcome,

    pub fn authorize(self: Capability, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) anyerror!Authorization {
        return self.authorize_fn(self.context, arena, request_id, tool, arguments_json);
    }

    pub fn authorizeFile(self: Capability, arena: Allocator, request_id: []const u8, file: FileRequest) anyerror!Authorization {
        const handler = self.authorize_file_fn orelse return .{ .deny = file_tool_unavailable_text };
        return handler(self.context, arena, request_id, file);
    }

    pub fn authorizeBashTool(self: Capability, arena: Allocator, request_id: []const u8, operation: BashToolRequest) anyerror!Authorization {
        const handler = self.authorize_bash_tool_fn orelse return .{ .deny = file_tool_unavailable_text };
        return handler(self.context, arena, request_id, operation);
    }

    pub fn call(self: Capability, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8, allowed: @FieldType(Authorization, "allow"), cancel: *std.atomic.Value(bool)) anyerror!CallOutcome {
        return self.call_fn(self.context, arena, request_id, tool, arguments_json, allowed, cancel);
    }

    pub fn lookup(self: Capability, arena: Allocator, question: Lookup, cancel: *std.atomic.Value(bool)) anyerror!CallOutcome {
        return self.lookup_fn(self.context, arena, question, cancel);
    }
};

test "the room wait is 2 minutes unless a test names a positive one" {
    try std.testing.expectEqual(room_wait_ms, parseRoomWaitMs(null));
    try std.testing.expectEqual(@as(u32, 250), parseRoomWaitMs("250"));
    try std.testing.expectEqual(room_wait_ms, parseRoomWaitMs("0"));
    try std.testing.expectEqual(room_wait_ms, parseRoomWaitMs("soon"));
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try formatWait(room_wait_ms, &writer);
    try std.testing.expectEqualStrings("2 minutes", writer.buffered());
}
