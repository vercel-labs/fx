//! The variables fx gives a program that its agent starts.
//!
//! This file owns every such name and the value each program gets
//! (`RULES.md` R1.8). Each place that starts a program for the agent takes
//! the list from here: a command's environment map through `apply`, and an
//! interactive terminal's shell, which a helper process starts, through the
//! startup text that `shell_resolver.buildBootstrap` writes from `variables`.
//!
//! It also decides which inherited variables a program loses when the person
//! turns on `env_secrets.remove` (`secretVerdict`, `removeSecrets`): every
//! command, terminal, hook, MCP stdio server, and command helper fx starts
//! takes the same rule. Off by default, a program gets fx's environment as
//! it is.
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
    /// The chat of the outer fx, when a command of another fx started this
    /// fx: the `session_id` that this fx itself started with. Null for an fx
    /// that no other fx started. Only the direct outer chat; never its names.
    parent_session_id: ?[]const u8 = null,
    /// The absolute path of the fx that runs the agent, so a program reaches
    /// the same build. Null when fx cannot name its own executable.
    executable: ?[]const u8 = null,
    /// Whether the terminal the person sees is light, as fx detected it.
    /// Null when fx does not know, which leaves a program's inherited
    /// `COLORFGBG` alone.
    terminal_light: ?bool = null,

    pub fn eql(self: Identity, other: Identity) bool {
        return optionalEql(self.session_id, other.session_id) and
            optionalEql(self.agent, other.agent) and
            optionalEql(self.parent_session_id, other.parent_session_id) and
            optionalEql(self.executable, other.executable) and
            self.terminal_light == other.terminal_light;
    }

    /// A copy whose slices `alloc` owns; `free` releases it.
    pub fn dupe(self: Identity, alloc: std.mem.Allocator) std.mem.Allocator.Error!Identity {
        const session_id = try dupeOptional(alloc, self.session_id);
        errdefer if (session_id) |id| alloc.free(id);
        const agent = try dupeOptional(alloc, self.agent);
        errdefer if (agent) |names| alloc.free(names);
        const parent_session_id = try dupeOptional(alloc, self.parent_session_id);
        errdefer if (parent_session_id) |id| alloc.free(id);
        return .{
            .session_id = session_id,
            .agent = agent,
            .parent_session_id = parent_session_id,
            .executable = try dupeOptional(alloc, self.executable),
            .terminal_light = self.terminal_light,
        };
    }

    /// Frees a copy that `dupe` made with `alloc`.
    pub fn free(self: Identity, alloc: std.mem.Allocator) void {
        if (self.session_id) |id| alloc.free(id);
        if (self.agent) |names| alloc.free(names);
        if (self.parent_session_id) |id| alloc.free(id);
        if (self.executable) |path| alloc.free(path);
    }
};

/// One variable fx gives a program. A value replaces any value the program
/// would inherit from fx's own environment; a null value removes the
/// inherited one, so an outer fx's value never passes through. With
/// `keep_inherited`, fx has no value of its own and leaves the inherited
/// one, whatever it is.
pub const Variable = struct {
    name: []const u8,
    value: ?[]const u8,
    keep_inherited: bool = false,
};

/// The variable that holds `Identity.session_id`.
pub const session_id_name = "FX_SESSION_ID";
/// The variable that holds `Identity.agent`.
pub const agent_name = "FX_AGENT";
/// The variable that holds `Identity.parent_session_id`. fx never reads it.
pub const parent_session_id_name = "FX_PARENT_SESSION_ID";
/// The variable that holds `Identity.executable`. fx never reads it.
pub const executable_name = "FX_BIN";
/// The variables that hold a command's access to its chat through the `fx mcp
/// call` bridge: the socket and the command's own token. Only a command that
/// the bridge registered gets them, from `tool_bridge` `Registration.environment`,
/// set after `apply`. Every other program loses the ones it would inherit, so
/// a program of an fx that an outer fx's command started never reaches the
/// outer chat as that command.
pub const bridge_socket_name = "FX_MCP_CALL_SOCKET";
pub const bridge_token_name = "FX_MCP_CALL_TOKEN";

/// The variable that holds `Identity.terminal_light`, as "foreground;
/// background" palette numbers, the form vim, bat, delta, and fx read.
pub const colorfgbg_name = "COLORFGBG";

/// Every variable a program of fx's agent gets, in the order a shell sets them.
/// The values borrow from `identity`.
pub fn variables(identity: Identity) [8]Variable {
    return .{
        // Tells a program that fx's agent started it. fx reads the same name to
        // tell its own agent from another one (`hooks_host/trust.zig` `refusedForAgent`).
        .{ .name = "AI_AGENT", .value = "fx" },
        .{ .name = session_id_name, .value = nonEmpty(identity.session_id) },
        .{ .name = agent_name, .value = nonEmpty(identity.agent) },
        .{ .name = parent_session_id_name, .value = nonEmpty(identity.parent_session_id) },
        .{ .name = executable_name, .value = nonEmpty(identity.executable) },
        // Tells a program whether the terminal is light or dark: white text on
        // black for dark, black on white for light.
        if (identity.terminal_light) |light|
            .{ .name = colorfgbg_name, .value = if (light) "0;15" else "15;0" }
        else
            .{ .name = colorfgbg_name, .value = null, .keep_inherited = true },
        .{ .name = bridge_socket_name, .value = null },
        .{ .name = bridge_token_name, .value = null },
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

/// The person's rule for secrets in a program's environment: the profile's
/// `env_secrets` group, or its `FX_ENV_SECRETS_REMOVE` and
/// `FX_ENV_SECRETS_KEEP` overrides. Off, fx passes on the environment as it
/// is. Slices are borrowed.
pub const Secrets = struct {
    /// Remove the variables whose name or value looks like a secret.
    remove: bool,
    /// Exact names to pass on even when `remove` is on.
    keep: []const []const u8 = &.{},
    /// Whether a value has one of the token shapes fx's masker knows
    /// (`text_utils.hasSecretValue`). Passed in, since this module imports
    /// only `std`.
    looks_secret: *const fn (value: []const u8) bool,

    /// Today's environment: nothing is removed.
    pub const off: Secrets = .{ .remove = false, .looks_secret = noValueLooksSecret };

    pub fn eql(self: Secrets, other: Secrets) bool {
        if (self.remove != other.remove or self.keep.len != other.keep.len) return false;
        for (self.keep, other.keep) |a, b| if (!std.mem.eql(u8, a, b)) return false;
        return true;
    }
};

fn noValueLooksSecret(_: []const u8) bool {
    return false;
}

/// What happens to one variable under a `Secrets` rule.
pub const Verdict = enum {
    /// Not a secret, or the rule is off: the program gets it.
    pass,
    /// A name fx always passes on: the GitHub tokens and the proxy settings.
    kept_by_fx,
    /// A name in `Secrets.keep`.
    kept_by_you,
    /// Removed: the name ends in `_TOKEN`, `_SECRET`, `_KEY`, or
    /// `_PASSWORD`, or is one of those words.
    removed_by_name,
    /// Removed: the value has a token shape fx's masker knows.
    removed_by_value,

    pub fn removes(self: Verdict) bool {
        return self == .removed_by_name or self == .removed_by_value;
    }
};

/// The names fx passes on whatever their value: the GitHub CLI's tokens,
/// which a person's `gh` and `git` need, and the proxy settings, upper and
/// lower case.
pub const kept_names = [_][]const u8{
    "GH_TOKEN",   "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
    "HTTP_PROXY", "HTTPS_PROXY",  "NO_PROXY",            "ALL_PROXY",
    "http_proxy", "https_proxy",  "no_proxy",            "all_proxy",
};

/// The name endings that mark a secret, compared in any ASCII case.
pub const secret_name_suffixes = [_][]const u8{ "_TOKEN", "_SECRET", "_KEY", "_PASSWORD" };

/// What `secrets` does with the variable `name`, whose value has a secret's
/// shape when `value_looks_secret`. The first rule that matches wins: the
/// rule off, a name fx keeps, a name the person keeps, a secret's name, a
/// secret's value. Pure.
pub fn secretVerdict(secrets: Secrets, name: []const u8, value_looks_secret: bool) Verdict {
    if (!secrets.remove) return .pass;
    for (kept_names) |kept| if (std.mem.eql(u8, name, kept)) return .kept_by_fx;
    for (secrets.keep) |kept| if (std.mem.eql(u8, name, kept)) return .kept_by_you;
    if (isSecretName(name)) return .removed_by_name;
    if (value_looks_secret) return .removed_by_value;
    return .pass;
}

/// Whether `name` ends in one of `secret_name_suffixes`, or is one of them
/// without its `_`, in any ASCII case.
pub fn isSecretName(name: []const u8) bool {
    for (secret_name_suffixes) |suffix| {
        if (name.len >= suffix.len and std.ascii.eqlIgnoreCase(name[name.len - suffix.len ..], suffix)) return true;
        if (std.ascii.eqlIgnoreCase(name, suffix[1..])) return true;
    }
    return false;
}

/// How many variables `removeSecrets` removed and kept.
pub const Removed = struct {
    removed: usize = 0,
    kept_by_fx: usize = 0,
    kept_by_you: usize = 0,
};

/// Removes from `environment` each variable that `secrets` removes. The
/// other variables stay in their order. With the rule off it touches nothing.
pub fn removeSecrets(environment: *std.process.Environ.Map, secrets: Secrets) Removed {
    var counts: Removed = .{};
    if (!secrets.remove) return counts;
    var index = environment.count();
    while (index > 0) {
        index -= 1;
        const name = environment.keys()[index];
        const value = environment.values()[index];
        switch (secretVerdict(secrets, name, secrets.looks_secret(value))) {
            .pass => {},
            .kept_by_fx => counts.kept_by_fx += 1,
            .kept_by_you => counts.kept_by_you += 1,
            .removed_by_name, .removed_by_value => {
                _ = environment.orderedRemove(name);
                counts.removed += 1;
            },
        }
    }
    return counts;
}

/// Everything fx decides about one program's environment: who started it and
/// the person's rule for secrets. Each place that starts a program names both.
pub const Launch = struct {
    identity: Identity,
    secrets: Secrets,
};

/// Removes the secrets `launch.secrets` removes, then sets or removes every
/// variable of `variables(launch.identity)`, so fx's own variables are always
/// the ones it sets.
pub fn apply(environment: *std.process.Environ.Map, launch: Launch) std.mem.Allocator.Error!Removed {
    const counts = removeSecrets(environment, launch.secrets);
    try applyIdentity(environment, launch.identity);
    return counts;
}

fn applyIdentity(environment: *std.process.Environ.Map, identity: Identity) std.mem.Allocator.Error!void {
    for (variables(identity)) |variable| {
        if (variable.keep_inherited) continue;
        if (variable.value) |value| {
            try environment.put(variable.name, value);
        } else {
            _ = environment.swapRemove(variable.name);
        }
    }
}

/// Whether `name` is one of the `fx mcp call` bridge's names.
pub fn isBridgeName(name: []const u8) bool {
    return std.mem.eql(u8, name, bridge_socket_name) or std.mem.eql(u8, name, bridge_token_name);
}

/// Removes the `fx mcp call` bridge's names from `environment`. A program
/// that fx starts before its own setup applies `variables`, such as a shell
/// that reads the user's startup files, takes the environment this leaves, so
/// those files never get the access an outer fx's command gave this fx.
pub fn removeBridgeNames(environment: *std.process.Environ.Map) void {
    _ = environment.swapRemove(bridge_socket_name);
    _ = environment.swapRemove(bridge_token_name);
}

/// An empty value names nothing.
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn dupeOptional(alloc: std.mem.Allocator, value: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    return if (value) |text| try alloc.dupe(u8, text) else null;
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

    try applyIdentity(&environment, .{});

    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqual(@as(usize, 2), environment.count());
}

test "a program gets its agent's session, and no inherited one when the agent has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_SESSION_ID", "outer-session");

    try applyIdentity(&environment, .{ .session_id = "inner-session" });
    try std.testing.expectEqualStrings("inner-session", environment.get("FX_SESSION_ID").?);

    try applyIdentity(&environment, .{});
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);

    try environment.put("FX_SESSION_ID", "outer-session");
    try applyIdentity(&environment, .{ .session_id = "" });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
}

test "a subagent's program gets the chat and the subagent's names, and the top agent's gets no names" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_AGENT", "outer-agent");

    try applyIdentity(&environment, .{ .session_id = "chat-1", .agent = "reviewer/helper" });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("reviewer/helper", environment.get("FX_AGENT").?);

    try applyIdentity(&environment, .{ .session_id = "chat-1" });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expect(environment.get("FX_AGENT") == null);
}

test "a program gets the outer chat, and no inherited one when fx has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");

    try applyIdentity(&environment, .{ .session_id = "inner-chat", .parent_session_id = "outer-chat" });
    try std.testing.expectEqualStrings("inner-chat", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("outer-chat", environment.get("FX_PARENT_SESSION_ID").?);

    // A run with no chat of its own, as `fx ask --no-save`, still names the outer one.
    try applyIdentity(&environment, .{ .parent_session_id = "outer-chat" });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
    try std.testing.expectEqualStrings("outer-chat", environment.get("FX_PARENT_SESSION_ID").?);

    try applyIdentity(&environment, .{ .session_id = "inner-chat" });
    try std.testing.expect(environment.get("FX_PARENT_SESSION_ID") == null);

    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");
    try applyIdentity(&environment, .{ .parent_session_id = "" });
    try std.testing.expect(environment.get("FX_PARENT_SESSION_ID") == null);
}

test "a program gets the fx that runs it, and no inherited one when fx cannot name itself" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_BIN", "/outer/fx");

    try applyIdentity(&environment, .{ .executable = "/opt/fx/bin/fx" });
    try std.testing.expectEqualStrings("/opt/fx/bin/fx", environment.get("FX_BIN").?);

    try applyIdentity(&environment, .{});
    try std.testing.expect(environment.get("FX_BIN") == null);

    try environment.put("FX_BIN", "/outer/fx");
    try applyIdentity(&environment, .{ .executable = "" });
    try std.testing.expect(environment.get("FX_BIN") == null);
}

test "a program loses the fx mcp call names it would inherit" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_MCP_CALL_SOCKET", "/tmp/fx-mcp-outer/s");
    try environment.put("FX_MCP_CALL_TOKEN", "outer-token");
    try environment.put("PATH", "/usr/bin");

    try applyIdentity(&environment, .{ .session_id = "inner-chat" });

    try std.testing.expect(environment.get("FX_MCP_CALL_SOCKET") == null);
    try std.testing.expect(environment.get("FX_MCP_CALL_TOKEN") == null);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
}

test "a program that starts before fx's setup loses only the fx mcp call names" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put(bridge_socket_name, "/tmp/fx-mcp-outer/s");
    try environment.put(bridge_token_name, "outer-token");
    try environment.put("PATH", "/usr/bin");
    try environment.put(session_id_name, "outer-session");
    removeBridgeNames(&environment);
    try std.testing.expect(environment.get(bridge_socket_name) == null);
    try std.testing.expect(environment.get(bridge_token_name) == null);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqualStrings("outer-session", environment.get(session_id_name).?);
    try std.testing.expect(isBridgeName(bridge_socket_name) and isBridgeName(bridge_token_name));
    try std.testing.expect(!isBridgeName("FX_MCP_CALL") and !isBridgeName(session_id_name));
}

test "an identity's copy owns its names and equals the original" {
    const original: Identity = .{
        .session_id = "chat-1",
        .agent = "reviewer",
        .parent_session_id = "outer-chat",
        .executable = "/opt/fx/bin/fx",
    };
    const copy = try original.dupe(std.testing.allocator);
    defer copy.free(std.testing.allocator);
    try std.testing.expect(copy.eql(original));
    try std.testing.expect(copy.agent.?.ptr != original.agent.?.ptr);
    try std.testing.expect(copy.parent_session_id.?.ptr != original.parent_session_id.?.ptr);
    try std.testing.expect(copy.executable.?.ptr != original.executable.?.ptr);
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .agent = "reviewer", .parent_session_id = "outer-chat" }));
    try std.testing.expect(!copy.eql(.{
        .session_id = "chat-1",
        .agent = "reviewer",
        .parent_session_id = "outer-chat",
        .executable = "/other/fx",
    }));
    // Each one differs from the copy in one field only.
    const bin = "/opt/fx/bin/fx";
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .parent_session_id = "outer-chat", .executable = bin }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .agent = "reviewer", .executable = bin }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-1", .agent = "reviewer", .parent_session_id = "other-chat", .executable = bin }));
    try std.testing.expect(!copy.eql(.{ .session_id = "chat-2", .agent = "reviewer", .parent_session_id = "outer-chat", .executable = bin }));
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

test "a program gets the terminal's mode in COLORFGBG, and keeps its own when fx does not know it" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put(colorfgbg_name, "7;0");

    try applyIdentity(&environment, .{});
    try std.testing.expectEqualStrings("7;0", environment.get(colorfgbg_name).?);

    try applyIdentity(&environment, .{ .terminal_light = true });
    try std.testing.expectEqualStrings("0;15", environment.get(colorfgbg_name).?);
    try applyIdentity(&environment, .{ .terminal_light = false });
    try std.testing.expectEqualStrings("15;0", environment.get(colorfgbg_name).?);

    var bare = std.process.Environ.Map.init(std.testing.allocator);
    defer bare.deinit();
    try applyIdentity(&bare, .{});
    try std.testing.expect(bare.get(colorfgbg_name) == null);
}

fn tokenShapeForTest(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "sk-") or std.mem.startsWith(u8, value, "AKIA") or
        std.mem.startsWith(u8, value, "ghp_") or std.mem.find(u8, value, ":p@") != null;
}

const remove_for_test: Secrets = .{ .remove = true, .looks_secret = tokenShapeForTest };

test "off, every variable passes on, secret or not" {
    for ([_][]const u8{ "AI_GATEWAY_API_KEY", "OPENAI_API_KEY", "GH_TOKEN", "PATH" }) |name| {
        try std.testing.expectEqual(Verdict.pass, secretVerdict(.off, name, true));
        try std.testing.expectEqual(Verdict.pass, secretVerdict(.{ .remove = false, .looks_secret = tokenShapeForTest }, name, true));
    }
}

test "on, each row of the proposal's table gets its verdict" {
    const Row = struct { name: []const u8, value: []const u8, want: Verdict };
    const rows = [_]Row{
        // Removed by name.
        .{ .name = "AI_GATEWAY_API_KEY", .value = "vck_x", .want = .removed_by_name },
        .{ .name = "OPENAI_API_KEY", .value = "x", .want = .removed_by_name },
        .{ .name = "VERCEL_OIDC_TOKEN", .value = "eyJx", .want = .removed_by_name },
        .{ .name = "AWS_SECRET_ACCESS_KEY", .value = "x", .want = .removed_by_name },
        .{ .name = "AWS_SESSION_TOKEN", .value = "x", .want = .removed_by_name },
        .{ .name = "NPM_TOKEN", .value = "x", .want = .removed_by_name },
        .{ .name = "DB_PASSWORD", .value = "x", .want = .removed_by_name },
        .{ .name = "CLIENT_SECRET", .value = "x", .want = .removed_by_name },
        .{ .name = "npm_config_api_key", .value = "x", .want = .removed_by_name },
        .{ .name = "TOKEN", .value = "x", .want = .removed_by_name },
        .{ .name = "Secret", .value = "x", .want = .removed_by_name },
        .{ .name = "PASSWORD", .value = "x", .want = .removed_by_name },
        .{ .name = "GPG_KEY", .value = "0xABCD", .want = .removed_by_name },
        .{ .name = "SORT_KEY", .value = "name", .want = .removed_by_name },
        // Removed by value.
        .{ .name = "AWS_ACCESS_KEY_ID", .value = "AKIAIOSFODNN7EXAMPLE", .want = .removed_by_value },
        .{ .name = "DATABASE_URL", .value = "postgres://u:p@h/db", .want = .removed_by_value },
        .{ .name = "X", .value = "sk-abcdefghijklmnop", .want = .removed_by_value },
        // Kept by fx, whatever the value.
        .{ .name = "GH_TOKEN", .value = "ghp_x", .want = .kept_by_fx },
        .{ .name = "GITHUB_TOKEN", .value = "ghp_x", .want = .kept_by_fx },
        .{ .name = "GH_ENTERPRISE_TOKEN", .value = "x", .want = .kept_by_fx },
        .{ .name = "GITHUB_ENTERPRISE_TOKEN", .value = "x", .want = .kept_by_fx },
        .{ .name = "HTTPS_PROXY", .value = "http://u:p@proxy", .want = .kept_by_fx },
        .{ .name = "HTTP_PROXY", .value = "http://u:p@proxy", .want = .kept_by_fx },
        .{ .name = "NO_PROXY", .value = "localhost", .want = .kept_by_fx },
        .{ .name = "ALL_PROXY", .value = "socks5://u:p@proxy", .want = .kept_by_fx },
        .{ .name = "http_proxy", .value = "http://u:p@proxy", .want = .kept_by_fx },
        .{ .name = "https_proxy", .value = "http://u:p@proxy", .want = .kept_by_fx },
        .{ .name = "no_proxy", .value = "localhost", .want = .kept_by_fx },
        .{ .name = "all_proxy", .value = "socks5://u:p@proxy", .want = .kept_by_fx },
        // Passed on: no secret name and no secret value.
        .{ .name = "PATH", .value = "/usr/bin", .want = .pass },
        .{ .name = "HOME", .value = "/home/u", .want = .pass },
        .{ .name = "SSH_AUTH_SOCK", .value = "/tmp/ssh", .want = .pass },
        .{ .name = "TOKENIZERS_PARALLELISM", .value = "false", .want = .pass },
        .{ .name = "KEYCHAIN_PATH", .value = "/k", .want = .pass },
        .{ .name = "MY_KEYS", .value = "a", .want = .pass },
        .{ .name = "FX_ENV_SECRETS_KEEP", .value = "A", .want = .pass },
        .{ .name = "FX_SESSION_ID", .value = "s", .want = .pass },
    };
    for (rows) |row| {
        errdefer std.debug.print("row {s}={s}\n", .{ row.name, row.value });
        try std.testing.expectEqual(row.want, secretVerdict(remove_for_test, row.name, tokenShapeForTest(row.value)));
    }
    // A proxy setting in another case is not a name fx keeps.
    try std.testing.expectEqual(Verdict.removed_by_value, secretVerdict(remove_for_test, "Https_Proxy", true));
}

test "a name the person keeps passes on, and only that exact name" {
    const secrets: Secrets = .{ .remove = true, .keep = &.{ "STRIPE_SECRET_KEY", "DATABASE_URL" }, .looks_secret = tokenShapeForTest };
    try std.testing.expectEqual(Verdict.kept_by_you, secretVerdict(secrets, "STRIPE_SECRET_KEY", false));
    try std.testing.expectEqual(Verdict.kept_by_you, secretVerdict(secrets, "DATABASE_URL", true));
    try std.testing.expectEqual(Verdict.removed_by_name, secretVerdict(secrets, "stripe_secret_key", false));
    try std.testing.expectEqual(Verdict.removed_by_name, secretVerdict(secrets, "STRIPE_SECRET_KEY2_KEY", false));
    // fx's own list wins over the person's: it is kept either way.
    const both: Secrets = .{ .remove = true, .keep = &.{"GH_TOKEN"}, .looks_secret = tokenShapeForTest };
    try std.testing.expectEqual(Verdict.kept_by_fx, secretVerdict(both, "GH_TOKEN", true));
}

test "removeSecrets removes only what the rule removes, keeps the rest in order, and touches nothing when off" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const pairs = [_][2][]const u8{
        .{ "PATH", "/usr/bin" },
        .{ "OPENAI_API_KEY", "sk-abcdefghijklmnop" },
        .{ "GH_TOKEN", "ghp_x" },
        .{ "HOME", "/home/u" },
        .{ "AWS_ACCESS_KEY_ID", "AKIAIOSFODNN7EXAMPLE" },
        .{ "STRIPE_SECRET_KEY", "rk_x" },
        .{ "LANG", "C" },
    };
    for (pairs) |pair| try environment.put(pair[0], pair[1]);

    try std.testing.expectEqual(Removed{}, removeSecrets(&environment, .off));
    try std.testing.expectEqual(pairs.len, environment.count());

    const secrets: Secrets = .{ .remove = true, .keep = &.{"STRIPE_SECRET_KEY"}, .looks_secret = tokenShapeForTest };
    try std.testing.expectEqual(Removed{ .removed = 2, .kept_by_fx = 1, .kept_by_you = 1 }, removeSecrets(&environment, secrets));
    const left = [_][]const u8{ "PATH", "GH_TOKEN", "HOME", "STRIPE_SECRET_KEY", "LANG" };
    try std.testing.expectEqual(left.len, environment.count());
    for (left, environment.keys()) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "apply removes the secrets first, so fx's own variables and a registered bridge token still arrive" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_GATEWAY_API_KEY", "vck_secret");
    try environment.put("FX_MCP_CALL_TOKEN", "outer-token");
    try environment.put("PATH", "/usr/bin");

    const counts = try apply(&environment, .{ .identity = .{ .session_id = "chat-1" }, .secrets = remove_for_test });
    try std.testing.expectEqual(@as(usize, 2), counts.removed);
    try std.testing.expect(environment.get("AI_GATEWAY_API_KEY") == null);
    try std.testing.expectEqualStrings("chat-1", environment.get(session_id_name).?);
    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);

    var kept = std.process.Environ.Map.init(std.testing.allocator);
    defer kept.deinit();
    try kept.put("AI_GATEWAY_API_KEY", "vck_secret");
    _ = try apply(&kept, .{ .identity = .{}, .secrets = .off });
    try std.testing.expectEqualStrings("vck_secret", kept.get("AI_GATEWAY_API_KEY").?);
}

test "two rules are equal only with the same switch and the same kept names in order" {
    try std.testing.expect(Secrets.off.eql(.{ .remove = false, .looks_secret = tokenShapeForTest }));
    try std.testing.expect(!Secrets.off.eql(remove_for_test));
    const a: Secrets = .{ .remove = true, .keep = &.{ "A", "B" }, .looks_secret = tokenShapeForTest };
    try std.testing.expect(a.eql(.{ .remove = true, .keep = &.{ "A", "B" }, .looks_secret = tokenShapeForTest }));
    try std.testing.expect(!a.eql(.{ .remove = true, .keep = &.{"A"}, .looks_secret = tokenShapeForTest }));
    try std.testing.expect(!a.eql(.{ .remove = true, .keep = &.{ "A", "C" }, .looks_secret = tokenShapeForTest }));
}
