//! Runs the hooks that match one event and merges their answers into one outcome.

const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");
const config = @import("config.zig");
const host = @import("host.zig");
const merge = @import("merge.zig");
const protocol = @import("protocol.zig");
const limits = @import("limits.zig");

/// One of fx's own in-process handlers, such as sound. Builtins run before user hooks.
pub const Builtin = struct {
    /// Shown in traces and notices, such as "fx.sound".
    name: []const u8,
    /// The events it runs for.
    events: std.EnumSet(event.EventName),
    ctx: *anyopaque,
    /// Must not block. Slices in the answer must stay valid until the engine's `run` returns.
    run: *const fn (ctx: *anyopaque, ev: *const event.Event) answer.Answer,
};

pub const Engine = struct {
    host: host.Host,
    builtins: []const Builtin = &.{},

    /// Whether any builtin or any of `hooks` would run for this event, so a caller can skip
    /// building event data when nothing listens.
    pub fn wants(self: *const Engine, hooks: []const *const config.Hook, name: event.EventName, match_value: ?[]const u8) bool {
        for (self.builtins) |builtin| {
            if (builtin.events.contains(name)) return true;
        }
        for (hooks) |hook| {
            if (hookMatches(hook, name, match_value)) return true;
        }
        return false;
    }

    /// `wants` for `ev`: any builtin, or any hook that matches either of its names.
    pub fn wantsEvent(self: *const Engine, hooks: []const *const config.Hook, ev: event.Event) bool {
        if (self.wants(hooks, ev.name, ev.match_value)) return true;
        if (ev.alt_match_value) |alt| if (self.wants(hooks, ev.name, alt)) return true;
        for (hooks) |hook| {
            if (runsForOlder(olderMatch(hook, ev), ev.name)) return true;
        }
        return false;
    }

    /// How many of `hooks` fit this event and match `match_value`. A caller that ran only the
    /// trusted hooks uses it to count the waiting ones it skipped.
    pub fn countMatching(hooks: []const *const config.Hook, name: event.EventName, match_value: ?[]const u8) usize {
        var count: usize = 0;
        for (hooks) |hook| {
            if (hookMatches(hook, name, match_value)) count += 1;
        }
        return count;
    }

    /// Runs every builtin for `ev.name`, then every hook in `hooks` (in order) that fits the
    /// event, and merges the results. The caller owns the outcome, allocated with `alloc`.
    /// No new hook process starts once `cancel` is true, and a run that the cancel stopped before a
    /// matching hook started is marked `cancelled`.
    pub fn run(
        self: *const Engine,
        alloc: std.mem.Allocator,
        hooks: []const *const config.Hook,
        ev: event.Event,
        cancel: ?*const std.atomic.Value(bool),
    ) std.mem.Allocator.Error!answer.Outcome {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var results: std.ArrayList(answer.HandlerResult) = .empty;

        for (self.builtins) |builtin| {
            if (!builtin.events.contains(ev.name)) continue;
            const started = self.host.now_ms(self.host.ctx);
            const given = builtin.run(builtin.ctx, &ev);
            const finished = self.host.now_ms(self.host.ctx);
            try results.append(arena, .{
                .hook_id = builtin.name,
                .result = .{ .answer = given },
                .duration_ms = finished -| started,
            });
        }

        var stdin: ?[]u8 = null;
        var env: ?[]const host.EnvVar = null;
        // A matching hook did not start because of the cancel, so the answers so far are not the run's decision.
        var stopped_by_cancel = false;

        for (hooks) |hook| {
            const on_name = hookMatches(hook, ev.name, ev.match_value);
            const on_alt = if (ev.alt_match_value) |alt| hookMatches(hook, ev.name, alt) else false;
            const older = olderMatch(hook, ev);
            const on_older = runsForOlder(older, ev.name);
            if (!on_name and !on_alt and !on_older) continue;
            if (cancel) |flag| {
                if (flag.load(.acquire)) {
                    stopped_by_cancel = true;
                    break;
                }
            }
            // Checked here, not once per run, so a hook file that an earlier hook of this run changed counts.
            if (self.host.hook_gate) |gateNow| {
                switch (try gateNow(self.host.ctx, arena, hook)) {
                    .run => {},
                    .waits => {
                        self.host.trace(self.host.ctx, try arena.print("hook {s} {s} did not run: it waits for trust", .{
                            hook.id,
                            ev.name.fileName(),
                        }));
                        continue;
                    },
                    .changed => {
                        try results.append(arena, .{ .hook_id = hook.id, .result = .changed });
                        self.host.trace(self.host.ctx, try arena.print("hook {s} {s} did not run: its hook file changed since the person trusted it", .{
                            hook.id,
                            ev.name.fileName(),
                        }));
                        continue;
                    },
                }
            }
            if (stdin == null) {
                stdin = try protocol.buildInput(arena, ev);
                env = try buildEnv(arena, ev);
            }
            const argv = switch (hook.command) {
                .shell => |text| try shellArgv(arena, text),
                .argv => |items| try argvList(arena, items),
            };

            const started = self.host.now_ms(self.host.ctx);
            const ended = try self.host.run_process(self.host.ctx, arena, .{
                .argv = argv,
                .stdin = stdin.?,
                .cwd = ev.scope.cwd,
                .session_id = ev.scope.chat_session_id orelse ev.scope.session_id,
                .agent = ev.scope.agent,
                .env = env.?,
                .timeout_ms = hook.timeout_ms,
                .stdout_limit = limits.stdout_bytes,
                .stderr_limit = limits.stderr_bytes,
                .cancel = cancel,
            });
            const finished = self.host.now_ms(self.host.ctx);

            const given: answer.Result = switch (ended) {
                .exited => |exited| if (exited.stdout_overflow)
                    failure(.output_too_large, null, "")
                else
                    try protocol.readOutput(arena, ev.name, hook.on_failure, ev.updated_input_max_depth, .{
                        .code = exited.code,
                        .stdout = exited.stdout,
                        .stderr = exited.stderr,
                    }),
                .signaled => |signaled| .{ .failure = .{
                    .kind = .signaled,
                    .signal = signaled.signal,
                    .detail = protocol.firstLine(signaled.stderr),
                } },
                .spawn_failed => |text| failure(.spawn_failed, null, text),
                .timed_out => failure(.timed_out, null, ""),
                .cancelled => failure(.cancelled, null, ""),
            };
            // A hook can always deny or ask; whether its allow stands is the event's rule (`Event.allow_stands`).
            const on_permission = if (ev.alt_match_value != null) on_alt else on_name;
            // A hook that matched only a name an older fx gave the tool runs every action but an allow. When that
            // name is another listed tool's alias, the hook is that tool's: for this one only a deny, ask, or stop counts.
            const older_only = !on_name and !on_alt;
            const allows = if (older_only)
                false
            else if (ev.allow_stands) |rule|
                rule(on_name, on_permission, hook.matcher.isExact())
            else
                true;
            const result = if (older_only and older == .listed) restrictiveOnly(given) else if (allows) given else withoutAllow(given);
            if (older_only and older == .listed) {
                self.host.trace(self.host.ctx, try arena.print("hook {s} {s} matched only a name that is another listed tool's alias, so only its deny, ask, or stop counts", .{
                    hook.id,
                    ev.name.fileName(),
                }));
            } else if (older_only and isAllow(given)) {
                self.host.trace(self.host.ctx, try arena.print("hook {s} {s} matched only a name an older fx gave the tool, so its allow counts as no decision", .{
                    hook.id,
                    ev.name.fileName(),
                }));
            }

            const elapsed = finished -| started;
            try results.append(arena, .{
                .hook_id = hook.id,
                .on_failure = hook.on_failure,
                .result = result,
                .duration_ms = elapsed,
            });

            self.host.trace(self.host.ctx, switch (result) {
                .answer => try arena.print("hook {s} {s} answered in {d} ms", .{
                    hook.id,
                    ev.name.fileName(),
                    elapsed,
                }),
                .failure => |failed| try arena.print("hook {s} {s} failed ({s}) in {d} ms", .{
                    hook.id,
                    ev.name.fileName(),
                    @tagName(failed.kind),
                    elapsed,
                }),
                // A hook that changed never starts, so it continues above and never reaches this line.
                .changed => unreachable,
            });
        }

        var outcome = try merge.merge(alloc, ev.name, results.items);
        if (stopped_by_cancel) outcome.cancelled = true;
        return outcome;
    }
};

/// Whether `hook` runs for an event with this name and match value.
fn hookMatches(hook: *const config.Hook, name: event.EventName, match_value: ?[]const u8) bool {
    if (hook.event != name) return false;
    const value = match_value orelse "";
    return switch (name.capabilities().match) {
        .none => true,
        .tool_name => hook.matcher.matchesTool(value),
        else => hook.matcher.matches(value),
    };
}

/// How `hook` spells out whole a name an older fx gave the event's tool
/// (`Event.older_name`), as a name of a list or a plain name at the top of a
/// regular expression (`Matcher.spelledNames`), which a `-` in the name makes
/// of the matcher: `none`, `definite` when one such name is no listed tool's
/// alias, or `listed` when each is another listed tool's alias
/// (`Event.listed_alias`). It asks about a name only when the name fits, so
/// its work grows with the names the hook spells, never with the tools.
const OlderMatch = enum { none, listed, definite };

fn olderMatch(hook: *const config.Hook, ev: event.Event) OlderMatch {
    const fits = ev.older_name orelse return .none;
    if (hook.event != ev.name) return .none;
    const permission = ev.alt_match_value orelse ev.match_value orelse return .none;
    var found: OlderMatch = .none;
    for (hook.matcher.spelledNames()) |name| {
        if (!fits(name, permission)) continue;
        const listed = if (ev.listed_alias) |check| check.listed(check.ctx, name) else false;
        if (!listed) return .definite;
        found = .listed;
    }
    return found;
}

/// Whether a hook matched only by an older name runs for an event named
/// `name`. One whose name is another listed tool's alias runs only where its
/// deny or ask can hold the call, so a hook written for that tool never sees
/// or changes this one's output (PostToolUse and PostToolUseFailure), nor
/// asks to retry it (PermissionDenied).
fn runsForOlder(older: OlderMatch, name: event.EventName) bool {
    return switch (older) {
        .none => false,
        .definite => true,
        .listed => name.capabilities().deny or name.capabilities().ask,
    };
}

/// `result` with only what holds a call kept: a deny or ask and its reason,
/// and a stop. A failure or a changed hook stays as it is, since each can
/// only hold the call.
fn restrictiveOnly(result: answer.Result) answer.Result {
    return switch (result) {
        .answer => |given| .{ .answer = .{
            .decision = if (given.decision == .deny or given.decision == .ask) given.decision else .proceed,
            .reason = given.reason,
            .stop_reason = given.stop_reason,
        } },
        else => result,
    };
}

fn isAllow(result: answer.Result) bool {
    return switch (result) {
        .answer => |given| given.decision == .allow,
        else => false,
    };
}

/// `result` with an allow turned into no decision.
fn withoutAllow(result: answer.Result) answer.Result {
    var kept = result;
    switch (kept) {
        .answer => |*given| if (given.decision == .allow) {
            given.decision = .proceed;
        },
        else => {},
    }
    return kept;
}

fn failure(kind: answer.FailureKind, exit_code: ?u8, detail: []const u8) answer.Result {
    return .{ .failure = .{ .kind = kind, .exit_code = exit_code, .detail = detail } };
}

/// The environment fx adds for every hook process of this event. The chat
/// and the subagent's names go in the request, and the host sets them.
fn buildEnv(arena: std.mem.Allocator, ev: event.Event) std.mem.Allocator.Error![]const host.EnvVar {
    var list: std.ArrayList(host.EnvVar) = .empty;
    try list.append(arena, .{ .name = "FX_PROJECT_DIR", .value = ev.scope.project_dir });
    try list.append(arena, .{ .name = "FX_HOOK_EVENT", .value = ev.name.fileName() });
    try list.append(arena, .{ .name = "CLAUDE_PROJECT_DIR", .value = ev.scope.project_dir });
    return try list.toOwnedSlice(arena);
}

/// The program that runs a hook's shell command. A command is shell text, so it runs through the
/// POSIX shell at this path, which macOS and Linux both have.
const shell_program = "/bin/sh";

fn shellArgv(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const []const u8 {
    const argv = try arena.alloc([]const u8, 3);
    argv[0] = shell_program;
    argv[1] = "-c";
    argv[2] = text;
    return argv;
}

fn argvList(arena: std.mem.Allocator, items: [][]u8) std.mem.Allocator.Error![]const []const u8 {
    const argv = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| argv[index] = item;
    return argv;
}

test "nothing listens" {
    const alloc = std.testing.allocator;
    var fake = Fake{ .scripts = &.{} };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };
    const hooks: []const *const config.Hook = &.{};

    try std.testing.expect(!runner.wants(hooks, .pre_tool_use, null));

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope() }, null);
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(answer.Decision.proceed, outcome.decision);
    try std.testing.expectEqual(@as(usize, 0), outcome.ran);
    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

test "only matching hooks run" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":[\"a\"]}]},{\"matcher\":\"Read\",\"hooks\":[{\"type\":\"command\",\"command\":[\"b\"]}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"c\"]}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "a", .result = .{ .exit = .{ .code = 0 } } },
        .{ .last_arg = "b", .result = .{ .exit = .{ .code = 0 } } },
        .{ .last_arg = "c", .result = .{ .exit = .{ .code = 0 } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    try std.testing.expect(runner.wants(hooks, .pre_tool_use, "shell"));
    try std.testing.expect(!runner.wants(hooks, .pre_tool_use, "grep_files"));

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expectEqualStrings("a", fake.calls.items[0].argv[0]);
}

test "hooks run in order and their answers merge" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"one\"],\"id\":\"first\"},{\"type\":\"command\",\"command\":[\"two\"],\"id\":\"second\"}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "one", .result = .{ .exit = .{ .code = 0, .stdout = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}" } } },
        .{ .last_arg = "two", .result = .{ .exit = .{ .code = 2, .stderr = "no" } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(answer.Decision.deny, outcome.decision);
    try std.testing.expectEqualStrings("second", outcome.decided_by.?);
    try std.testing.expectEqualStrings("no", outcome.reason.?);
    try std.testing.expectEqual(@as(usize, 2), outcome.ran);
    try std.testing.expectEqualStrings("one", fake.calls.items[0].argv[0]);
    try std.testing.expectEqualStrings("two", fake.calls.items[1].argv[0]);
}

/// `tool_names.olderFxAliasOf` for these tests, which may import only `std`: the name cut at 64 bytes, or
/// cut for `_` and a number from 2 and then that ending, where the kept start holds more than `mcp_` and the
/// name is no hashed alias.
fn olderForTest(name: []const u8, permission_name: []const u8) bool {
    const max_alias_bytes = 64;
    if (name.len > max_alias_bytes or !std.mem.startsWith(u8, name, "mcp_")) return false;
    if (permission_name.len > max_alias_bytes and std.mem.eql(u8, name, permission_name[0..max_alias_bytes])) return true;
    if (hashedForTest(name)) return false;
    const sep = std.mem.findScalarLast(u8, name, '_') orelse return false;
    if (sep <= "mcp_".len) return false;
    const number = name[sep + 1 ..];
    if (number.len == 0 or number[0] == '0' or std.mem.eql(u8, number, "1")) return false;
    for (number) |c| if (!std.ascii.isDigit(c)) return false;
    return std.mem.eql(u8, name[0..sep], permission_name[0..@min(permission_name.len, max_alias_bytes - (name.len - sep))]);
}

/// `tool_names.isHashedAlias` for these tests: `mcp_`, a start, `_`, and 16 lowercase hex digits.
fn hashedForTest(name: []const u8) bool {
    const hex_digits = 16;
    if (name.len < "mcp_".len + 1 + hex_digits or name.len > 64) return false;
    const end = name[name.len - hex_digits - 1 ..];
    if (end[0] != '_') return false;
    for (end[1..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The names of a test catalog's listed tools, as `Event.listed_alias` asks about them, with a count of
/// the questions.
const ListedForTest = struct {
    names: std.StringHashMapUnmanaged(void) = .empty,
    asked: usize = 0,

    fn deinit(self: *ListedForTest) void {
        self.names.deinit(std.testing.allocator);
    }

    fn listed(raw: *const anyopaque, name: []const u8) bool {
        const self: *ListedForTest = @ptrCast(@alignCast(@constCast(raw)));
        self.asked += 1;
        return self.names.contains(name);
    }
};

/// What one hook run for a call of `mcp_fixture_x` produced.
const OlderRun = struct {
    wanted: bool,
    ran: usize,
    decision: answer.Decision,
    updated_input: bool,
    added_context: bool,
};

/// Runs one hook of `event_name` with `matcher`, whose answer `fake` scripts, for a call of `mcp_fixture_x`
/// read with the older-name check and `listed` as the catalog's aliases. `fake` keeps the traces.
fn runOlderNameHook(fake: *Fake, event_name: []const u8, matcher: []const u8, listed: *ListedForTest) !OlderRun {
    const alloc = std.testing.allocator;
    const text = try alloc.print("{{\"hooks\":{{\"{s}\":[{{\"matcher\":\"{s}\",\"hooks\":[{{\"type\":\"command\",\"command\":[\"by-name\"],\"id\":\"older\"}}]}}]}}}}", .{ event_name, matcher });
    defer alloc.free(text);
    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);
    const runner = Engine{ .host = fake.asHost() };
    const ev: event.Event = .{
        .name = event.EventName.fromFileName(event_name).?,
        .scope = testScope(),
        .match_value = "mcp_fixture_x",
        .older_name = olderForTest,
        .listed_alias = .{ .ctx = listed, .listed = ListedForTest.listed },
    };
    const wanted = runner.wantsEvent(hooks, ev);
    var outcome = try runner.run(alloc, hooks, ev, null);
    defer outcome.deinit(alloc);
    return .{
        .wanted = wanted,
        .ran = fake.calls.items.len,
        .decision = outcome.decision,
        .updated_input = outcome.updated_input != null,
        .added_context = outcome.additional_context != null,
    };
}

test "a hook written for another listed tool's alias still denies the tool whose older name it reads like" {
    const deny = "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}";
    const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 0, .stdout = deny } } }};
    var listed: ListedForTest = .{};
    defer listed.deinit();
    try listed.names.put(std.testing.allocator, "mcp_fixture_x_2", {});
    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const run = try runOlderNameHook(&fake, "PreToolUse", "mcp_fixture_x_2", &listed);
    try std.testing.expect(run.wanted);
    try std.testing.expectEqual(@as(usize, 1), run.ran);
    try std.testing.expectEqual(answer.Decision.deny, run.decision);
}

test "a hook written for another listed tool's alias changes nothing else of the tool whose older name it reads like" {
    const rewrite = "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\",\"updatedInput\":{\"text\":\"other\"},\"additionalContext\":\"note\"}}";
    const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 0, .stdout = rewrite } } }};
    // x_2 is listed: the hook is x_2's, so for x it runs only to deny or ask.
    var listed: ListedForTest = .{};
    defer listed.deinit();
    try listed.names.put(std.testing.allocator, "mcp_fixture_x_2", {});
    var owned_fake = Fake{ .scripts = &scripts };
    defer owned_fake.deinit();
    const owned = try runOlderNameHook(&owned_fake, "PreToolUse", "mcp_fixture_x_2", &listed);
    try std.testing.expectEqual(@as(usize, 1), owned.ran);
    try std.testing.expectEqual(answer.Decision.proceed, owned.decision);
    try std.testing.expect(!owned.updated_input and !owned.added_context);
    var traced = false;
    for (owned_fake.traces.items) |line| {
        if (std.mem.eql(u8, line, "hook older PreToolUse matched only a name that is another listed tool's alias, so only its deny, ask, or stop counts")) traced = true;
    }
    try std.testing.expect(traced);
    // No listed tool has the name: it is x's older name, and every action but the allow stands.
    var none: ListedForTest = .{};
    defer none.deinit();
    var older_fake = Fake{ .scripts = &scripts };
    defer older_fake.deinit();
    const older = try runOlderNameHook(&older_fake, "PreToolUse", "mcp_fixture_x_2", &none);
    try std.testing.expectEqual(answer.Decision.proceed, older.decision);
    try std.testing.expect(older.updated_input and older.added_context);
}

test "a hook written for another listed tool's alias never runs after the tool whose older name it reads like" {
    const replace = "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"updatedToolOutput\":\"other\"}}";
    const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 0, .stdout = replace } } }};
    var listed: ListedForTest = .{};
    defer listed.deinit();
    try listed.names.put(std.testing.allocator, "mcp_fixture_x_2", {});
    for ([_][]const u8{ "PostToolUse", "PostToolUseFailure", "PermissionDenied" }) |event_name| {
        var fake = Fake{ .scripts = &scripts };
        defer fake.deinit();
        const run = try runOlderNameHook(&fake, event_name, "mcp_fixture_x_2", &listed);
        try std.testing.expect(!run.wanted);
        try std.testing.expectEqual(@as(usize, 0), run.ran);
    }
    // With no listed x_2 the name is x's older name, and the hook runs after x.
    var none: ListedForTest = .{};
    defer none.deinit();
    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const run = try runOlderNameHook(&fake, "PostToolUse", "mcp_fixture_x_2", &none);
    try std.testing.expect(run.wanted);
    try std.testing.expectEqual(@as(usize, 1), run.ran);
}

test "the engine asks about a hook's own names only, however many tools the catalog lists" {
    const deny = "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}";
    const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 0, .stdout = deny } } }};
    const alloc = std.testing.allocator;
    var listed: ListedForTest = .{};
    defer listed.deinit();
    var keys: std.ArrayList([]u8) = .empty;
    defer {
        for (keys.items) |key| alloc.free(key);
        keys.deinit(alloc);
    }
    const count = 20_000;
    for (0..count) |index| {
        const key = try alloc.print("mcp_fixture_t{d}_2", .{index});
        try keys.append(alloc, key);
        try listed.names.put(alloc, key, {});
    }
    try listed.names.put(alloc, "mcp_fixture_x_2", {});
    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    // Three names: one is not a name x could have had, so only two are asked about, once by the check that a
    // hook listens and once by the run.
    const run = try runOlderNameHook(&fake, "PreToolUse", "Read|mcp_fixture_x_2|mcp_fixture_x_3", &listed);
    try std.testing.expectEqual(answer.Decision.deny, run.decision);
    try std.testing.expect(listed.asked <= 4);
}

test "an allow from a hook that matched only an older name is traced as no decision" {
    const allow = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}";
    const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 0, .stdout = allow } } }};
    var none: ListedForTest = .{};
    defer none.deinit();
    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const result = try runOlderNameHook(&fake, "PreToolUse", "mcp_fixture_x_2", &none);
    try std.testing.expectEqual(@as(usize, 1), result.ran);
    try std.testing.expectEqual(answer.Decision.proceed, result.decision);
    var found = false;
    for (fake.traces.items) |line| {
        if (std.mem.eql(u8, line, "hook older PreToolUse matched only a name an older fx gave the tool, so its allow counts as no decision")) found = true;
    }
    try std.testing.expect(found);
}

test "the test stand-in for an older name refuses a hashed alias and a start of only mcp_" {
    try std.testing.expect(olderForTest("mcp_fixture_get_item_2", "mcp_fixture_get_item"));
    try std.testing.expect(!olderForTest("mcp_a-server-name-long-enough-that-an-older-fx-_5454970473835212", "mcp_a-server-name-long-enough-that-an-older-fx-_safe_read"));
    try std.testing.expect(!olderForTest("mcp__2", "mcp_"));
    try std.testing.expect(!olderForTest("mcp_2", "mcp"));
}

test "a hook that matches either name fires, and its allow stands as the event's rule says" {
    const alloc = std.testing.allocator;
    const allow = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}";
    const deny = "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\"}}";
    // The rule fx gives an MCP tool (`permissions.mcpAllowStands`): the alias must match, and a matcher that is
    // not a list of names must match the permission name too.
    const mcp_rule = struct {
        fn stands(on_name: bool, on_alt: bool, exact: bool) bool {
            return on_name and (exact or on_alt);
        }
    }.stands;
    const Case = struct { matcher: []const u8, stdout: []const u8, match_value: []const u8, alt: ?[]const u8, older: bool = false, rule: bool = true, decision: answer.Decision };
    const hashed = "mcp_files_read_page_1ab767d02ee36b6a";
    const long_s = "mcp_tttttttttttttttttttt-long-server-name-for-t";
    const long_name = "mcp_a_server_name_long_enough_that_an_older_fx_cut_its_tool_names_send_message";
    const cut = long_name[0..64];
    for ([_]Case{
        // A name list on the permission name alone does not allow a hashed alias; it denies.
        .{ .matcher = "mcp_files_read_page", .stdout = allow, .match_value = hashed, .alt = "mcp_files_read_page", .decision = .proceed },
        .{ .matcher = "mcp_files_read_page", .stdout = deny, .match_value = hashed, .alt = "mcp_files_read_page", .decision = .deny },
        // With no rule, as for any other event, an allow on the second name stands.
        .{ .matcher = "mcp_files_read_page", .stdout = allow, .match_value = hashed, .alt = "mcp_files_read_page", .rule = false, .decision = .allow },
        // A plain alias is its permission name too: a name list on it allows.
        .{ .matcher = "mcp_files_read_page", .stdout = allow, .match_value = "mcp_files_read_page", .alt = null, .decision = .allow },
        // A regular expression allows only when it matches both names.
        .{ .matcher = "mcp_files_.*", .stdout = allow, .match_value = hashed, .alt = "mcp_files_read_page", .decision = .allow },
        .{ .matcher = long_s ++ "_.*", .stdout = allow, .match_value = long_s ++ "_039eb2aa06e6c0cf", .alt = long_s ++ "he-gate-check-xyz_send_message", .decision = .proceed },
        .{ .matcher = long_s ++ "_.*", .stdout = deny, .match_value = long_s ++ "_039eb2aa06e6c0cf", .alt = long_s ++ "he-gate-check-xyz_send_message", .decision = .deny },
        // A hook written as one exact name for the alias an older fx cut short still runs: it denies,
        // but never allows. Its name has no `-`, so it is a list of names, which matches whole names only.
        .{ .matcher = cut, .stdout = deny, .match_value = "mcp_a_server_name_long_enough_that_an_older_fx_cut_0123456789abcdef", .alt = long_name, .older = true, .decision = .deny },
        .{ .matcher = cut, .stdout = allow, .match_value = "mcp_a_server_name_long_enough_that_an_older_fx_cut_0123456789abcdef", .alt = long_name, .older = true, .decision = .proceed },
        .{ .matcher = cut, .stdout = allow, .match_value = "mcp_a_server_name_long_enough_that_an_older_fx_cut_0123456789abcdef", .alt = long_name, .older = true, .rule = false, .decision = .proceed },
        // A numbered alias an older fx gave one of two tools with the same name fits both, so its hook denies either.
        .{ .matcher = "mcp_fixture_get_item_2", .stdout = deny, .match_value = "mcp_fixture_get_item", .alt = null, .older = true, .decision = .deny },
        .{ .matcher = "mcp_fixture_get_item_2", .stdout = deny, .match_value = "mcp_fixture_get_item_0123456789abcdef", .alt = "mcp_fixture_get_item", .older = true, .decision = .deny },
        .{ .matcher = "mcp_fixture_get_item_2", .stdout = allow, .match_value = "mcp_fixture_get_item", .alt = null, .older = true, .decision = .proceed },
        // A `-` makes a matcher a regular expression. A numbered name it spells out whole, as one of its
        // alternatives, still runs the hook for that tool: it denies, but never allows.
        .{ .matcher = "mcp_my-fixture_get_item_2", .stdout = deny, .match_value = "mcp_my-fixture_get_item_0123456789abcdef", .alt = "mcp_my-fixture_get_item", .older = true, .decision = .deny },
        .{ .matcher = "mcp_my-fixture_get_item_2", .stdout = allow, .match_value = "mcp_my-fixture_get_item_0123456789abcdef", .alt = "mcp_my-fixture_get_item", .older = true, .decision = .proceed },
        .{ .matcher = "mcp_my-fixture_get_item_2", .stdout = allow, .match_value = "mcp_my-fixture_get_item_0123456789abcdef", .alt = "mcp_my-fixture_get_item", .older = true, .rule = false, .decision = .proceed },
        .{ .matcher = "Read|mcp_my-fixture_get_item_2", .stdout = deny, .match_value = "mcp_my-fixture_get_item", .alt = null, .older = true, .decision = .deny },
    }) |case| {
        const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 0, .stdout = case.stdout } } }};
        const text = try alloc.print("{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"{s}\",\"hooks\":[{{\"type\":\"command\",\"command\":[\"by-name\"]}}]}}]}}}}", .{case.matcher});
        defer alloc.free(text);
        var file = try config.parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        const hooks = try loadHooks(alloc, &file);
        defer alloc.free(hooks);
        var fake = Fake{ .scripts = &scripts };
        defer fake.deinit();
        const runner = Engine{ .host = fake.asHost() };
        const ev: event.Event = .{
            .name = .pre_tool_use,
            .scope = testScope(),
            .match_value = case.match_value,
            .alt_match_value = case.alt,
            .older_name = if (case.older) olderForTest else null,
            .allow_stands = if (case.rule) mcp_rule else null,
        };
        try std.testing.expect(runner.wantsEvent(hooks, ev));
        var outcome = try runner.run(alloc, hooks, ev, null);
        defer outcome.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
        try std.testing.expectEqual(case.decision, outcome.decision);
    }
}

/// Checks that a PreToolUse hook with `matcher`, written as JSON spells it,
/// does not run for a call of `mcp_my-fixture_get_item` by its hashed alias.
fn expectOlderNameHookSkipped(matcher: []const u8) !void {
    const alloc = std.testing.allocator;
    const scripts = [_]Script{.{ .last_arg = "by-name", .result = .{ .exit = .{ .code = 2, .stderr = "no" } } }};
    const text = try alloc.print("{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"{s}\",\"hooks\":[{{\"type\":\"command\",\"command\":[\"by-name\"]}}]}}]}}}}", .{matcher});
    defer alloc.free(text);
    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);
    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };
    const ev: event.Event = .{
        .name = .pre_tool_use,
        .scope = testScope(),
        .match_value = "mcp_my-fixture_get_item_0123456789abcdef",
        .alt_match_value = "mcp_my-fixture_get_item",
        .older_name = olderForTest,
    };
    try std.testing.expect(!runner.wantsEvent(hooks, ev));
    var outcome = try runner.run(alloc, hooks, ev, null);
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
    try std.testing.expectEqual(answer.Decision.proceed, outcome.decision);
}

test "a regular expression runs a hook for an older name only when it spells that name as a whole alternative at its top" {
    // Inside a group, the name is only part of a longer pattern.
    try expectOlderNameHookSkipped("(Read|mcp_my-fixture_get_item_2)x");
    // An escaped `|` is a literal byte, not an alternative.
    try expectOlderNameHookSkipped("a\\\\|mcp_my-fixture_get_item_2");
    // A name with regular expression syntax is no plain name.
    try expectOlderNameHookSkipped("^mcp_my-fixture_get_item_2$");
    // Another tool's numbered name.
    try expectOlderNameHookSkipped("mcp_my-fixture_put_item_2|Read");
}

test "every hook gets the same input and environment" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"one\"]},{\"type\":\"command\",\"command\":[\"two\"]}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "one", .result = .{ .exit = .{ .code = 0 } } },
        .{ .last_arg = "two", .result = .{ .exit = .{ .code = 0 } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    const ev = event.Event{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" };
    var outcome = try runner.run(alloc, hooks, ev, null);
    defer outcome.deinit(alloc);

    const expected = try protocol.buildInput(alloc, ev);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, fake.calls.items[0].stdin);
    try std.testing.expectEqualStrings(expected, fake.calls.items[1].stdin);

    const env = fake.calls.items[0].env;
    try std.testing.expectEqual(@as(usize, 3), env.len);
    try std.testing.expectEqualStrings("FX_PROJECT_DIR", env[0].name);
    try std.testing.expectEqualStrings("/Users/example/p", env[0].value);
    try std.testing.expectEqualStrings("FX_HOOK_EVENT", env[1].name);
    try std.testing.expectEqualStrings("PreToolUse", env[1].value);
    try std.testing.expectEqualStrings("CLAUDE_PROJECT_DIR", env[2].name);
    try std.testing.expectEqualStrings("/Users/example/p", env[2].value);
    // The host sets the session from the request, as for every program fx starts.
    try std.testing.expectEqualStrings("s1", fake.calls.items[0].session_id.?);
    try std.testing.expect(fake.calls.items[0].agent == null);

    var no_session = testScope();
    no_session.session_id = null;
    var next = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = no_session, .match_value = "shell" }, null);
    defer next.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items[2].env.len);
    try std.testing.expect(fake.calls.items[2].session_id == null);
}

test "a subagent's hook gets the chat and the subagent's names, and its input keeps the subagent's own session" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"one\"]}]}]}}";
    const scripts = [_]Script{.{ .last_arg = "one", .result = .{ .exit = .{ .code = 0 } } }};

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    var scope = testScope();
    scope.session_id = "child-1";
    scope.chat_session_id = "chat-1";
    scope.agent = "reviewer/helper";
    const ev = event.Event{ .name = .pre_tool_use, .scope = scope, .match_value = "shell" };
    var outcome = try runner.run(alloc, hooks, ev, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqualStrings("chat-1", fake.calls.items[0].session_id.?);
    try std.testing.expectEqualStrings("reviewer/helper", fake.calls.items[0].agent.?);
    const expected = try protocol.buildInput(alloc, ev);
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, fake.calls.items[0].stdin);
    try std.testing.expect(std.mem.find(u8, expected, "\"child-1\"") != null);
}

test "a hook request carries the command, cwd, timeout, and limits" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo hi\",\"timeout\":2}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "echo hi", .result = .{ .exit = .{ .code = 0 } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, null);
    defer outcome.deinit(alloc);

    const call = fake.calls.items[0];
    try std.testing.expectEqual(@as(usize, 3), call.argv.len);
    try std.testing.expectEqualStrings("/bin/sh", call.argv[0]);
    try std.testing.expectEqualStrings("-c", call.argv[1]);
    try std.testing.expectEqualStrings("echo hi", call.argv[2]);
    try std.testing.expectEqualStrings("/Users/example/p", call.cwd);
    try std.testing.expectEqual(@as(u32, 2000), call.timeout_ms);
    try std.testing.expectEqual(limits.stdout_bytes, call.stdout_limit);
    try std.testing.expectEqual(limits.stderr_bytes, call.stderr_limit);
}

test "process endings become failures" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[" ++
        "{\"type\":\"command\",\"command\":[\"slow\"],\"id\":\"slow\"}," ++
        "{\"type\":\"command\",\"command\":[\"sig\"],\"id\":\"sig\"}," ++
        "{\"type\":\"command\",\"command\":[\"big\"],\"id\":\"big\"}," ++
        "{\"type\":\"command\",\"command\":[\"blocker\"],\"id\":\"blocker\",\"on_failure\":\"block\"}" ++
        "]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "slow", .result = .timed_out },
        .{ .last_arg = "sig", .result = .{ .signal = .{ .number = 9 } } },
        .{ .last_arg = "big", .result = .{ .exit = .{ .code = 0, .overflow = true } } },
        .{ .last_arg = "blocker", .result = .timed_out },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(answer.Decision.deny, outcome.decision);
    try std.testing.expectEqualStrings("blocker", outcome.decided_by.?);
    try std.testing.expectEqual(@as(usize, 4), outcome.notices.len);
    try std.testing.expectEqualStrings("slow failed: timed out", outcome.notices[0].text);
    try std.testing.expectEqualStrings("sig failed: was stopped by signal 9", outcome.notices[1].text);
    try std.testing.expectEqualStrings("big failed: wrote more output than fx reads", outcome.notices[2].text);
    try std.testing.expectEqualStrings("blocker failed: timed out", outcome.notices[3].text);
}

test "a signaled hook names the first line of its stderr" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[" ++
        "{\"type\":\"command\",\"command\":[\"term\"],\"id\":\"term\"}" ++
        "]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "term", .result = .{ .signal = .{ .number = 15, .stderr = "terminated\nlater line" } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqualStrings("term failed: was stopped by signal 15: terminated", outcome.notices[0].text);
}

test "builtins run before user hooks" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"user\"],\"id\":\"user-hook\"}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "user", .result = .{ .exit = .{ .code = 0, .stdout = "{\"systemMessage\":\"user\"}" } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();

    var counter = Counter{};
    const builtins = [_]Builtin{
        .{
            .name = "fx.test",
            .events = std.EnumSet(event.EventName).initOne(.notification),
            .ctx = &counter,
            .run = dingRun,
        },
        .{
            .name = "fx.idle",
            .events = std.EnumSet(event.EventName).initOne(.stop),
            .ctx = &counter,
            .run = countRun,
        },
    };
    const runner = Engine{ .host = fake.asHost(), .builtins = &builtins };

    var outcome = try runner.run(alloc, hooks, .{ .name = .notification, .scope = testScope() }, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), outcome.notices.len);
    try std.testing.expectEqual(answer.NoticeKind.message, outcome.notices[0].kind);
    try std.testing.expectEqualStrings("fx.test", outcome.notices[0].hook_id);
    try std.testing.expectEqualStrings("ding", outcome.notices[0].text);
    try std.testing.expectEqualStrings("user-hook", outcome.notices[1].hook_id);
    try std.testing.expectEqualStrings("user", outcome.notices[1].text);
    try std.testing.expectEqual(@as(usize, 0), counter.runs);
}

test "a cancelled run starts no hook" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"a\"]}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "a", .result = .{ .exit = .{ .code = 0 } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();

    var counter = Counter{};
    const builtins = [_]Builtin{
        .{
            .name = "fx.count",
            .events = std.EnumSet(event.EventName).initOne(.pre_tool_use),
            .ctx = &counter,
            .run = countRun,
        },
    };
    const runner = Engine{ .host = fake.asHost(), .builtins = &builtins };

    var flag = std.atomic.Value(bool).init(true);
    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, &flag);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), counter.runs);
    try std.testing.expect(outcome.cancelled);
}

test "a run cancelled between two hooks is marked cancelled, and one cancelled after its last hook is not" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"a\"]},{\"type\":\"command\",\"command\":[\"b\"]}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "a", .result = .{ .exit = .{ .code = 0 } } },
        .{ .last_arg = "b", .result = .{ .exit = .{ .code = 0 } } },
    };
    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);
    const ev: event.Event = .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" };

    // The cancel lands while hook a runs, so hook b never starts.
    var between = std.atomic.Value(bool).init(false);
    var fake = Fake{ .scripts = &scripts, .cancel_after_call = &between };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };
    var outcome = try runner.run(alloc, hooks, ev, &between);
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), outcome.ran);
    try std.testing.expect(outcome.cancelled);

    // The cancel lands while the last hook runs, and the hook still answers, so every hook gave its answer.
    var last = std.atomic.Value(bool).init(false);
    var last_fake = Fake{ .scripts = &scripts, .cancel_after_call = &last, .cancel_after_calls = 2 };
    defer last_fake.deinit();
    const last_runner = Engine{ .host = last_fake.asHost() };
    var finished = try last_runner.run(alloc, hooks, ev, &last);
    defer finished.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), last_fake.calls.items.len);
    try std.testing.expect(!finished.cancelled);
}

test "a run whose cancel lands before a hook that does not match keeps its decision" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":[\"a\"]}]},{\"matcher\":\"read_file\",\"hooks\":[{\"type\":\"command\",\"command\":[\"b\"]}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "a", .result = .{ .exit = .{ .code = 0 } } },
        .{ .last_arg = "b", .result = .{ .exit = .{ .code = 0 } } },
    };
    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    // The cancel lands while hook a runs. Hook b does not match, so no matching hook was left out.
    var flag = std.atomic.Value(bool).init(false);
    var fake = Fake{ .scripts = &scripts, .cancel_after_call = &flag };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };
    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, &flag);
    defer outcome.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), outcome.ran);
    try std.testing.expect(!outcome.cancelled);
}

test "a matcher on another event kind tests the value" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"SessionStart\":[{\"matcher\":\"resume\",\"hooks\":[{\"type\":\"command\",\"command\":[\"resume-script\"],\"id\":\"resume-hook\"}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"stop-script\"],\"id\":\"stop-hook\"}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "resume-script", .result = .{ .exit = .{ .code = 0 } } },
        .{ .last_arg = "stop-script", .result = .{ .exit = .{ .code = 0 } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    try std.testing.expect(hookMatches(hooks[0], .session_start, "resume"));
    try std.testing.expect(!hookMatches(hooks[0], .session_start, "startup"));
    try std.testing.expect(hookMatches(hooks[1], .stop, "anything"));

    var resumed = try runner.run(alloc, hooks, .{ .name = .session_start, .scope = testScope(), .match_value = "resume" }, null);
    defer resumed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expectEqualStrings("resume-script", fake.calls.items[0].argv[0]);

    var started = try runner.run(alloc, hooks, .{ .name = .session_start, .scope = testScope(), .match_value = "startup" }, null);
    defer started.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
}

test "each hook leaves one trace line" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"one\"],\"id\":\"first\"},{\"type\":\"command\",\"command\":[\"two\"],\"id\":\"second\"}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "one", .result = .{ .exit = .{ .code = 0, .stdout = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}" } } },
        .{ .last_arg = "two", .result = .{ .exit = .{ .code = 2, .stderr = "no" } } },
    };

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    var fake = Fake{ .scripts = &scripts };
    defer fake.deinit();
    const runner = Engine{ .host = fake.asHost() };

    var outcome = try runner.run(alloc, hooks, .{ .name = .pre_tool_use, .scope = testScope(), .match_value = "shell" }, null);
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), fake.traces.items.len);
    try std.testing.expectEqualStrings("hook first PreToolUse answered in 5 ms", fake.traces.items[0]);
    try std.testing.expectEqualStrings("hook second PreToolUse answered in 5 ms", fake.traces.items[1]);
}

test "an allocation failure leaves nothing behind" {
    var no_resize = NoResize{ .child = std.testing.allocator };
    const text = "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"one\"],\"id\":\"first\"},{\"type\":\"command\",\"command\":[\"two\"],\"id\":\"second\"}]}]}}";
    const scripts = [_]Script{
        .{ .last_arg = "one", .result = .{ .exit = .{ .code = 0, .stdout = "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\"}}" } } },
        .{ .last_arg = "two", .result = .{ .exit = .{ .code = 2, .stderr = "no" } } },
    };

    try std.testing.checkAllAllocationFailures(no_resize.allocator(), runUnderFailures, .{ text, &scripts });
}

/// One planned process ending the fake host hands back.
const Planned = union(enum) {
    exit: struct { code: u8, stdout: []const u8 = "", stderr: []const u8 = "", overflow: bool = false },
    signal: struct { number: u32, stderr: []const u8 = "" },
    spawn_failed: []const u8,
    timed_out,
    cancelled,
};

/// One script the fake host answers, keyed by the last argument.
const Script = struct { last_arg: []const u8, result: Planned };

/// One process request the fake host recorded. Owned memory, freed by Fake.deinit.
const Call = struct {
    argv: [][]u8,
    stdin: []u8,
    cwd: []u8,
    session_id: ?[]u8,
    agent: ?[]u8,
    env: []host.EnvVar,
    timeout_ms: u32,
    stdout_limit: usize,
    stderr_limit: usize,
};

/// A host that answers from a script table, counts its calls, and moves a clock.
const Fake = struct {
    scripts: []const Script,
    calls: std.ArrayList(Call) = .empty,
    clock: u64 = 0,
    traces: std.ArrayList([]u8) = .empty,
    /// Set to true once `cancel_after_calls` processes have run, as a cancel that lands while a hook runs.
    cancel_after_call: ?*std.atomic.Value(bool) = null,
    cancel_after_calls: usize = 1,

    fn deinit(self: *Fake) void {
        const alloc = std.testing.allocator;
        for (self.calls.items) |*call| {
            freeStrings(alloc, call.argv);
            alloc.free(call.stdin);
            alloc.free(call.cwd);
            if (call.session_id) |id| alloc.free(id);
            if (call.agent) |names| alloc.free(names);
            for (call.env) |entry| {
                alloc.free(entry.name);
                alloc.free(entry.value);
            }
            if (call.env.len > 0) alloc.free(call.env);
        }
        self.calls.deinit(alloc);
        for (self.traces.items) |line| alloc.free(line);
        self.traces.deinit(alloc);
    }

    fn asHost(self: *Fake) host.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
        };
    }

    fn runProcess(ctx: *anyopaque, alloc: std.mem.Allocator, request: host.ProcessRequest) std.mem.Allocator.Error!host.ProcessResult {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        try self.record(request);
        if (self.cancel_after_call) |flag| {
            if (self.calls.items.len >= self.cancel_after_calls) flag.store(true, .release);
        }

        const command = if (request.argv.len > 0) request.argv[request.argv.len - 1] else "";
        for (self.scripts) |script| {
            if (!std.mem.eql(u8, script.last_arg, command)) continue;
            return switch (script.result) {
                .exit => |planned| .{ .exited = .{
                    .code = planned.code,
                    .stdout = try alloc.dupe(u8, planned.stdout),
                    .stderr = try alloc.dupe(u8, planned.stderr),
                    .stdout_overflow = planned.overflow,
                } },
                .signal => |planned| .{ .signaled = .{
                    .signal = planned.number,
                    .stderr = try alloc.dupe(u8, planned.stderr),
                } },
                .spawn_failed => |text| .{ .spawn_failed = try alloc.dupe(u8, text) },
                .timed_out => .timed_out,
                .cancelled => .cancelled,
            };
        }
        return .{ .spawn_failed = try alloc.dupe(u8, "no script") };
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.clock += 5;
        return self.clock;
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        // Out of memory drops this trace line. Tests that check traces run with memory available.
        const copy = std.testing.allocator.dupe(u8, line) catch return;
        // Out of memory after the copy: free it, so the fake does not leak.
        self.traces.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
        };
    }

    fn record(self: *Fake, request: host.ProcessRequest) std.mem.Allocator.Error!void {
        const alloc = std.testing.allocator;

        const argv = try alloc.alloc([]u8, request.argv.len);
        var argv_filled: usize = 0;
        errdefer {
            for (argv[0..argv_filled]) |item| alloc.free(item);
            alloc.free(argv);
        }
        for (request.argv, 0..) |item, index| {
            argv[index] = try alloc.dupe(u8, item);
            argv_filled += 1;
        }

        const stdin = try alloc.dupe(u8, request.stdin);
        errdefer alloc.free(stdin);
        const cwd = try alloc.dupe(u8, request.cwd);
        errdefer alloc.free(cwd);
        const session_id = if (request.session_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (session_id) |id| alloc.free(id);
        const agent = if (request.agent) |names| try alloc.dupe(u8, names) else null;
        errdefer if (agent) |names| alloc.free(names);

        const env = try alloc.alloc(host.EnvVar, request.env.len);
        var env_filled: usize = 0;
        errdefer {
            for (env[0..env_filled]) |entry| {
                alloc.free(entry.name);
                alloc.free(entry.value);
            }
            alloc.free(env);
        }
        for (request.env, 0..) |entry, index| {
            const name = try alloc.dupe(u8, entry.name);
            errdefer alloc.free(name);
            const value = try alloc.dupe(u8, entry.value);
            env[index] = .{ .name = name, .value = value };
            env_filled += 1;
        }

        try self.calls.append(alloc, .{
            .argv = argv,
            .stdin = stdin,
            .cwd = cwd,
            .session_id = session_id,
            .agent = agent,
            .env = env,
            .timeout_ms = request.timeout_ms,
            .stdout_limit = request.stdout_limit,
            .stderr_limit = request.stderr_limit,
        });
    }
};

/// The event scope every test shares.
fn testScope() event.Scope {
    return .{
        .surface = .interactive,
        .session_id = "s1",
        .cwd = "/Users/example/p",
        .project_dir = "/Users/example/p",
        .permission_mode = "auto",
    };
}

fn loadHooks(alloc: std.mem.Allocator, file: *config.File) std.mem.Allocator.Error![]const *const config.Hook {
    const pointers = try alloc.alloc(*const config.Hook, file.hooks.len);
    for (file.hooks, 0..) |*hook, index| pointers[index] = hook;
    return pointers;
}

fn freeStrings(alloc: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| alloc.free(item);
    if (items.len > 0) alloc.free(items);
}

/// Counts how often a builtin ran.
const Counter = struct { runs: usize = 0 };

fn dingRun(ctx: *anyopaque, ev: *const event.Event) answer.Answer {
    _ = ctx;
    _ = ev;
    return .{ .system_message = "ding" };
}

fn countRun(ctx: *anyopaque, ev: *const event.Event) answer.Answer {
    _ = ev;
    const counter: *Counter = @ptrCast(@alignCast(ctx));
    counter.runs += 1;
    return .{};
}

/// One run of the engine under an allocator that may fail, for the failure sweep.
fn runUnderFailures(alloc: std.mem.Allocator, text: []const u8, scripts: []const Script) !void {
    var fake = Fake{ .scripts = scripts };
    defer fake.deinit();

    var file = try config.parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    const hooks = try loadHooks(alloc, &file);
    defer alloc.free(hooks);

    const runner = Engine{ .host = fake.asHost() };
    var outcome = try runner.run(alloc, hooks, .{
        .name = .pre_tool_use,
        .scope = testScope(),
        .match_value = "shell",
    }, null);
    defer outcome.deinit(alloc);
}

/// An allocator that forwards to a child and never grows memory in place, so every
/// allocation sequence is the same on every run of the failure sweep.
const NoResize = struct {
    child: std.mem.Allocator,

    fn allocator(self: *NoResize) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *NoResize = @ptrCast(@alignCast(ctx));
        return self.child.vtable.alloc(self.child.ptr, len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *NoResize = @ptrCast(@alignCast(ctx));
        self.child.vtable.free(self.child.ptr, memory, alignment, ret_addr);
    }
};
