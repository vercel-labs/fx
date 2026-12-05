//! The variables fx gives a program that its agent starts.
//!
//! This file owns every such name and the value each program gets
//! (`RULES.md` R1.8). Each place that starts a program for the agent takes
//! the list from here: a command's environment map through `apply`, and an
//! interactive terminal's shell, which a helper process starts, through the
//! startup text that `shell_resolver.buildBootstrap` writes from `variables`.
//!
//! Outside code imports only this file, and this file imports only `std`
//! (`scripts/check-child-env-boundary.sh`).

const std = @import("std");

/// Where the agent that starts a program runs. Slices are borrowed.
pub const Identity = struct {
    /// The chat the person sees: the session at the top of the agent's tree,
    /// the one `fx --resume` takes. Null when it has none, as `fx ask
    /// --no-save` has none.
    session_id: ?[]const u8 = null,
    /// A subagent's names below the chat, joined by `/`, as `fx session
    /// <id>/<agent>` takes them: `reviewer`, or `reviewer/helper` for the
    /// subagent that `reviewer` started. Null for the agent at the top.
    agent: ?[]const u8 = null,

    pub fn eql(self: Identity, other: Identity) bool {
        return optionalEql(self.session_id, other.session_id) and optionalEql(self.agent, other.agent);
    }

    /// A copy whose slices `alloc` owns; `free` releases it.
    pub fn dupe(self: Identity, alloc: std.mem.Allocator) std.mem.Allocator.Error!Identity {
        const session_id = if (self.session_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (session_id) |id| alloc.free(id);
        return .{
            .session_id = session_id,
            .agent = if (self.agent) |names| try alloc.dupe(u8, names) else null,
        };
    }

    /// Frees a copy that `dupe` made with `alloc`.
    pub fn free(self: Identity, alloc: std.mem.Allocator) void {
        if (self.session_id) |id| alloc.free(id);
        if (self.agent) |names| alloc.free(names);
    }
};

/// One variable fx gives a program. A value replaces any value the program
/// would inherit from fx's own environment; a null value removes the
/// inherited one, so an outer fx's value never passes through.
pub const Variable = struct {
    name: []const u8,
    value: ?[]const u8,
};

/// The variable that holds `Identity.session_id`.
pub const session_id_name = "FX_SESSION_ID";
/// The variable that holds `Identity.agent`.
pub const agent_name = "FX_AGENT";

/// Every variable a program of fx's agent gets, in the order a shell sets them.
/// The values borrow from `identity`.
pub fn variables(identity: Identity) [3]Variable {
    return .{
        // Tells a program that fx's agent started it. fx reads the same name to
        // tell its own agent from another one (`hooks_host/trust.zig` `refusedForAgent`).
        .{ .name = "AI_AGENT", .value = "fx" },
        .{ .name = session_id_name, .value = nonEmpty(identity.session_id) },
        .{ .name = agent_name, .value = nonEmpty(identity.agent) },
    };
}

/// The target `fx session` reads for `identity`: `<session>` for the agent at
/// the top, `<session>/<names>` for a subagent. Null when it names no session.
/// `error.InvalidSessionId` when the session id holds a `/`, which `fx
/// session` would read as the start of the names. The caller owns the result.
pub fn sessionTarget(alloc: std.mem.Allocator, identity: Identity) error{ OutOfMemory, InvalidSessionId }!?[]u8 {
    const session_id = nonEmpty(identity.session_id) orelse return null;
    if (std.mem.findScalar(u8, session_id, '/') != null) return error.InvalidSessionId;
    const agent = nonEmpty(identity.agent) orelse return try alloc.dupe(u8, session_id);
    return try std.mem.concat(alloc, u8, &.{ session_id, "/", agent });
}

/// Sets or removes every variable of `variables(identity)` in `environment`.
pub fn apply(environment: *std.process.Environ.Map, identity: Identity) std.mem.Allocator.Error!void {
    for (variables(identity)) |variable| {
        if (variable.value) |value| {
            try environment.put(variable.name, value);
        } else {
            _ = environment.swapRemove(variable.name);
        }
    }
}

/// An empty value names nothing.
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

test "a program's agent marker replaces the one it would inherit" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_AGENT", "other-agent");
    try environment.put("PATH", "/usr/bin");

    try apply(&environment, .{});

    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqual(@as(usize, 2), environment.count());
}

test "a program gets its agent's session, and no inherited one when the agent has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_SESSION_ID", "outer-session");

    try apply(&environment, .{ .session_id = "inner-session" });
    try std.testing.expectEqualStrings("inner-session", environment.get("FX_SESSION_ID").?);

    try apply(&environment, .{});
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);

    try environment.put("FX_SESSION_ID", "outer-session");
    try apply(&environment, .{ .session_id = "" });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
}

test "a subagent's program gets the chat and the subagent's names, and the top agent's gets no names" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_AGENT", "outer-agent");

    try apply(&environment, .{ .session_id = "chat-1", .agent = "reviewer/helper" });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("reviewer/helper", environment.get("FX_AGENT").?);

    try apply(&environment, .{ .session_id = "chat-1" });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expect(environment.get("FX_AGENT") == null);
}

test "an identity's copy owns its names and equals the original" {
    const original: Identity = .{ .session_id = "chat-1", .agent = "reviewer" };
    const copy = try original.dupe(std.testing.allocator);
    defer copy.free(std.testing.allocator);
    try std.testing.expect(copy.eql(original));
    try std.testing.expect(copy.agent.?.ptr != original.agent.?.ptr);
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1" }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-2", .agent = "reviewer" }));
    // `terminal/contracts.zig` "owned action request cleans every allocation
    // failure" runs `dupe` through every allocation failure.
}

test "a program's session target is its chat, with the subagent's names below it" {
    const alloc = std.testing.allocator;
    const main = (try sessionTarget(alloc, .{ .session_id = "chat-1" })).?;
    defer alloc.free(main);
    try std.testing.expectEqualStrings("chat-1", main);

    const helper = (try sessionTarget(alloc, .{ .session_id = "chat-1", .agent = "reviewer/helper" })).?;
    defer alloc.free(helper);
    try std.testing.expectEqualStrings("chat-1/reviewer/helper", helper);

    const empty_agent = (try sessionTarget(alloc, .{ .session_id = "chat-1", .agent = "" })).?;
    defer alloc.free(empty_agent);
    try std.testing.expectEqualStrings("chat-1", empty_agent);

    // Names without a chat name no session.
    try std.testing.expect(try sessionTarget(alloc, .{ .agent = "reviewer" }) == null);
    try std.testing.expect(try sessionTarget(alloc, .{ .session_id = "" }) == null);

    // A session id with a `/` in it would read as the start of the names.
    try std.testing.expectError(error.InvalidSessionId, sessionTarget(alloc, .{ .session_id = "chat-1/reviewer" }));
    try std.testing.expectError(error.InvalidSessionId, sessionTarget(alloc, .{ .session_id = "chat-1/", .agent = "reviewer" }));
}
