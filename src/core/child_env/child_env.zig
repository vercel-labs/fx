//! The variables fx gives a program that its agent starts.
//!
//! This file owns every such name and the value each program gets
//! (`RULES.md` A4). Each place that starts a program for the agent takes
//! the list from here: a command's environment map through `apply`, and an
//! interactive terminal's shell, which a helper process starts, through the
//! startup text that `shell_resolver.buildBootstrapWithPathRestore` writes from `variables`.
//! Each one says through `Tell` whether the program learns where it runs.
//!
//! It also owns fx's built-in credential variable names and removes the stripped
//! ones from a child's environment (`own_credential_names`, `removeOwnCredentials`,
//! intentionally preserving `VERCEL_OIDC_TOKEN`), and decides which of fx's
//! variables a program loses when the `remove_env_secrets` experiment is on
//! (`secretVerdict`, `removeSecrets`). The caller hands in the rule (`Secrets`).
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

/// What a program learns about where it runs. Without `identity`, the
/// variables that say it, `FX_SESSION_ID`, `FX_AGENT`, `FX_PARENT_SESSION_ID`,
/// and `FX_BIN`, are removed, so a value inherited from an outer fx never
/// passes through either, and fx sets neither `FX_SOCKET` nor `FX_TOKEN`: a
/// command that the bridge registered gets its access only under the older
/// names (`givenBridgeNames`), and a person's own values of the new names
/// pass through as they would without fx (`ownedBridgeNames`). fx removes
/// them only when they hold an outer fx's access (`holdsAccess`).
/// The caller decides, from the `child_cooperation` experiment
/// (`src/core/config/experiments.zig`); this file imports only `std`, so it
/// cannot read it.
pub const Tell = struct {
    identity: bool,
};

/// One variable fx gives a program. A value replaces any value the program
/// would inherit from fx's own environment; a null value removes the
/// inherited one, so an outer fx's value never passes through. With
/// `keep_inherited`, fx has no value of its own and leaves the inherited
/// one, whatever it is.
const Variable = struct {
    name: []const u8,
    value: ?[]const u8,
    keep_inherited: bool = false,
};

/// The variable that holds `Identity.session_id`.
pub const session_id_name = "FX_SESSION_ID";
/// The variable that holds `Identity.agent`.
pub const agent_name = "FX_AGENT";
/// The variable that holds `Identity.parent_session_id`. fx never reads it.
const parent_session_id_name = "FX_PARENT_SESSION_ID";
/// The variable that holds `Identity.executable`. fx never reads it.
const executable_name = "FX_BIN";
/// The two variables that hold a command's access to its chat through the
/// bridge (`tool_bridge`): the socket's path and the command's own token.
const BridgeNames = struct {
    socket: []const u8,
    token: []const u8,
};

/// The names of a command's access, in the order a client reads them:
/// `FX_SOCKET` and `FX_TOKEN`, then `FX_MCP_CALL_SOCKET` and
/// `FX_MCP_CALL_TOKEN`, the names `fx mcp call` read before them, which fx
/// still sets so a client that reads only those keeps working. Only a
/// command that the bridge registered gets them, from `tool_bridge`
/// `Registration.environment`, set after `apply`. Every other program loses
/// the ones it would inherit, so a program of an fx that an outer fx's
/// command started never reaches the outer chat as that command.
pub const bridge_names = [_]BridgeNames{
    .{ .socket = socket_name, .token = token_name },
    .{ .socket = mcp_call_socket_name, .token = mcp_call_token_name },
};
/// The variable that holds the bridge socket's path.
pub const socket_name = "FX_SOCKET";
/// The variable that holds the command's own token for the bridge.
pub const token_name = "FX_TOKEN";
/// The variable `fx mcp call` read the socket's path from before `FX_SOCKET`.
pub const mcp_call_socket_name = "FX_MCP_CALL_SOCKET";
/// The variable `fx mcp call` read the token from before `FX_TOKEN`.
pub const mcp_call_token_name = "FX_MCP_CALL_TOKEN";

/// The variable that holds the Vercel AI Gateway API key.
pub const ai_gateway_api_key_name = "AI_GATEWAY_API_KEY";
/// The variable that holds the Vercel OIDC token.
pub const vercel_oidc_token_name = "VERCEL_OIDC_TOKEN";
/// The variable that holds the Gemini API key.
pub const gemini_api_key_name = "GEMINI_API_KEY";

/// Built-in credential environment variables owned by fx that
/// `removeOwnCredentials` strips from child environments. `VERCEL_OIDC_TOKEN`
/// is intentionally preserved so workload-identity federation helpers continue
/// to receive it.
pub const own_credential_names = [_][]const u8{
    ai_gateway_api_key_name,
    gemini_api_key_name,
};

/// Every name of `bridge_names`, each socket before its token.
pub const bridge_variable_names: [bridge_names.len * 2][]const u8 = names: {
    var names: [bridge_names.len * 2][]const u8 = undefined;
    for (bridge_names, 0..) |pair, index| {
        names[2 * index] = pair.socket;
        names[2 * index + 1] = pair.token;
    }
    break :names names;
};

/// The names under which a registered command gets its access, the end of
/// `bridge_names`: the older names always, and `FX_SOCKET` and `FX_TOKEN`
/// too while it learns where it runs (`Tell.identity`).
pub fn givenBridgeNames(tell: Tell) []const BridgeNames {
    return if (tell.identity) &bridge_names else bridge_names[1..];
}

/// The bridge's names that fx owns in the programs it starts, the end of
/// `bridge_variable_names`: the names of `givenBridgeNames`. Every program
/// loses the ones it would inherit, so an outer fx's access never passes
/// through. While the experiment is off, fx owns only the older names, and
/// removes `FX_SOCKET` and `FX_TOKEN` only when they hold an outer fx's
/// access (`holdsAccess`).
fn ownedBridgeNames(tell: Tell) []const []const u8 {
    return bridge_variable_names[bridge_variable_names.len - 2 * givenBridgeNames(tell).len ..];
}

/// The variable that holds `Identity.terminal_light`, as "foreground;
/// background" palette numbers, the form vim, bat, delta, and fx read.
const colorfgbg_name = "COLORFGBG";

/// Every variable a program of fx's agent gets, in the order a shell sets them.
/// The values borrow from `identity`.
pub fn variables(identity: Identity, tell: Tell) [6 + bridge_variable_names.len]Variable {
    const told: Identity = if (tell.identity) identity else .{};
    return .{
        // Tells a program that fx's agent started it. fx reads the same name to
        // tell its own agent from another one (`hooks_host/trust.zig` `refusedForAgent`).
        .{ .name = "AI_AGENT", .value = "fx" },
        .{ .name = session_id_name, .value = nonEmpty(told.session_id) },
        .{ .name = agent_name, .value = nonEmpty(told.agent) },
        .{ .name = parent_session_id_name, .value = nonEmpty(told.parent_session_id) },
        .{ .name = executable_name, .value = nonEmpty(told.executable) },
        // Tells a program whether the terminal is light or dark: white text on
        // black for dark, black on white for light.
        if (identity.terminal_light) |light|
            .{ .name = colorfgbg_name, .value = if (light) "0;15" else "15;0" }
        else
            .{ .name = colorfgbg_name, .value = null, .keep_inherited = true },
        // fx owns the new names only while the experiment is on
        // (`ownedBridgeNames`); `apply` also removes them when they hold an
        // outer fx's access (`holdsAccess`).
        .{ .name = bridge_variable_names[0], .value = null, .keep_inherited = !tell.identity },
        .{ .name = bridge_variable_names[1], .value = null, .keep_inherited = !tell.identity },
        .{ .name = bridge_variable_names[2], .value = null },
        .{ .name = bridge_variable_names[3], .value = null },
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

/// Sets or removes every variable of `variables(identity, tell)` in
/// `environment`, after it loses every bridge name that holds fx's access
/// (`removeBridgeNames`).
pub fn apply(environment: *std.process.Environ.Map, identity: Identity, tell: Tell) std.mem.Allocator.Error!void {
    removeBridgeNames(environment, tell);
    for (variables(identity, tell)) |variable| {
        if (variable.keep_inherited) continue;
        if (variable.value) |value| {
            try environment.put(variable.name, value);
        } else {
            _ = environment.swapRemove(variable.name);
        }
    }
}

/// Whether `name` is one of the bridge's names that fx owns under `tell`
/// (`ownedBridgeNames`).
pub fn isBridgeName(name: []const u8, tell: Tell) bool {
    for (ownedBridgeNames(tell)) |bridge_name| {
        if (std.mem.eql(u8, name, bridge_name)) return true;
    }
    return false;
}

/// Which of `bridge_variable_names` hold fx's access in an environment whose
/// values of them, in that order, are `values`: the names fx owns under
/// `tell` (`ownedBridgeNames`), and, while fx owns only the older names, each
/// new name that holds its older name's value. An outer fx that told its
/// command where it runs gave that command the same access under both
/// names, so a new name with the older name's value is that fx's access,
/// which never passes through to a program of this fx either. A person's
/// own value of a new name, for another tool, never holds fx's socket and
/// token, so it still passes through.
pub fn holdsAccess(tell: Tell, values: *const [bridge_variable_names.len]?[]const u8) [bridge_variable_names.len]bool {
    var held: [bridge_variable_names.len]bool = @splat(false);
    const owned_from = bridge_variable_names.len - ownedBridgeNames(tell).len;
    // The older names, whose values the new ones are checked against.
    const older_from = bridge_variable_names.len - 2;
    for (&held, values, 0..) |*flag, value, index| {
        if (index >= owned_from) {
            flag.* = true;
            continue;
        }
        const older = values[older_from + index % 2] orelse continue;
        flag.* = std.mem.eql(u8, value orelse continue, older);
    }
    return held;
}

/// Removes every bridge name that holds fx's access (`holdsAccess`) from
/// `environment`. A program that fx starts before its own setup applies
/// `variables`, such as a shell that reads the user's startup files, takes
/// the environment this leaves, so those files never get the access an
/// outer fx's command gave this fx.
pub fn removeBridgeNames(environment: *std.process.Environ.Map, tell: Tell) void {
    var values: [bridge_variable_names.len]?[]const u8 = undefined;
    for (bridge_variable_names, &values) |name, *value| value.* = environment.get(name);
    const held = holdsAccess(tell, &values);
    for (bridge_variable_names, held) |name, flag| {
        if (flag) _ = environment.swapRemove(name);
    }
}

pub const git_pager_name = "GIT_PAGER";
pub const git_config_parameters_name = "GIT_CONFIG_PARAMETERS";
pub const auto_git_config_parameters = "'core.fsmonitor=false' 'log.showSignature=false'";

/// Appends `auto_git_config_parameters` to `existing` when `existing` matches
/// Git's `sq_dequote_to_argv` syntax (non-empty single-quoted entries, no leading
/// whitespace or NUL); else returns null so callers use the constant. Caller frees.
pub fn mergeAutoGitConfigParameters(alloc: std.mem.Allocator, existing: ?[]const u8) std.mem.Allocator.Error!?[]u8 {
    const s = existing orelse return null;
    if (s.len == 0 or std.mem.findScalar(u8, s, 0) != null) return null;
    var i: usize = 0;
    while (i < s.len) {
        const entry_start = i;
        while (true) {
            if (i >= s.len or s[i] != '\'') return null;
            i = (std.mem.findScalarPos(u8, s, i + 1, '\'') orelse return null) + 1;
            if (i == s.len or std.mem.findScalar(u8, " \t\n\r", s[i]) != null) break;
            if (i + 1 >= s.len or s[i] != '\\' or (s[i + 1] != '\'' and s[i + 1] != '!')) return null;
            i += 2;
        }
        if (i - entry_start == 2) return null;
        while (i < s.len and std.mem.findScalar(u8, " \t\n\r", s[i]) != null) i += 1;
    }
    return try std.mem.concat(alloc, u8, &.{ std.mem.trimEnd(u8, s, " \t\n\r"), " ", auto_git_config_parameters });
}

/// Sets `GIT_PAGER=cat` and appends `auto_git_config_parameters` to a valid
/// `GIT_CONFIG_PARAMETERS` value (or replaces an absent/malformed one).
pub fn applyAutoGit(environment: *std.process.Environ.Map) std.mem.Allocator.Error!void {
    const merged = try mergeAutoGitConfigParameters(environment.allocator, environment.get(git_config_parameters_name));
    defer if (merged) |buf| environment.allocator.free(buf);
    try environment.put(git_pager_name, "cat");
    try environment.put(git_config_parameters_name, merged orelse auto_git_config_parameters);
}

/// Removes every variable in `own_credential_names` from `environment`
/// (including empty values) without preserving order, and returns how many
/// were removed. `VERCEL_OIDC_TOKEN` is intentionally preserved.
pub fn removeOwnCredentials(environment: *std.process.Environ.Map) usize {
    var removed: usize = 0;
    for (own_credential_names) |name| {
        if (environment.swapRemove(name)) removed += 1;
    }
    return removed;
}

/// The person's rule for secrets in a program's environment. Off, a program
/// gets fx's environment as it is. Slices are borrowed.
pub const Secrets = struct {
    /// Remove the variables whose name looks like a secret's.
    remove: bool,
    /// Exact names that a program keeps even when `remove` is on.
    keep: []const []const u8 = &.{},

    pub const off: Secrets = .{ .remove = false };
};

/// What happens to one variable under a `Secrets` rule.
pub const Verdict = enum {
    /// Not a secret's name, or the rule is off: the program gets it.
    pass,
    /// A name fx always passes on (`isKeptByFx`).
    kept_by_fx,
    /// A name in `Secrets.keep`.
    kept_by_you,
    /// Removed: the name holds one of `secret_name_words`.
    removed,
};

/// The words that mark a secret's name, found anywhere in it, in any ASCII case.
const secret_name_words = [_][]const u8{ "KEY", "SECRET", "TOKEN", "PASSWORD" };

/// git reads `GIT_CONFIG_KEY_<n>`, with `<n>` a number, beside
/// `GIT_CONFIG_COUNT` and fails when one it counts is gone, so these names are
/// never removed. Any other name with this prefix is checked as any name is.
const git_config_key_prefix = "GIT_CONFIG_KEY_";

/// What `secrets` does with the variable `name`. The first rule that matches
/// wins: the rule off, a name fx keeps, a name the person keeps, a secret's
/// name. Pure.
pub fn secretVerdict(secrets: Secrets, name: []const u8) Verdict {
    if (!secrets.remove) return .pass;
    if (isKeptByFx(name)) return .kept_by_fx;
    for (secrets.keep) |kept| if (std.mem.eql(u8, name, kept)) return .kept_by_you;
    if (isSecretName(name)) return .removed;
    return .pass;
}

/// Whether `name` holds one of `secret_name_words`, in any ASCII case.
pub fn isSecretName(name: []const u8) bool {
    for (secret_name_words) |word| {
        if (std.ascii.findIgnoreCase(name, word) != null) return true;
    }
    return false;
}

/// The longest name `Secrets.keep` may hold.
const max_kept_name_bytes = 128;

/// Whether `name` is a name `Secrets.keep` may hold: 1 to
/// `max_kept_name_bytes` ASCII letters, digits, and `_`, not starting with a
/// digit.
pub fn isKeepableName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_kept_name_bytes) return false;
    if (std.ascii.isDigit(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn isKeptByFx(name: []const u8) bool {
    if (!std.mem.startsWith(u8, name, git_config_key_prefix)) return false;
    const number = name[git_config_key_prefix.len..];
    if (number.len == 0) return false;
    for (number) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

/// Removes from `environment` each variable that `secrets` removes. The
/// other variables stay in their order. With the rule off it touches nothing.
pub fn removeSecrets(environment: *std.process.Environ.Map, secrets: Secrets) void {
    if (!secrets.remove) return;
    var index = environment.count();
    while (index > 0) {
        index -= 1;
        const name = environment.keys()[index];
        if (secretVerdict(secrets, name) == .removed) {
            _ = environment.orderedRemove(name);
        }
    }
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

test "a program that is not told where it runs gets none of the chat, agent, outer chat, and fx path, not even inherited ones" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    // As when an outer fx with the experiment on started this fx.
    try environment.put(session_id_name, "outer-chat");
    try environment.put(agent_name, "outer-agent");
    try environment.put(parent_session_id_name, "outer-parent");
    try environment.put(executable_name, "/outer/fx");
    try apply(&environment, .{
        .session_id = "chat-1",
        .agent = "reviewer",
        .parent_session_id = "outer-chat",
        .executable = "/opt/fx/bin/fx",
    }, .{ .identity = false });
    for ([_][]const u8{ session_id_name, agent_name, parent_session_id_name, executable_name }) |name| {
        try std.testing.expect(environment.get(name) == null);
    }
    // The names that are not about where it runs stay as before.
    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
}

test "a program's agent marker replaces the one it would inherit" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_AGENT", "other-agent");
    try environment.put("PATH", "/usr/bin");

    try apply(&environment, .{}, .{ .identity = true });

    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqual(@as(usize, 2), environment.count());
}

test "a program gets its agent's session, and no inherited one when the agent has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_SESSION_ID", "outer-session");

    try apply(&environment, .{ .session_id = "inner-session" }, .{ .identity = true });
    try std.testing.expectEqualStrings("inner-session", environment.get("FX_SESSION_ID").?);

    try apply(&environment, .{}, .{ .identity = true });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);

    try environment.put("FX_SESSION_ID", "outer-session");
    try apply(&environment, .{ .session_id = "" }, .{ .identity = true });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
}

test "a subagent's program gets the chat and the subagent's names, and the top agent's gets no names" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_AGENT", "outer-agent");

    try apply(&environment, .{ .session_id = "chat-1", .agent = "reviewer/helper" }, .{ .identity = true });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("reviewer/helper", environment.get("FX_AGENT").?);

    try apply(&environment, .{ .session_id = "chat-1" }, .{ .identity = true });
    try std.testing.expectEqualStrings("chat-1", environment.get("FX_SESSION_ID").?);
    try std.testing.expect(environment.get("FX_AGENT") == null);
}

test "a program gets the outer chat, and no inherited one when fx has none" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");

    try apply(&environment, .{ .session_id = "inner-chat", .parent_session_id = "outer-chat" }, .{ .identity = true });
    try std.testing.expectEqualStrings("inner-chat", environment.get("FX_SESSION_ID").?);
    try std.testing.expectEqualStrings("outer-chat", environment.get("FX_PARENT_SESSION_ID").?);

    // A run with no chat of its own, as `fx ask --no-save`, still names the outer one.
    try apply(&environment, .{ .parent_session_id = "outer-chat" }, .{ .identity = true });
    try std.testing.expect(environment.get("FX_SESSION_ID") == null);
    try std.testing.expectEqualStrings("outer-chat", environment.get("FX_PARENT_SESSION_ID").?);

    try apply(&environment, .{ .session_id = "inner-chat" }, .{ .identity = true });
    try std.testing.expect(environment.get("FX_PARENT_SESSION_ID") == null);

    try environment.put("FX_PARENT_SESSION_ID", "stale-parent");
    try apply(&environment, .{ .parent_session_id = "" }, .{ .identity = true });
    try std.testing.expect(environment.get("FX_PARENT_SESSION_ID") == null);
}

test "a program gets the fx that runs it, and no inherited one when fx cannot name itself" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("FX_BIN", "/outer/fx");

    try apply(&environment, .{ .executable = "/opt/fx/bin/fx" }, .{ .identity = true });
    try std.testing.expectEqualStrings("/opt/fx/bin/fx", environment.get("FX_BIN").?);

    try apply(&environment, .{}, .{ .identity = true });
    try std.testing.expect(environment.get("FX_BIN") == null);

    try environment.put("FX_BIN", "/outer/fx");
    try apply(&environment, .{ .executable = "" }, .{ .identity = true });
    try std.testing.expect(environment.get("FX_BIN") == null);
}

test "a program loses the bridge's names it would inherit, the new ones only while told where it runs, and keeps a person's own new names otherwise" {
    for ([_]bool{ true, false }) |told| {
        var environment = std.process.Environ.Map.init(std.testing.allocator);
        defer environment.deinit();
        try environment.put("FX_SOCKET", "/tmp/own-tool/s");
        try environment.put("FX_TOKEN", "own-token");
        try environment.put("FX_MCP_CALL_SOCKET", "/tmp/fx-mcp-outer/s");
        try environment.put("FX_MCP_CALL_TOKEN", "outer-token");
        try environment.put("PATH", "/usr/bin");

        try apply(&environment, .{ .session_id = "inner-chat" }, .{ .identity = told });

        try std.testing.expect(environment.get("FX_MCP_CALL_SOCKET") == null);
        try std.testing.expect(environment.get("FX_MCP_CALL_TOKEN") == null);
        if (told) {
            try std.testing.expect(environment.get("FX_SOCKET") == null);
            try std.testing.expect(environment.get("FX_TOKEN") == null);
        } else {
            try std.testing.expectEqualStrings("/tmp/own-tool/s", environment.get("FX_SOCKET").?);
            try std.testing.expectEqualStrings("own-token", environment.get("FX_TOKEN").?);
        }
        try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    }
}

test "while not told where it runs, a program loses the FX_SOCKET and FX_TOKEN an outer fx gave, which hold the older names' values, with or without its own access" {
    // An outer fx told its command where it runs, so that command has its
    // access under both pairs, and started this fx, which is not told.
    for ([_]bool{ false, true }) |registered| {
        var environment = std.process.Environ.Map.init(std.testing.allocator);
        defer environment.deinit();
        for (bridge_names) |names| {
            try environment.put(names.socket, "/tmp/fx-mcp-outer/s");
            try environment.put(names.token, "outer-token");
        }
        try environment.put("PATH", "/usr/bin");

        try apply(&environment, .{ .session_id = "inner-chat" }, .{ .identity = false });
        // As the bridge gives a command it registered, after `apply`: this
        // fx's own access, under the older names only.
        if (registered) {
            try environment.put(mcp_call_socket_name, "/tmp/fx-mcp-inner/s");
            try environment.put(mcp_call_token_name, "inner-token");
        }

        try std.testing.expect(environment.get(socket_name) == null);
        try std.testing.expect(environment.get(token_name) == null);
        if (registered) {
            try std.testing.expectEqualStrings("/tmp/fx-mcp-inner/s", environment.get(mcp_call_socket_name).?);
            try std.testing.expectEqualStrings("inner-token", environment.get(mcp_call_token_name).?);
        } else {
            try std.testing.expect(environment.get(mcp_call_socket_name) == null);
            try std.testing.expect(environment.get(mcp_call_token_name) == null);
        }
        try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    }

    // Each new name goes when it holds its older name's value, and only then.
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put(socket_name, "/tmp/fx-mcp-outer/s");
    try environment.put(mcp_call_socket_name, "/tmp/fx-mcp-outer/s");
    try environment.put(token_name, "own-token");
    try environment.put(mcp_call_token_name, "outer-token");
    removeBridgeNames(&environment, .{ .identity = false });
    try std.testing.expect(environment.get(socket_name) == null);
    try std.testing.expectEqualStrings("own-token", environment.get(token_name).?);
    try std.testing.expect(environment.get(mcp_call_socket_name) == null);
    try std.testing.expect(environment.get(mcp_call_token_name) == null);
}

test "a registered command gets FX_SOCKET and FX_TOKEN only while it learns where it runs, and the older names always, read after the new ones" {
    const told = givenBridgeNames(.{ .identity = true });
    try std.testing.expectEqual(@as(usize, 2), told.len);
    try std.testing.expectEqualStrings("FX_SOCKET", told[0].socket);
    try std.testing.expectEqualStrings("FX_TOKEN", told[0].token);
    try std.testing.expectEqualStrings("FX_MCP_CALL_SOCKET", told[1].socket);
    try std.testing.expectEqualStrings("FX_MCP_CALL_TOKEN", told[1].token);
    const untold = givenBridgeNames(.{ .identity = false });
    try std.testing.expectEqual(@as(usize, 1), untold.len);
    try std.testing.expectEqualStrings("FX_MCP_CALL_SOCKET", untold[0].socket);
    try std.testing.expectEqualStrings("FX_MCP_CALL_TOKEN", untold[0].token);
    // The names fx owns, and removes when inherited, are the names it gives.
    const owned = ownedBridgeNames(.{ .identity = true });
    try std.testing.expectEqual(@as(usize, 4), owned.len);
    const owned_untold = ownedBridgeNames(.{ .identity = false });
    try std.testing.expectEqual(@as(usize, 2), owned_untold.len);
    try std.testing.expectEqualStrings("FX_MCP_CALL_SOCKET", owned_untold[0]);
    try std.testing.expectEqualStrings("FX_MCP_CALL_TOKEN", owned_untold[1]);
}

test "a program that starts before fx's setup loses only the bridge's names fx owns" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put(socket_name, "/tmp/own-tool/s");
    try environment.put(token_name, "own-token");
    try environment.put(mcp_call_socket_name, "/tmp/fx-mcp-outer/s");
    try environment.put(mcp_call_token_name, "outer-token");
    try environment.put("PATH", "/usr/bin");
    try environment.put(session_id_name, "outer-session");
    // Not told: the older names go, and a person's own new names stay.
    removeBridgeNames(&environment, .{ .identity = false });
    try std.testing.expect(environment.get(mcp_call_socket_name) == null);
    try std.testing.expect(environment.get(mcp_call_token_name) == null);
    try std.testing.expectEqualStrings("/tmp/own-tool/s", environment.get(socket_name).?);
    try std.testing.expectEqualStrings("own-token", environment.get(token_name).?);
    try std.testing.expect(!isBridgeName(socket_name, .{ .identity = false }) and isBridgeName(mcp_call_token_name, .{ .identity = false }));
    // Told: every name goes.
    removeBridgeNames(&environment, .{ .identity = true });
    for (bridge_variable_names) |name| {
        try std.testing.expect(environment.get(name) == null);
        try std.testing.expect(isBridgeName(name, .{ .identity = true }));
    }
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
    try std.testing.expectEqualStrings("outer-session", environment.get(session_id_name).?);
    const told: Tell = .{ .identity = true };
    try std.testing.expect(!isBridgeName("FX_MCP_CALL", told) and !isBridgeName("FX_SOCKETS", told) and !isBridgeName(session_id_name, told));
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

    try apply(&environment, .{}, .{ .identity = true });
    try std.testing.expectEqualStrings("7;0", environment.get(colorfgbg_name).?);

    try apply(&environment, .{ .terminal_light = true }, .{ .identity = true });
    try std.testing.expectEqualStrings("0;15", environment.get(colorfgbg_name).?);
    try apply(&environment, .{ .terminal_light = false }, .{ .identity = true });
    try std.testing.expectEqualStrings("15;0", environment.get(colorfgbg_name).?);

    var bare = std.process.Environ.Map.init(std.testing.allocator);
    defer bare.deinit();
    try apply(&bare, .{}, .{ .identity = true });
    try std.testing.expect(bare.get(colorfgbg_name) == null);
}

const remove_for_test: Secrets = .{ .remove = true };

test "off, every variable passes on, secret or not" {
    for ([_][]const u8{ "AI_GATEWAY_API_KEY", "OPENAI_API_KEY", "GH_TOKEN", "PATH" }) |name| {
        try std.testing.expectEqual(Verdict.pass, secretVerdict(.off, name));
        try std.testing.expectEqual(Verdict.pass, secretVerdict(.{ .remove = false, .keep = &.{name} }, name));
    }
}

test "on, a name that holds KEY, SECRET, TOKEN, or PASSWORD in any case is removed, and only such a name" {
    const Row = struct { name: []const u8, want: Verdict };
    const rows = [_]Row{
        .{ .name = "AI_GATEWAY_API_KEY", .want = .removed },
        .{ .name = "OPENAI_API_KEY", .want = .removed },
        .{ .name = "VERCEL_OIDC_TOKEN", .want = .removed },
        .{ .name = "AWS_SECRET_ACCESS_KEY", .want = .removed },
        .{ .name = "AWS_ACCESS_KEY_ID", .want = .removed },
        .{ .name = "NPM_TOKEN", .want = .removed },
        .{ .name = "GH_TOKEN", .want = .removed },
        .{ .name = "GITHUB_TOKEN", .want = .removed },
        .{ .name = "DB_PASSWORD", .want = .removed },
        .{ .name = "CLIENT_SECRET", .want = .removed },
        .{ .name = "npm_config_api_key", .want = .removed },
        .{ .name = "Secret", .want = .removed },
        .{ .name = "APIKEY", .want = .removed },
        .{ .name = "TOKENIZERS_PARALLELISM", .want = .removed },
        .{ .name = "KEYCHAIN_PATH", .want = .removed },
        .{ .name = "PASSWORD_STORE_DIR", .want = .removed },
        // git counts these beside GIT_CONFIG_COUNT.
        .{ .name = "GIT_CONFIG_KEY_0", .want = .kept_by_fx },
        .{ .name = "GIT_CONFIG_KEY_12", .want = .kept_by_fx },
        // git reads only a number after the prefix, so any other name is a secret's.
        .{ .name = "GIT_CONFIG_KEY_", .want = .removed },
        .{ .name = "GIT_CONFIG_KEY_SECRET", .want = .removed },
        .{ .name = "GIT_CONFIG_KEY_0_TOKEN", .want = .removed },
        .{ .name = "GIT_CONFIG_KEY_-1", .want = .removed },
        .{ .name = "PATH", .want = .pass },
        .{ .name = "HOME", .want = .pass },
        .{ .name = "SSH_AUTH_SOCK", .want = .pass },
        .{ .name = "HTTPS_PROXY", .want = .pass },
        .{ .name = "GIT_CONFIG_COUNT", .want = .pass },
        .{ .name = "GIT_CONFIG_VALUE_0", .want = .pass },
        .{ .name = "FX_SESSION_ID", .want = .pass },
        .{ .name = "MONKEY", .want = .removed },
        .{ .name = "KE_Y", .want = .pass },
    };
    for (rows) |row| {
        errdefer std.debug.print("row {s}\n", .{row.name});
        try std.testing.expectEqual(row.want, secretVerdict(remove_for_test, row.name));
    }
    // Only git's own upper-case names are kept.
    try std.testing.expectEqual(Verdict.removed, secretVerdict(remove_for_test, "git_config_key_0"));
}

test "a name the person keeps passes on, and only that exact name" {
    const secrets: Secrets = .{ .remove = true, .keep = &.{ "STRIPE_SECRET_KEY", "GH_TOKEN" } };
    try std.testing.expectEqual(Verdict.kept_by_you, secretVerdict(secrets, "STRIPE_SECRET_KEY"));
    try std.testing.expectEqual(Verdict.kept_by_you, secretVerdict(secrets, "GH_TOKEN"));
    try std.testing.expectEqual(Verdict.removed, secretVerdict(secrets, "stripe_secret_key"));
    try std.testing.expectEqual(Verdict.removed, secretVerdict(secrets, "STRIPE_SECRET_KEY2"));
    try std.testing.expectEqual(Verdict.removed, secretVerdict(secrets, "GH_TOKEN_2"));
}

test "a kept name is a variable name of letters, digits, and _ that does not start with a digit" {
    const longest: [max_kept_name_bytes]u8 = @splat('A');
    const too_long: [max_kept_name_bytes + 1]u8 = @splat('A');
    for ([_][]const u8{ "GH_TOKEN", "_X", "a1", &longest }) |name| try std.testing.expect(isKeepableName(name));
    for ([_][]const u8{ "", "1A", "GH TOKEN", "GH-TOKEN", "GH_TOKEN*", &too_long, "Ä" }) |name| {
        try std.testing.expect(!isKeepableName(name));
    }
}

test "removeSecrets removes only what the rule removes, keeps the rest in order, and touches nothing when off" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const names = [_][]const u8{ "PATH", "OPENAI_API_KEY", "GIT_CONFIG_KEY_0", "HOME", "NPM_TOKEN", "STRIPE_SECRET_KEY", "LANG" };
    for (names) |name| try environment.put(name, "value");

    removeSecrets(&environment, .off);
    try std.testing.expectEqual(names.len, environment.count());

    const secrets: Secrets = .{ .remove = true, .keep = &.{"STRIPE_SECRET_KEY"} };
    removeSecrets(&environment, secrets);
    const left = [_][]const u8{ "PATH", "GIT_CONFIG_KEY_0", "HOME", "STRIPE_SECRET_KEY", "LANG" };
    try std.testing.expectEqual(left.len, environment.count());
    for (left, environment.keys()) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "removing secrets before apply leaves fx's own variables in place" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("AI_GATEWAY_API_KEY", "vck_secret");
    try environment.put("PATH", "/usr/bin");

    removeSecrets(&environment, remove_for_test);
    try apply(&environment, .{ .session_id = "chat-1" }, .{ .identity = true });
    try std.testing.expect(environment.get("AI_GATEWAY_API_KEY") == null);
    try std.testing.expectEqualStrings("chat-1", environment.get(session_id_name).?);
    try std.testing.expectEqualStrings("fx", environment.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin", environment.get("PATH").?);
}

const own_cred_near_misses = [_][]const u8{
    "ai_gateway_api_key",      "Ai_Gateway_Api_Key",   "AI_GATEWAY_API_KEY_EXTRA", "MY_AI_GATEWAY_API_KEY",
    "gemini_api_key",          "GEMINI_API_KEY_EXTRA", "MY_GEMINI_API_KEY",        "vercel_oidc_token",
    "VERCEL_OIDC_TOKEN_EXTRA", "MY_VERCEL_OIDC_TOKEN",
};

fn isOwnCredentialName(name: []const u8) bool {
    for (own_credential_names) |cred| if (std.mem.eql(u8, name, cred)) return true;
    return false;
}

fn expectSameMap(want: *const std.process.Environ.Map, got: *const std.process.Environ.Map) !void {
    try std.testing.expectEqual(want.count(), got.count());
    var it = want.iterator();
    while (it.next()) |e| try std.testing.expectEqualStrings(e.value_ptr.*, got.get(e.key_ptr.*).?);
}

fn putBoth(a: *std.process.Environ.Map, b: *std.process.Environ.Map, k: []const u8, v: []const u8) !void {
    try a.put(k, v);
    try b.put(k, v);
}

test "removeOwnCredentials strips exact built-in API keys and keeps VERCEL_OIDC_TOKEN" {
    const want = [_][]const u8{ "AI_GATEWAY_API_KEY", "GEMINI_API_KEY" };
    try std.testing.expectEqual(@as(usize, 2), own_credential_names.len);
    for (own_credential_names, want) |g, w| try std.testing.expectEqualStrings(w, g);
    const Map = std.process.Environ.Map;
    for ([_][]const u8{ "", "AI_GATEWAY_API_KEY\x00", "AI_GATEWAY_API_KEY=", "=VAL" }) |bad| {
        try std.testing.expect(!Map.validateKeyForPut(bad));
    }
    const rounds = [_][3][]const u8{
        .{ "fxsentinel-gw-alpha01", "", "fxsentinel-oidc-beta2" },
        .{ "", "fxsentinel-gem-gamma3", "" },
    };
    for (rounds) |vals| {
        var env = Map.init(std.testing.allocator);
        defer env.deinit();
        var kept = Map.init(std.testing.allocator);
        defer kept.deinit();
        for (want, vals[0..2]) |k, v| try env.put(k, v);
        try putBoth(&env, &kept, vercel_oidc_token_name, vals[2]);
        for ([_]struct { []const u8, []const u8 }{
            .{ "PATH", "/usr/bin:/bin" },
            .{ "AWS_PROFILE", "dev" },
            .{ "CHILD_ENV_TEST_KEEP", "keep-val" },
            .{ "CHILD_ENV_TEST_EMPTY", "" },
        }) |p| try putBoth(&env, &kept, p[0], p[1]);
        for (own_cred_near_misses ++ bridge_variable_names) |name| try putBoth(&env, &kept, name, "kept");
        try std.testing.expectEqual(@as(usize, 2), removeOwnCredentials(&env));
        try std.testing.expectEqual(@as(usize, 0), removeOwnCredentials(&env));
        for (own_credential_names) |name| try std.testing.expect(env.get(name) == null);
        try std.testing.expectEqualStrings(vals[2], env.get(vercel_oidc_token_name).?);
        try expectSameMap(&kept, &env);
    }
}

test "removeOwnCredentials fuzz preserves non-target entries" {
    const seed: u64 = 0x5eed_c0de_4f5e_6d7c;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    const alloc = std.testing.allocator;
    const Map = std.process.Environ.Map;
    const vals = [_][]const u8{ "", "plain", "a=b=c", "caf\xc3\xa9", "with\x00nul" };
    for (0..512) |trial| {
        errdefer std.debug.print("removeOwnCredentials fuzz seed=0x{x} trial={d}\n", .{ seed, trial });
        var map = Map.init(alloc);
        defer map.deinit();
        var expected = Map.init(alloc);
        defer expected.deinit();
        var saw_own: [own_credential_names.len]bool = @splat(false);
        for (own_credential_names, 0..) |name, idx| if (rng.boolean()) {
            try map.put(name, vals[rng.uintLessThan(usize, vals.len)]);
            saw_own[idx] = true;
        };
        for ([_][]const u8{vercel_oidc_token_name} ++ own_cred_near_misses ++ bridge_variable_names) |name| if (rng.boolean()) {
            try putBoth(&map, &expected, name, vals[rng.uintLessThan(usize, vals.len)]);
        };
        // Single mutation of a built-in name: lowercase, digit suffix, prefix, or truncation.
        const base = own_credential_names[rng.uintLessThan(usize, own_credential_names.len)];
        var mbuf: [64]u8 = undefined;
        @memcpy(mbuf[0..base.len], base);
        const mkey: []const u8 = switch (rng.int(u2)) {
            0 => blk: {
                const pos = rng.uintLessThan(usize, base.len);
                mbuf[pos] = if (std.ascii.isUpper(mbuf[pos])) std.ascii.toLower(mbuf[pos]) else 'x';
                break :blk mbuf[0..base.len];
            },
            1 => blk: {
                mbuf[base.len] = '0' + rng.uintLessThan(u8, 10);
                break :blk mbuf[0 .. base.len + 1];
            },
            2 => blk: {
                @memmove(mbuf[1 .. 1 + base.len], mbuf[0..base.len]);
                mbuf[0] = 'X';
                break :blk mbuf[0 .. base.len + 1];
            },
            3 => base[0 .. base.len - 1],
        };
        if (Map.validateKeyForPut(mkey) and !isOwnCredentialName(mkey)) {
            try putBoth(&map, &expected, mkey, vals[rng.uintLessThan(usize, vals.len)]);
        }
        for (0..rng.uintLessThan(usize, 9)) |_| {
            var kbuf: [24]u8 = undefined;
            const key = kbuf[0..rng.uintLessThan(usize, kbuf.len + 1)];
            rng.bytes(key);
            if (!Map.validateKeyForPut(key)) continue;
            const val = vals[rng.uintLessThan(usize, vals.len)];
            if (isOwnCredentialName(key)) {
                try map.put(key, val);
                for (own_credential_names, 0..) |n, idx| if (std.mem.eql(u8, key, n)) {
                    saw_own[idx] = true;
                };
            } else try putBoth(&map, &expected, key, val);
        }
        var want_removed: usize = 0;
        for (saw_own) |present| want_removed += @intFromBool(present);
        try std.testing.expectEqual(want_removed, removeOwnCredentials(&map));
        for (own_credential_names) |name| try std.testing.expect(map.get(name) == null);
        try expectSameMap(&expected, &map);
        try std.testing.expectEqual(@as(usize, 0), removeOwnCredentials(&map));
        try expectSameMap(&expected, &map);
    }
}

test "mergeAutoGitConfigParameters and applyAutoGit handle valid, escaped, and malformed inputs" {
    const alloc = std.testing.allocator;
    const suffix = auto_git_config_parameters;
    for ([_]?[]const u8{
        null,
        "",
        "   \t ",
        " 'user.name=Alice'",
        "''",
        "'user.name=a''b'",
        "'user.name=unclosed",
        "user.name=unquoted",
        "'user.name=a'\\'",
        "'user.name=a'\\x'b'",
        "'user.name=a'\\",
        "'user.name=a\x00b'",
        "'user.name=A'\x0b'user.email=b@c'",
        "'user.name=A'\x0c'user.email=b@c'",
        "'user.name=A'\x0b",
        "'user.name=A'\x0c",
    }) |bad| {
        try std.testing.expectEqual(@as(?[]u8, null), try mergeAutoGitConfigParameters(alloc, bad));
    }
    const valid_cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "'user.name=Alice'", .want = "'user.name=Alice' " ++ suffix },
        .{ .in = "'a.b=1'  'c.d=2' ", .want = "'a.b=1'  'c.d=2' " ++ suffix },
        .{ .in = "'user.name=O'\\''Brien'", .want = "'user.name=O'\\''Brien' " ++ suffix },
        .{ .in = "'user.name=Hi'\\!'there'", .want = "'user.name=Hi'\\!'there' " ++ suffix },
        .{ .in = "'core.fsmonitor=true'", .want = "'core.fsmonitor=true' " ++ suffix },
    };
    for (valid_cases) |case| {
        const merged = (try mergeAutoGitConfigParameters(alloc, case.in)).?;
        defer alloc.free(merged);
        try std.testing.expectEqualStrings(case.want, merged);
    }

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put(git_pager_name, "less");
    try env.put(git_config_parameters_name, "'user.name=O'\\''Brien'");
    try applyAutoGit(&env);
    try std.testing.expectEqualStrings("cat", env.get(git_pager_name).?);
    try std.testing.expectEqualStrings("'user.name=O'\\''Brien' " ++ suffix, env.get(git_config_parameters_name).?);

    for ([_][]const u8{ "'unclosed", "'user.name=A'\x0b'user.email=b@c'", "'user.name=A'\x0c" }) |bad_env| {
        try env.put(git_config_parameters_name, bad_env);
        try applyAutoGit(&env);
        try std.testing.expectEqualStrings(suffix, env.get(git_config_parameters_name).?);
    }

    // Fixed-seed fuzz: arbitrary bytes never panic and always produce non-empty output.
    var prng = std.Random.DefaultPrng.init(0x2026_1231);
    const rng = prng.random();
    const alphabet = "'\\! ab=\t\n\r\x0b\x0c\x00";
    var buf: [32]u8 = undefined;
    for (0..500) |_| {
        const n = rng.uintLessThan(usize, buf.len + 1);
        for (buf[0..n]) |*b| b.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        if (try mergeAutoGitConfigParameters(alloc, buf[0..n])) |out| {
            defer alloc.free(out);
            try std.testing.expect(std.mem.endsWith(u8, out, suffix));
            try std.testing.expect(std.mem.findScalar(u8, out, 0) == null);
        }
    }
}
