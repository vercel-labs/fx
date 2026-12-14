//! Provider discovery, checkout-hijack rejection (`vercel-labs/fx/83`, R4.4),
//! built-in `fx sandbox provider serve` launch resolution (Option A), and
//! secret-stripped child environment construction (`SandboxProtocol.tla`
//! `NoModelKeyInProviderEnv`, `RULES.md` R4.8).
const std = @import("std");
const builtin = @import("builtin");
const copy_scope = @import("../runner/copy_scope.zig");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const self_exe = @import("../shared/self_exe.zig");

const Allocator = std.mem.Allocator;

pub const builtin_vercel_name = "vercel";
pub const env_prefix = "fx-sandbox-";

/// Model, gateway, internal bridge, and cloud token environment variables that
/// MUST NEVER enter a provider subprocess or remote sandbox (`SandboxProtocol.tla`
/// `NoModelKeyInProviderEnv`, `RULES.md` R4.8).
pub const stripped_provider_env_names = [_][]const u8{
    // AI Gateway & model provider API keys
    "AI_GATEWAY_API_KEY",
    "AI_GATEWAY_TEST_API_KEY",
    "FX_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GOOGLE_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_GENERATIVE_AI_API_KEY",
    "OPENROUTER_API_KEY",
    "MISTRAL_API_KEY",
    "GROQ_API_KEY",
    "XAI_API_KEY",
    "DEEPSEEK_API_KEY",
    "FIREWORKS_API_KEY",
    "TOGETHER_API_KEY",
    "COHERE_API_KEY",
    // Internal fx MCP bridge tokens (`src/core/child_env/child_env.zig`)
    "FX_MCP_CALL_SOCKET",
    "FX_MCP_CALL_TOKEN",
    // Vercel token variables (Vercel CLI uses `vercel login`; never forwarded)
    "VERCEL_TOKEN",
    "VERCEL_AUTH_TOKEN",
    "VERCEL_OIDC_TOKEN",
};

const max_settings_bytes: usize = 1024 * 1024;

/// Reads custom model provider secret env var names (`providers.<name>.auth.env`
/// and `providers.<name>.headers.<h>.env`, including under `workspaces`) from
/// `<fx_home>/settings.json` so sandbox providers never inherit them (R4.8).
pub fn readCustomProviderSecretEnvNames(
    arena: Allocator,
    fx_home: []const u8,
) Allocator.Error![]const []const u8 {
    if (fx_home.len == 0) return &.{};
    const settings_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "settings.json" });
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, settings_path, .{}) catch return &.{};
    defer file.close(zio);
    const bytes = io_mod.readFileToEnd(arena, &file, max_settings_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (bytes.len == 0 or json_depth.exceeds(bytes)) return &.{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (parsed != .object) return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    if (parsed.object.get("providers")) |provs| {
        try collectProviderSecretEnvs(arena, provs, &out);
    }
    if (parsed.object.get("workspaces")) |ws_val| {
        if (ws_val == .object) {
            var wit = ws_val.object.iterator();
            while (wit.next()) |we| {
                if (we.value_ptr.* == .object) {
                    if (we.value_ptr.object.get("providers")) |wprovs| {
                        try collectProviderSecretEnvs(arena, wprovs, &out);
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(arena);
}

fn collectProviderSecretEnvs(
    arena: Allocator,
    provs_val: std.json.Value,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (provs_val != .object) return;
    var pit = provs_val.object.iterator();
    while (pit.next()) |pe| {
        if (pe.value_ptr.* != .object) continue;
        const pobj = pe.value_ptr.object;
        if (pobj.get("auth")) |auth_val| {
            if (auth_val == .object) {
                if (auth_val.object.get("env")) |env_val| {
                    if (env_val == .string and env_val.string.len > 0) {
                        try out.append(arena, env_val.string);
                    }
                }
            }
        }
        if (pobj.get("headers")) |hdrs_val| {
            if (hdrs_val == .object) {
                var hit = hdrs_val.object.iterator();
                while (hit.next()) |he| {
                    if (he.value_ptr.* == .object) {
                        if (he.value_ptr.object.get("env")) |env_val| {
                            if (env_val == .string and env_val.string.len > 0) {
                                try out.append(arena, env_val.string);
                            }
                        }
                    }
                }
            }
        }
    }
}

pub fn isInNameList(names: []const []const u8, candidate: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

pub fn isStrippedProviderEnv(name: []const u8) bool {
    for (stripped_provider_env_names) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

/// Validates an environment variable name for remote `sandbox/exec` forwarding.
/// Refuses all stripped model keys, internal fx tokens, and Vercel tokens.
pub fn isValidEnvName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (isStrippedProviderEnv(name)) return false;
    for (name, 0..) |c, i| {
        const ok = if (i == 0)
            (std.ascii.isAlphabetic(c) or c == '_')
        else
            (std.ascii.isAlphanumeric(c) or c == '_');
        if (!ok) return false;
    }
    return true;
}

/// Returns true when `name` is a valid provider short name (`[a-z0-9][a-z0-9-]*`, 1..63 chars).
pub fn isValidProviderShortName(name: []const u8) bool {
    if (name.len == 0 or name.len > 63) return false;
    for (name, 0..) |c, i| {
        const ok = if (i == 0)
            ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9'))
        else
            ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-');
        if (!ok) return false;
    }
    return true;
}

pub const ResolvedLaunch = union(enum) {
    /// Built-in `"vercel"` provider (Option A: `fx sandbox provider serve vercel`).
    builtin_vercel,
    /// External provider executable with full trusted argv.
    external: struct {
        display_name: []const u8,
        argv: []const []const u8,
    },
    /// Provider could not be resolved; `message` is ready for stderr.
    not_found: []const u8,
    /// Provider resolved inside the untrusted workspace checkout (R4.4).
    refused_in_workspace: []const u8,
    /// Malformed provider name/path (usage error).
    invalid_spec: []const u8,
};

/// Filters a `PATH` string, dropping empty (POSIX `.`), relative, and
/// checkout-controlled entries (`vercel-labs/fx/83`, R4.4).
pub fn sanitizePath(
    arena: Allocator,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) Allocator.Error![]const u8 {
    const raw_path = path_env orelse return "";
    const real_forbidden = try resolveForbiddenRoots(arena, forbidden_roots);

    var out: std.Io.Writer.Allocating = .init(arena);
    var first = true;
    var it = std.mem.splitScalar(u8, raw_path, ':');
    while (it.next()) |entry| {
        if (entry.len == 0 or entry[0] != '/') continue;
        const real_entry = io_mod.realpathAlloc(arena, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (isInsideForbidden(real_forbidden, real_entry)) continue;
        if (!first) out.writer.writeByte(':') catch return error.OutOfMemory;
        out.writer.writeAll(real_entry) catch return error.OutOfMemory;
        first = false;
    }
    return out.toOwnedSlice();
}

/// Collects the current workspace and its git worktree root (if any) as forbidden
/// roots for executable lookup (`vercel-labs/fx/83`, R4.4).
pub fn workspaceForbiddenRoots(arena: Allocator, extra_root: ?[]const u8) Allocator.Error![]const []const u8 {
    var forbidden: std.ArrayList([]const u8) = .empty;
    if (io_mod.realpathAlloc(arena, ".")) |cwd_real| {
        try forbidden.append(arena, cwd_real);
        if (findGitRootNoSubprocess(cwd_real)) |git_root| {
            if (!std.mem.eql(u8, git_root, cwd_real)) {
                try forbidden.append(arena, git_root);
            }
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    if (extra_root) |extra| {
        if (extra.len > 0) {
            const extra_real = io_mod.realpathAlloc(arena, extra) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => extra,
            };
            try forbidden.append(arena, extra_real);
            if (findGitRootNoSubprocess(extra_real)) |git_root| {
                if (!std.mem.eql(u8, git_root, extra_real)) {
                    try forbidden.append(arena, git_root);
                }
            }
        }
    }
    return forbidden.toOwnedSlice(arena);
}

/// Checks that `candidate_path` resolves to a regular executable file outside
/// `forbidden_roots` (used both for provider discovery and `sandbox/connect` argv[0]).
pub fn resolveTrustedExecutable(
    arena: Allocator,
    candidate_path: []const u8,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) error{ FileNotFound, InWorkspace, OutOfMemory }![]const u8 {
    if (comptime builtin.target.os.tag == .wasi) return error.FileNotFound;
    if (candidate_path.len == 0) return error.FileNotFound;

    const real_forbidden = try resolveForbiddenRoots(arena, forbidden_roots);
    const zio = io_mod.getIo();

    if (std.mem.findScalar(u8, candidate_path, '/') != null) {
        if (candidate_path[0] != '/') return error.FileNotFound;
        const real_cand = io_mod.realpathAlloc(arena, candidate_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (isInsideForbidden(real_forbidden, real_cand)) return error.InWorkspace;
        const st = std.Io.Dir.cwd().statFile(zio, real_cand, .{}) catch return error.FileNotFound;
        if (st.kind != .file) return error.FileNotFound;
        std.Io.Dir.accessAbsolute(zio, real_cand, .{ .execute = true }) catch return error.FileNotFound;
        return real_cand;
    }

    const safe_path = try sanitizePath(arena, path_env, real_forbidden);
    if (safe_path.len == 0) return error.FileNotFound;
    var it = std.mem.splitScalar(u8, safe_path, ':');
    while (it.next()) |real_entry| {
        if (real_entry.len == 0 or real_entry[0] != '/') continue;
        const cand = try std.Io.Dir.path.join(arena, &.{ real_entry, candidate_path });
        const real_cand = io_mod.realpathAlloc(arena, cand) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (isInsideForbidden(real_forbidden, real_cand)) continue;
        const st = std.Io.Dir.cwd().statFile(zio, real_cand, .{}) catch continue;
        if (st.kind != .file) continue;
        std.Io.Dir.accessAbsolute(zio, real_cand, .{ .execute = true }) catch continue;
        return real_cand;
    }
    return error.FileNotFound;
}

/// Resolves a verified absolute `fx` executable outside `forbidden_roots`
/// (`vercel-labs/fx/191`, R4.4). Under libfx Node/Bun hosts (`self_exe` is
/// `node`/`bun`), looks up `FX_BIN` then `fx` on sanitized `PATH` and fails
/// closed with `error.FxNotFound` instead of falling back to a bare `"fx"`.
pub fn resolveTrustedFxExecutable(
    arena: Allocator,
    self_path_override: ?[]const u8,
    fx_bin_env: ?[]const u8,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) error{ FxNotFound, OutOfMemory }![]const u8 {
    // When already running inside the native `fx` binary (not Node/Bun),
    // re-execing our own absolute executable path does not consult `PATH`.
    const exe_candidate: ?[]const u8 = self_path_override orelse self_exe.programPath();
    if (exe_candidate) |p| {
        const base = std.Io.Dir.path.basename(p);
        if (!std.mem.eql(u8, base, "node") and !std.mem.eql(u8, base, "bun") and p.len > 0 and p[0] == '/') {
            return try arena.dupe(u8, p);
        }
    }
    if (fx_bin_env) |env_bin| {
        if (env_bin.len > 0) {
            if (resolveTrustedExecutable(arena, env_bin, path_env, forbidden_roots)) |trusted| {
                return trusted;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
    }
    if (resolveTrustedExecutable(arena, "fx", path_env, forbidden_roots)) |trusted| {
        return trusted;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FxNotFound,
    }
}

/// Resolves the `fx` binary for Option A (`fx sandbox provider serve <name>`).
/// Under libfx Node (`self_exe` is `node`/`bun`), looks up `FX_BIN` then `fx` on
/// sanitized `PATH`. Returns `error.FxNotFound` instead of falling back silently.
pub fn resolveBuiltInServeArgv(
    arena: Allocator,
    provider_name: []const u8,
    self_path_override: ?[]const u8,
    fx_bin_env: ?[]const u8,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) error{ FxNotFound, OutOfMemory }![]const []const u8 {
    const trusted = try resolveTrustedFxExecutable(arena, self_path_override, fx_bin_env, path_env, forbidden_roots);
    return try arena.dupe([]const u8, &.{ trusted, "sandbox", "provider", "serve", provider_name });
}

/// Resolves a provider specification (`"vercel"`, short name `<name>`, or path)
/// into a `ResolvedLaunch`. For short names, checks `<fx_home>/sandbox/providers/`
/// before sanitized `PATH`, always refusing binaries inside `forbidden_roots`.
pub fn resolveProvider(
    arena: Allocator,
    spec: []const u8,
    fx_home: []const u8,
    home: []const u8,
    path_env: ?[]const u8,
    forbidden_roots: []const []const u8,
) Allocator.Error!ResolvedLaunch {
    if (spec.len == 0) {
        return .{ .invalid_spec = "provider name must not be empty" };
    }
    if (std.mem.findScalar(u8, spec, 0) != null) {
        return .{ .invalid_spec = "provider name contains NUL byte" };
    }
    if (std.mem.eql(u8, spec, builtin_vercel_name)) {
        return .builtin_vercel;
    }

    if (std.mem.startsWith(u8, spec, "~/") or std.mem.findScalar(u8, spec, '/') != null) {
        const abs_path: []const u8 = if (std.mem.startsWith(u8, spec, "~/")) blk: {
            if (home.len == 0 or home[0] != '/') {
                return .{ .invalid_spec = "provider path with ~/ requires an absolute HOME directory" };
            }
            break :blk try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), spec[2..] });
        } else if (spec[0] == '/') blk: {
            break :blk spec;
        } else {
            return .{ .invalid_spec = "provider path must be absolute or start with ~/" };
        };

        const resolved = resolveTrustedExecutable(arena, abs_path, path_env, forbidden_roots) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InWorkspace => return .{ .refused_in_workspace = try arena.print(
                "refusing to run provider '{s}' from inside the workspace checkout",
                .{spec},
            ) },
            error.FileNotFound => return .{ .not_found = try arena.print(
                "provider {s} not found. Check the path or make it executable.",
                .{spec},
            ) },
        };
        const display = std.Io.Dir.path.basename(resolved);
        return .{ .external = .{
            .display_name = display,
            .argv = try arena.dupe([]const u8, &.{resolved}),
        } };
    }

    if (!isValidProviderShortName(spec)) {
        return .{ .invalid_spec = "provider name must match [a-z0-9][a-z0-9-]* or be an absolute path" };
    }

    const bin_name = try arena.print("{s}{s}", .{ env_prefix, spec });
    if (fx_home.len > 0 and fx_home[0] == '/') {
        const profile_cand = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "providers", bin_name });
        if (resolveTrustedExecutable(arena, profile_cand, null, forbidden_roots)) |resolved| {
            return .{ .external = .{
                .display_name = try arena.dupe(u8, spec),
                .argv = try arena.dupe([]const u8, &.{resolved}),
            } };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InWorkspace => return .{ .refused_in_workspace = try arena.print(
                "refusing to run provider '{s}' from inside the workspace checkout",
                .{bin_name},
            ) },
            error.FileNotFound => {},
        }
    }

    const resolved = resolveTrustedExecutable(arena, bin_name, path_env, forbidden_roots) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InWorkspace => return .{ .refused_in_workspace = try arena.print(
            "refusing to run provider '{s}' from inside the workspace checkout",
            .{bin_name},
        ) },
        error.FileNotFound => return .{ .not_found = try arena.print(
            "provider {s} not found. Install {s}, or set provider to a path.",
            .{ spec, bin_name },
        ) },
    };
    return .{ .external = .{
        .display_name = try arena.dupe(u8, spec),
        .argv = try arena.dupe([]const u8, &.{resolved}),
    } };
}

/// Builds a secret-stripped child environment map for spawning a provider process.
/// Drops all model/gateway keys, internal fx bridge tokens, Vercel token env vars,
/// exported shell functions, and checkout-local `PATH` entries (`SandboxProtocol.tla`
/// `NoModelKeyInProviderEnv`, `RULES.md` R4.8).
pub fn buildProviderEnvironMap(
    arena: Allocator,
    inherited: *const std.process.Environ.Map,
    extra_stripped: []const []const u8,
    forbidden_roots: []const []const u8,
) Allocator.Error!std.process.Environ.Map {
    var out = std.process.Environ.Map.init(arena);
    var it = inherited.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (isStrippedProviderEnv(key)) continue;
        if (isInNameList(extra_stripped, key)) continue;
        // Drop exported shell functions (`src/core/mcp_host/config.zig:300`).
        if (std.mem.startsWith(u8, val, "()")) continue;
        if (std.mem.eql(u8, key, "PATH")) continue;
        try out.put(key, val);
    }
    const safe_path = try sanitizePath(arena, inherited.get("PATH"), forbidden_roots);
    try out.put("PATH", safe_path);
    return out;
}

/// Returns a safe working directory for spawning a provider (never the workspace).
pub fn safeProviderCwd(arena: Allocator, fx_home: []const u8) std.process.Child.Cwd {
    if (fx_home.len > 0) {
        if (std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox" })) |dir| {
            if (std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir, .{})) |opened| {
                var d = opened;
                d.close(io_mod.getIo());
                return .{ .path = dir };
            } else |_| {}
        } else |_| {}
    }
    return .{ .path = "/tmp" };
}

fn resolveForbiddenRoots(arena: Allocator, roots: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        if (root.len == 0) continue;
        const real = io_mod.realpathAlloc(arena, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => root,
        };
        if (real.len > 0 and real[0] == '/') {
            try out.append(arena, real);
        }
    }
    return out.toOwnedSlice(arena);
}

fn isInsideForbidden(real_forbidden: []const []const u8, path: []const u8) bool {
    if (real_forbidden.len == 0) return false;
    return copy_scope.covers(.{ .folders = real_forbidden }, path);
}

fn findGitRootNoSubprocess(start: []const u8) ?[]const u8 {
    const zio = io_mod.getIo();
    var current = start;
    while (current.len > 0) {
        var dir = std.Io.Dir.openDirAbsolute(zio, current, .{}) catch return null;
        defer dir.close(zio);
        if (dir.access(zio, ".git", .{})) |_| {
            return current;
        } else |_| {}
        const parent = std.Io.Dir.path.dirname(current) orelse return null;
        if (std.mem.eql(u8, parent, current)) return null;
        current = parent;
    }
    return null;
}

test "buildProviderEnvironMap strips model keys, bridge tokens, vercel tokens, shell functions, and workspace PATH" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "repo/bin");
    try tmp.dir.createDirPath(zio, "trusted/bin");
    const repo_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const repo_bin = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo/bin");
    const trusted_bin = try io_mod.dirRealpathAlloc(arena, tmp.dir, "trusted/bin");

    var inherited = std.process.Environ.Map.init(arena);
    try inherited.put("HOME", "/Users/example");
    try inherited.put("E2B_API_KEY", "keep-provider-key");
    try inherited.put("AI_GATEWAY_API_KEY", "strip-me");
    try inherited.put("FX_API_KEY", "strip-me");
    try inherited.put("OPENAI_API_KEY", "strip-me");
    try inherited.put("ANTHROPIC_API_KEY", "strip-me");
    try inherited.put("CUSTOM_PROVIDER_KEY", "strip-me");
    try inherited.put("CUSTOM_HEADER_KEY", "strip-me");
    try inherited.put("FX_MCP_CALL_TOKEN", "strip-me");
    try inherited.put("VERCEL_OIDC_TOKEN", "strip-me");
    try inherited.put("BASH_FUNC_x", "() { echo pwn; }");
    try inherited.put("PATH", try arena.print(":./bin:{s}:{s}", .{ repo_bin, trusted_bin }));

    try tmp.dir.createDirPath(zio, "fxh");
    const fxh = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fxh");
    const settings_path = try std.Io.Dir.path.join(arena, &.{ fxh, "settings.json" });
    try io_mod.writeFileAtomic(arena, settings_path,
        \\{"providers":{"custom":{"protocol":"openai-chat-completions","base_url":"https://example.com/v1","auth":{"type":"bearer","env":"CUSTOM_PROVIDER_KEY"},"headers":{"X-Api-Key":{"env":"CUSTOM_HEADER_KEY"}}}}}
    );
    const custom_envs = try readCustomProviderSecretEnvNames(arena, fxh);
    try std.testing.expect(isInNameList(custom_envs, "CUSTOM_PROVIDER_KEY"));
    try std.testing.expect(isInNameList(custom_envs, "CUSTOM_HEADER_KEY"));

    const env = try buildProviderEnvironMap(arena, &inherited, custom_envs, &.{repo_dir});
    try std.testing.expectEqualStrings("/Users/example", env.get("HOME").?);
    try std.testing.expectEqualStrings("keep-provider-key", env.get("E2B_API_KEY").?);
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("AI_GATEWAY_API_KEY"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("FX_API_KEY"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("OPENAI_API_KEY"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("ANTHROPIC_API_KEY"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("CUSTOM_PROVIDER_KEY"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("CUSTOM_HEADER_KEY"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("FX_MCP_CALL_TOKEN"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("VERCEL_OIDC_TOKEN"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("BASH_FUNC_x"));
    try std.testing.expectEqualStrings(trusted_bin, env.get("PATH").?);
}

test "resolveProvider rejects workspace binaries and resolveBuiltInServeArgv refuses when fx is missing under node" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "repo");
    try tmp.dir.createDirPath(zio, "trusted");
    {
        var f = try tmp.dir.createFile(zio, "repo/fx-sandbox-evil", .{ .permissions = .fromMode(0o755) });
        f.close(zio);
    }
    {
        var f = try tmp.dir.createFile(zio, "trusted/fx-sandbox-good", .{ .permissions = .fromMode(0o755) });
        f.close(zio);
    }
    const repo_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const evil_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo/fx-sandbox-evil");
    const trusted_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "trusted");
    const good_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, "trusted/fx-sandbox-good");

    const r1 = try resolveProvider(arena, evil_path, "", "/Users/example", trusted_dir, &.{repo_dir});
    try std.testing.expect(r1 == .refused_in_workspace);

    const r2 = try resolveProvider(arena, "good", "", "/Users/example", try arena.print("{s}:{s}", .{ repo_dir, trusted_dir }), &.{repo_dir});
    try std.testing.expect(r2 == .external);
    try std.testing.expectEqualStrings(good_path, r2.external.argv[0]);

    const r3 = try resolveProvider(arena, "vercel", "", "/Users/example", trusted_dir, &.{repo_dir});
    try std.testing.expect(r3 == .builtin_vercel);

    // Discovers `<fx_home>/sandbox/providers/fx-sandbox-<name>` before PATH and still refuses workspace symlinks.
    try tmp.dir.createDirPath(zio, "fxhome/sandbox/providers");
    {
        var f = try tmp.dir.createFile(zio, "fxhome/sandbox/providers/fx-sandbox-profile", .{ .permissions = .fromMode(0o700) });
        f.close(zio);
    }
    const fx_home_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fxhome");
    const profile_bin = try io_mod.dirRealpathAlloc(arena, tmp.dir, "fxhome/sandbox/providers/fx-sandbox-profile");
    const r4 = try resolveProvider(arena, "profile", fx_home_dir, "/Users/example", "", &.{repo_dir});
    try std.testing.expect(r4 == .external);
    try std.testing.expectEqualStrings(profile_bin, r4.external.argv[0]);

    const sym_in_profile = try std.Io.Dir.path.join(arena, &.{ fx_home_dir, "sandbox", "providers", "fx-sandbox-sneaky" });
    try std.Io.Dir.cwd().symLink(zio, evil_path, sym_in_profile, .{});
    const r5 = try resolveProvider(arena, "sneaky", fx_home_dir, "/Users/example", trusted_dir, &.{repo_dir});
    try std.testing.expect(r5 == .refused_in_workspace);

    // Under libfx Node with no FX_BIN and no `fx` on PATH -> refuses with error.FxNotFound (never falls back!).
    try std.testing.expectError(
        error.FxNotFound,
        resolveBuiltInServeArgv(arena, "vercel", "/usr/local/bin/node", null, trusted_dir, &.{repo_dir}),
    );

    // With real fx path -> builds `fx sandbox provider serve vercel`.
    const serve_argv = try resolveBuiltInServeArgv(arena, "vercel", good_path, null, trusted_dir, &.{repo_dir});
    try std.testing.expectEqual(@as(usize, 5), serve_argv.len);
    try std.testing.expectEqualStrings("serve", serve_argv[3]);
    try std.testing.expectEqualStrings("vercel", serve_argv[4]);

    // Regression (`vercel-labs/fx/191`): under Node/Bun, a checkout-local `fx` on PATH is rejected.
    {
        var ef = try tmp.dir.createFile(zio, "repo/fx", .{ .permissions = .fromMode(0o755) });
        ef.close(zio);
    }
    try std.testing.expectError(
        error.FxNotFound,
        resolveTrustedFxExecutable(arena, "/usr/local/bin/node", null, repo_dir, &.{repo_dir}),
    );
    {
        var tf = try tmp.dir.createFile(zio, "trusted/fx", .{ .permissions = .fromMode(0o755) });
        tf.close(zio);
    }
    const trusted_fx = try io_mod.dirRealpathAlloc(arena, tmp.dir, "trusted/fx");
    const resolved_fx = try resolveTrustedFxExecutable(
        arena,
        "/usr/local/bin/node",
        null,
        try arena.print("{s}:{s}", .{ repo_dir, trusted_dir }),
        &.{repo_dir},
    );
    try std.testing.expectEqualStrings(trusted_fx, resolved_fx);
}
