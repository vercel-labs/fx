//! One decision for one shell command: the place it runs, and why it differs from
//! the model's request. Pure: no I/O and no clock. `decide` does not allocate;
//! `reasonLine` formats into the caller's arena.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const config = @import("config.zig");
const command_environment = @import("../execution/command_environment.zig");
const wildcard = @import("../shared/wildcard.zig");

const Diagnostic = config.Diagnostic;
const home_folder = "/Users/example";

/// Where the model asked the command to run. `decide` takes null for no request.
pub const Request = enum { local, remote };

/// Why the target is not the one the request named: the pattern of the rule that
/// chose it. It borrows from the config.
pub const Reason = union(enum) {
    rule: []const u8,
};

pub const Decision = struct {
    target: config.Target,
    reason: ?Reason = null,
};

/// The line that says why a run went where it went, or null when the model's
/// request did not decide it. `placement` is the target's name (`local` or
/// `remote`) and fills the rule line. The text lives in `arena`.
pub fn reasonLine(arena: std.mem.Allocator, reason: ?Reason, placement: []const u8) std.mem.Allocator.Error!?[]u8 {
    const value = reason orelse return null;
    return switch (value) {
        .rule => |pattern| try fmt_rt.allocPrint(arena, "fx: ran on {s} because of your rule for {s}", .{ placement, pattern }),
    };
}

/// The host's line for a placed run that its own timeout stopped. The text lives
/// in `arena`.
pub fn timeoutLine(arena: std.mem.Allocator, timeout_ms: usize) std.mem.Allocator.Error![]u8 {
    return fmt_rt.allocPrint(arena, "fx: timed out after {d} ms", .{timeout_ms});
}

/// The host's line for a placed command that a force stop ended. The remote
/// command was not killed, so it may still run in the sandbox. The text lives in
/// `arena`.
pub fn forceStopLine(arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    return arena.dupe(u8, "fx: force stop: the remote command may still run in the sandbox");
}

/// The target for `command` run in `workspace_root`, given the model's request.
/// The first matching rule sets the target. Otherwise the request does. Otherwise
/// the target of the longest `workspaces` folder that contains the root does, and
/// local is the last choice. Leading and trailing whitespace in the command does
/// not count.
pub fn decide(cfg: *const config.Config, workspace_root: []const u8, command: []const u8, request: ?Request) Decision {
    const trimmed = std.mem.trim(u8, command, &std.ascii.whitespace);
    for (cfg.rules) |rule| {
        if (wildcard.match(rule.pattern, trimmed)) {
            return .{ .target = rule.target, .reason = ruleReason(request, rule.pattern, rule.target) };
        }
    }
    if (request) |asked| return .{ .target = requested(asked) };
    if (config.longestCovering(cfg.workspaces, workspace_root)) |index| {
        return .{ .target = cfg.workspaces[index].target };
    }
    return .{ .target = .{ .placement = .local } };
}

/// The rule's reason, given only when the model asked for another place.
fn ruleReason(request: ?Request, pattern: []const u8, target: config.Target) ?Reason {
    const asked = request orelse return null;
    if (!differs(asked, target)) return null;
    return .{ .rule = pattern };
}

fn requested(asked: Request) config.Target {
    return .{ .placement = placementOf(asked) };
}

/// True when `target` is not the place the request names.
fn differs(asked: Request, target: config.Target) bool {
    return target.placement != placementOf(asked);
}

fn placementOf(asked: Request) command_environment.Placement {
    return switch (asked) {
        .local => .local,
        .remote => .remote,
    };
}

fn decideFor(arena: std.mem.Allocator, text: []const u8, root: []const u8, command: []const u8, request: ?Request) !Decision {
    var diagnostic: Diagnostic = .{};
    const cfg = try config.parse(arena, text, home_folder, &diagnostic);
    return decide(&cfg, root, command, request);
}

test "reasonLine gives the rule line, and nothing without a reason" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "fx: ran on remote because of your rule for npm *",
        (try reasonLine(arena, .{ .rule = "npm *" }, "remote")).?,
    );
    try std.testing.expect((try reasonLine(arena, null, "local")) == null);
}

test "timeoutLine names the host's own timeout in milliseconds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("fx: timed out after 1000 ms", try timeoutLine(arena_state.allocator(), 1000));
}

test "an empty config gives local for every command, and the request decides when it is given" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const local = try decideFor(arena, "{}", "/w/app", "npm test", null);
    try std.testing.expectEqual(command_environment.Placement.local, local.target.placement);
    try std.testing.expect(local.reason == null);
    const asked = try decideFor(arena, "{}", "/w/app", "npm test", .remote);
    try std.testing.expectEqual(command_environment.Placement.remote, asked.target.placement);
    try std.testing.expect(asked.reason == null);
}

test "the first matching rule wins and names its reason only when it differs from the request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"rules\":[{\"command\":\"zig build*\",\"runner\":\"remote\"},{\"command\":\"zig*\",\"runner\":\"local\"}]}";
    const differs_from_request = try decideFor(arena, text, "/w/app", "zig build test", .local);
    try std.testing.expectEqual(command_environment.Placement.remote, differs_from_request.target.placement);
    try std.testing.expectEqualStrings("zig build*", differs_from_request.reason.?.rule);
    const same_as_request = try decideFor(arena, text, "/w/app", "zig build test", .remote);
    try std.testing.expect(same_as_request.reason == null);
    const second_rule = try decideFor(arena, text, "/w/app", "zig version", null);
    try std.testing.expectEqual(command_environment.Placement.local, second_rule.target.placement);
}

test "the longest workspaces folder that contains the root is the default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "{\"workspaces\":{\"/a\":\"remote\",\"/a/b\":\"local\"}}";
    const inner = try decideFor(arena, text, "/a/b/c", "ls", null);
    try std.testing.expectEqual(command_environment.Placement.local, inner.target.placement);
    const outer = try decideFor(arena, text, "/a/x", "ls", null);
    try std.testing.expectEqual(command_environment.Placement.remote, outer.target.placement);
}

test "rule patterns and commands are trimmed before matching" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const text = "{\"rules\":[{\"command\":\"  git status  \",\"runner\":\"remote\"}]}";
    const decision = try decideFor(arena_state.allocator(), text, "/w/app", "  git status ", null);
    try std.testing.expectEqual(command_environment.Placement.remote, decision.target.placement);
}
