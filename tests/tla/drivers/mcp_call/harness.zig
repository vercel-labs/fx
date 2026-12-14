//! A JSON-lines shell around the real `fx mcp call` bridge core, for the Bun
//! drivers.
//!
//! Built from `src/core/tool_bridge/core.zig` (or a planted-bug copy of it)
//! as the `mcp_call` module. `--capacity N` sets the calls in flight at once
//! and `--entries M` the requests the core holds at once, as MaxInFlight and
//! MaxEntries do in the model. On start it prints the core's zero state. Then
//! it reads one event per line and prints one line per event:
//!
//!   in:  {"event":"started","token":"t1"}
//!        {"event":"owner_added","owner":"child","token":"t2","agent":"a2","session":"s2"}
//!        {"event":"turn_started","agent":"a2"}
//!        {"event":"request","token":"t1","version":1}
//!        {"event":"context_request","token":"t2","version":1,"op":"info"}
//!        {"event":"authorized","id":0,"decision":"needs_turn"}
//!        {"event":"call_finished","id":0,"outcome":"ok"}
//!        {"event":"queue_timeout","id":1}
//!        {"event":"turn_wait_timeout","id":1}
//!   out: {"state":{"open":true,"next":1,"registered":[...],"turning":[...],"entries":[...],"statuses":{"main":0,"child":1}},"out":[...]}
//!
//! `state` is `mcp_call.abstract`, and `out` is the effects `step` returned,
//! in the spec's record shapes. The harness is a shell: it maps the model's
//! names for owners, agents, sessions, and tokens onto the core's ids and 32-byte tokens
//! and back, and holds the state between lines. The bridge's own owner acts
//! for agent a1, as in the model. A crash is the driver killing this process.
const std = @import("std");
const mcp_call = @import("mcp_call");

const Input = struct {
    event: []const u8,
    token: ?[]const u8 = null,
    owner: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    session: ?[]const u8 = null,
    version: ?u32 = null,
    id: ?u64 = null,
    decision: ?mcp_call.Decision = null,
    outcome: ?mcp_call.Outcome = null,
    delivered: ?bool = null,
    op: ?mcp_call.ContextOp = null,
};

const RegisteredJson = struct { owner: []const u8, token: []const u8, agent: []const u8, session: []const u8 };
const EntryJson = struct { id: u64, owner: []const u8, stage: mcp_call.Stage };
/// How many statuses each owner holds, as the model's `statuses`: 0 or 1.
const StatusesJson = struct { main: u8 = 0, child: u8 = 0 };
const StateJson = struct {
    open: bool,
    next: u64,
    registered: []const RegisteredJson,
    turning: []const []const u8,
    entries: []const EntryJson,
    statuses: StatusesJson,
};
const EffectJson = struct {
    kind: []const u8,
    id: ?u64 = null,
    owner: ?[]const u8 = null,
    reason: ?mcp_call.Refusal = null,
    outcome: ?mcp_call.ReplyOutcome = null,
    what: ?mcp_call.Drop = null,
    op: ?mcp_call.ContextOp = null,
    session: ?[]const u8 = null,
    agent: ?[]const u8 = null,
};
const Line = struct { state: StateJson, out: []const EffectJson };

const token_names = [_][]const u8{ "t1", "t2", "forged" };

fn token(name: []const u8) error{InvalidToken}!mcp_call.Token {
    for (token_names, 0..) |known, index| {
        if (std.mem.eql(u8, known, name)) return @splat(@as(u8, @intCast(0x11 * (index + 1))));
    }
    return error.InvalidToken;
}

fn tokenName(value: mcp_call.Token) []const u8 {
    for (token_names) |name| {
        const known = token(name) catch continue;
        if (std.mem.eql(u8, &known, &value)) return name;
    }
    return "unknown";
}

fn owner(name: []const u8) error{InvalidOwner}!mcp_call.OwnerId {
    if (std.mem.eql(u8, name, "main")) return .main;
    if (std.mem.eql(u8, name, "child")) return @fromBackingInt(1);
    return error.InvalidOwner;
}

fn ownerName(id: mcp_call.OwnerId) []const u8 {
    return if (id == .main) "main" else "child";
}

fn agent(name: []const u8) error{InvalidAgent}!mcp_call.AgentId {
    if (std.mem.eql(u8, name, "a1")) return @fromBackingInt(1);
    if (std.mem.eql(u8, name, "a2")) return @fromBackingInt(2);
    return error.InvalidAgent;
}

fn agentName(id: mcp_call.AgentId) []const u8 {
    return switch (@backingInt(id)) {
        1 => "a1",
        2 => "a2",
        else => "unknown",
    };
}

fn session(name: []const u8) error{InvalidSession}!mcp_call.SessionId {
    if (std.mem.eql(u8, name, "s1")) return @fromBackingInt(1);
    if (std.mem.eql(u8, name, "s2")) return @fromBackingInt(2);
    return error.InvalidSession;
}

fn sessionName(id: mcp_call.SessionId) []const u8 {
    return switch (@backingInt(id)) {
        1 => "s1",
        2 => "s2",
        else => "unknown",
    };
}

const InputError = error{ InvalidEvent, InvalidToken, InvalidOwner, InvalidAgent, InvalidSession };

fn need(comptime T: type, value: ?T) InputError!T {
    return value orelse error.InvalidEvent;
}

fn event(input: Input) InputError!mcp_call.Event {
    const name = input.event;
    if (std.mem.eql(u8, name, "started")) return .{ .started = .{
        .token = try token(try need([]const u8, input.token)),
        .agent = try agent(input.agent orelse "a1"),
    } };
    if (std.mem.eql(u8, name, "stopped")) return .stopped;
    if (std.mem.eql(u8, name, "owner_added")) return .{ .owner_added = .{
        .owner = try owner(try need([]const u8, input.owner)),
        .token = try token(try need([]const u8, input.token)),
        .agent = try agent(try need([]const u8, input.agent)),
        .session = try session(try need([]const u8, input.session)),
    } };
    if (std.mem.eql(u8, name, "owner_removed")) return .{ .owner_removed = try owner(try need([]const u8, input.owner)) };
    if (std.mem.eql(u8, name, "turn_started")) return .{ .turn_started = try agent(try need([]const u8, input.agent)) };
    if (std.mem.eql(u8, name, "turn_ended")) return .{ .turn_ended = try agent(try need([]const u8, input.agent)) };
    if (std.mem.eql(u8, name, "request")) return .{ .request = .{
        .token = try token(try need([]const u8, input.token)),
        .version = try need(u32, input.version),
    } };
    if (std.mem.eql(u8, name, "context_request")) return .{ .context_request = .{
        .token = try token(try need([]const u8, input.token)),
        .version = try need(u32, input.version),
        .op = try need(mcp_call.ContextOp, input.op),
    } };
    const id: mcp_call.RequestId = @fromBackingInt(try need(u64, input.id));
    if (std.mem.eql(u8, name, "authorized")) return .{ .authorized = .{ .id = id, .decision = try need(mcp_call.Decision, input.decision) } };
    if (std.mem.eql(u8, name, "call_finished")) return .{ .call_finished = .{ .id = id, .outcome = try need(mcp_call.Outcome, input.outcome) } };
    if (std.mem.eql(u8, name, "reply_done")) return .{ .reply_done = .{ .id = id, .delivery = if (try need(bool, input.delivered)) .delivered else .lost } };
    if (std.mem.eql(u8, name, "client_gone")) return .{ .client_gone = id };
    if (std.mem.eql(u8, name, "queue_timeout")) return .{ .queue_timeout = id };
    if (std.mem.eql(u8, name, "turn_wait_timeout")) return .{ .turn_wait_timeout = id };
    return error.InvalidEvent;
}

fn effectJson(effect: mcp_call.Effect) EffectJson {
    return switch (effect) {
        .refuse => |reason| .{ .kind = "refuse", .reason = reason },
        .authorize => |work| .{ .kind = "authorize", .id = @backingInt(work.id), .owner = ownerName(work.owner) },
        .call => |work| .{ .kind = "call", .id = @backingInt(work.id), .owner = ownerName(work.owner) },
        .withdraw => |id| .{ .kind = "withdraw", .id = @backingInt(id) },
        .cancel => |id| .{ .kind = "cancel", .id = @backingInt(id) },
        .reply => |reply| .{ .kind = "reply", .id = @backingInt(reply.id), .outcome = reply.outcome },
        .log => |log| .{ .kind = "log", .id = @backingInt(log.id), .what = log.drop },
        .answer => |answer| .{ .kind = "answer", .op = answer.op, .owner = ownerName(answer.owner), .session = sessionName(answer.session), .agent = agentName(answer.agent) },
    };
}

fn writeLine(writer: *std.Io.Writer, state: *const mcp_call.State, effects: []const mcp_call.Effect) !void {
    const view = mcp_call.abstract(state);
    var registered: [mcp_call.max_owners]RegisteredJson = undefined;
    for (view.owners(), 0..) |registration, index| registered[index] = .{
        .owner = ownerName(registration.id),
        .token = tokenName(registration.token),
        .agent = agentName(registration.agent),
        .session = sessionName(registration.session),
    };
    var statuses: StatusesJson = .{};
    for (view.owners()) |registration| {
        if (!registration.status) continue;
        if (registration.id == .main) statuses.main = 1 else statuses.child = 1;
    }
    var turning: [mcp_call.max_owners][]const u8 = undefined;
    for (view.turning(), 0..) |id, index| turning[index] = agentName(id);
    var entries: [mcp_call.max_entries]EntryJson = undefined;
    for (view.entries(), 0..) |entry, index| entries[index] = .{ .id = @backingInt(entry.id), .owner = ownerName(entry.owner), .stage = entry.stage };
    var out: [mcp_call.max_effects]EffectJson = undefined;
    for (effects, 0..) |effect, index| out[index] = effectJson(effect);
    const line: Line = .{
        .state = .{ .open = view.open, .next = view.next, .registered = registered[0..view.owners().len], .turning = turning[0..view.turning().len], .entries = entries[0..view.entries().len], .statuses = statuses },
        .out = out[0..effects.len],
    };
    try std.json.Stringify.value(line, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeByte('\n');
    try writer.flush();
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const args = try init.minimal.args.toSlice(arena_state.allocator());
    var capacity: u8 = mcp_call.default_capacity;
    var entry_limit: u8 = mcp_call.max_entries;
    var index: usize = 1;
    while (index + 1 < args.len) : (index += 2) {
        const value = try std.fmt.parseInt(u8, args[index + 1], 10);
        if (std.mem.eql(u8, args[index], "--capacity")) {
            capacity = value;
        } else if (std.mem.eql(u8, args[index], "--entries")) {
            entry_limit = value;
        } else return error.InvalidArgument;
    }

    var in_buffer: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buffer);
    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buffer);

    var state = mcp_call.State.init(capacity, entry_limit);
    try writeLine(&stdout.interface, &state, &.{});
    while (try stdin.interface.takeDelimiter('\n')) |raw| {
        const text = std.mem.trim(u8, raw, " \r\t");
        if (text.len == 0) continue;
        const parsed = try std.json.parseFromSlice(Input, alloc, text, .{});
        defer parsed.deinit();
        const out = mcp_call.step(&state, try event(parsed.value));
        try writeLine(&stdout.interface, &state, out.effects());
    }
}
