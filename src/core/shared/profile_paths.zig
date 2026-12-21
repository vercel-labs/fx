const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");

const Allocator = std.mem.Allocator;
const is_posix_fs = builtin.target.os.tag != .wasi and
    builtin.target.os.tag != .windows and
    builtin.target.os.tag != .freestanding;
const max_lexical_components: usize = 128;

pub const root_dir_name = ".fx";
pub const auth_file_name = "auth.json";
pub const chatgpt_auth_file_name = "chatgpt-auth.json";
pub const grok_auth_file_name = "grok-auth.json";
pub const google_auth_file_name = "google-auth.json";
pub const api_key_file_name = "api-key";
pub const gemini_api_key_file_name = "gemini-api-key";
pub const sessions_dir_name = "sessions";
const hosts_dir_name = "hosts";
/// Side folders older v2 sessions kept (D27): v1's per-session layout, one
/// folder per session id. A session moves out on its first open (D47).
pub const session_files_dir_name = "session-files";
/// Hosted terminal state of v2 sessions, one folder per session id (D45).
pub const terminal_dir_name = "terminal";
pub const prompt_history_file_name = "history.jsonl";
pub const backups_dir_name = "backups";
/// The input box's unsent text of sessions not yet saved, one folder per
/// workspace (`src/core/session/draft_saver.zig`).
pub const drafts_dir_name = "drafts";
/// Workspace file index snapshots, one `<sha256>.idx` per listing.
const file_index_dir_name = "file-index";
/// Copies of model catalogs, one `<sha256>.json` per place and access.
pub const model_catalog_dir_name = "model-catalog";
pub const mcp_credentials_dir_name = "mcp-credentials";
/// The names of each MCP server's tools from its last list, one `<sha256>.json` per launch config.
const mcp_tool_names_dir_name = "mcp-tools";
pub const mcp_credentials_file_name = "credentials.json";

const settings_file_name = "settings.json";
/// The lock a settings save holds, beside the settings file.
pub const settings_lock_file_name = "settings.lock";
const mcp_config_file_name = "mcp.json";
const managed_skills_dir_name = "skills";
const mods_dir_name = "mods";
const logs_dir_name = "logs";
const trace_log_file_name = "trace.log";
const recordings_dir_name = "recordings";
const review_records_dir_name = "review-records";

/// The folder `FX_HOME` names, set once at startup by `useFxHome` before any
/// other thread runs. Null means fx keeps its files in `~/.fx`.
var fx_home: ?[]const u8 = null;

const FxHomeError = error{ FxHomeNotAbsolute, FxHomeIsRoot, FxHomeIsHome };

const LexicalComponents = struct {
    items: [max_lexical_components][]const u8 = undefined,
    depth: usize = 0,

    fn from(path: []const u8) LexicalComponents {
        var result: LexicalComponents = .{};
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (result.depth > 0) result.depth -= 1;
                continue;
            }
            if (result.depth < max_lexical_components) {
                result.items[result.depth] = part;
            }
            result.depth += 1;
        }
        return result;
    }

    fn isEqualOrAncestorOf(self: LexicalComponents, other: LexicalComponents) bool {
        if (self.depth > other.depth or self.depth > max_lexical_components) return false;
        for (self.items[0..self.depth], other.items[0..self.depth]) |ca, cb| {
            if (!std.mem.eql(u8, ca, cb)) return false;
        }
        return true;
    }
};

/// Points every profile path at `value`, which must be an absolute path
/// other than `/`, other than `home`, and not an ancestor of `home`: fx keeps
/// its folder private (`0700`), which would lock out `home` or a parent folder
/// above it. Pure and allocation-free: trailing slashes, repeated slashes, `.`,
/// and `..` are normalized lexically without touching the filesystem before
/// checking, and an empty value leaves the default. `value` must outlive the
/// process, as an environment string does.
pub fn useFxHome(value: []const u8, home: ?[]const u8) FxHomeError!void {
    if (value.len == 0) return;
    if (!std.Io.Dir.path.isAbsolute(value)) return error.FxHomeNotAbsolute;
    const trimmed = std.mem.trimEnd(u8, value, "/");
    if (trimmed.len == 0) return error.FxHomeIsRoot;
    const value_parts = LexicalComponents.from(trimmed);
    if (value_parts.depth == 0) return error.FxHomeIsRoot;
    if (value_parts.depth > max_lexical_components) return error.FxHomeIsHome;
    if (home) |path| {
        const trimmed_home = std.mem.trimEnd(u8, path, "/");
        if (std.mem.eql(u8, trimmed, trimmed_home)) return error.FxHomeIsHome;
        if (trimmed_home.len > 0 and std.Io.Dir.path.isAbsolute(path)) {
            const home_parts = LexicalComponents.from(trimmed_home);
            if (value_parts.isEqualOrAncestorOf(home_parts)) return error.FxHomeIsHome;
        }
    }
    fx_home = trimmed;
}

/// The raw configured `FX_HOME` slice (with trailing slashes trimmed), or null
/// when fx uses its default `~/.fx` location.
pub fn fxHomeRaw() ?[]const u8 {
    return fx_home;
}

const CanonicalPath = struct {
    /// Caller owns `path` and releases it via `deinit` with the same allocator.
    path: []u8,
    dev_ino: ?DevIno = null,

    pub const DevIno = struct {
        dev: u64,
        ino: u64,
    };

    pub fn deinit(self: CanonicalPath, alloc: Allocator) void {
        alloc.free(self.path);
    }
};

fn statDevIno(io: std.Io, path: []const u8) ?CanonicalPath.DevIno {
    if (comptime builtin.target.os.tag == .linux) {
        const statx = io_mod.linuxStatx(io, std.Io.Dir.cwd().handle, path, true) catch return null;
        const dev: u64 = (@as(u64, statx.dev_minor) & 0xff) |
            ((@as(u64, statx.dev_major) & 0xfff) << 8) |
            ((@as(u64, statx.dev_minor) & ~@as(u64, 0xff)) << 12) |
            ((@as(u64, statx.dev_major) & ~@as(u64, 0xfff)) << 32);
        return .{ .dev = dev, .ino = statx.ino };
    } else if (comptime is_posix_fs and builtin.link_libc) {
        const st = io_mod.posixStat(io, std.Io.Dir.cwd().handle, path, true) catch return null;
        const dev: u64 = if (@typeInfo(@TypeOf(st.dev)).int.signedness == .signed)
            @bitCast(@as(i64, @intCast(st.dev)))
        else
            @intCast(st.dev);
        return .{ .dev = dev, .ino = @intCast(st.ino) };
    } else {
        _ = &io;
        _ = &path;
        return null;
    }
}

/// Canonicalizes an absolute path by resolving `realpath` on POSIX (or walking
/// components left-to-right from `/` when the leaf does not yet exist, so `..`
/// pops from a preceding symlink's target rather than its parent) together with
/// its optional `(dev, ino)` identity. On non-POSIX targets such as
/// `wasm32-wasi`, returns the lexically resolved path only. Caller owns the
/// returned `CanonicalPath` and must call `deinit(alloc)`.
fn canonicalizePath(alloc: Allocator, io: std.Io, raw: []const u8) !CanonicalPath {
    if (raw.len == 0 or !std.Io.Dir.path.isAbsolute(raw)) return error.BadPathName;
    if (comptime !is_posix_fs or !builtin.link_libc) {
        _ = &io;
        return .{ .path = try std.Io.Dir.path.resolveAlloc(alloc, &.{raw}) };
    }
    if (io_mod.realpathAlloc(alloc, raw)) |resolved| {
        return .{
            .path = resolved,
            .dev_ino = statDevIno(io, resolved),
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var current = try alloc.dupe(u8, "/");
    errdefer alloc.free(current);
    var exists = true;

    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (std.mem.eql(u8, current, "/")) continue;
            const parent = std.Io.Dir.path.dirname(current) orelse "/";
            const next = try alloc.dupe(u8, parent);
            alloc.free(current);
            current = next;
            continue;
        }
        const candidate = try std.Io.Dir.path.join(alloc, &.{ current, segment });
        if (exists) {
            if (io_mod.realpathAlloc(alloc, candidate)) |resolved| {
                alloc.free(candidate);
                alloc.free(current);
                current = resolved;
            } else |err| switch (err) {
                error.FileNotFound => {
                    exists = false;
                    alloc.free(current);
                    current = candidate;
                },
                else => {
                    alloc.free(candidate);
                    return err;
                },
            }
        } else {
            alloc.free(current);
            current = candidate;
        }
    }
    return .{
        .path = current,
        .dev_ino = if (exists) statDevIno(io, current) else null,
    };
}

/// Returns whether two absolute paths refer to the same canonical location,
/// using `(dev, ino)` identity when both exist and canonical paths otherwise.
fn pathsReferToSameLocation(alloc: Allocator, io: std.Io, a: []const u8, b: []const u8) !bool {
    const ca = try canonicalizePath(alloc, io, a);
    defer ca.deinit(alloc);
    const cb = try canonicalizePath(alloc, io, b);
    defer cb.deinit(alloc);
    if (ca.dev_ino != null and cb.dev_ino != null) {
        return std.meta.eql(ca.dev_ino.?, cb.dev_ino.?);
    }
    return std.mem.eql(u8, ca.path, cb.path);
}

/// Returns whether `fx_home_path` resolves to `<home_dir>/.fx`. Uses the
/// caller-supplied `home_dir` (never `pw_dir`); returns `false` when `home_dir`
/// is null or not absolute so the profile stays isolated.
pub fn isSameAsDefaultFxHome(alloc: Allocator, io: std.Io, fx_home_path: []const u8, home_dir: ?[]const u8) !bool {
    const home = home_dir orelse return false;
    if (home.len == 0 or !std.Io.Dir.path.isAbsolute(home)) return false;
    const default_fx = try std.Io.Dir.path.join(alloc, &.{ home, root_dir_name });
    defer alloc.free(default_fx);
    return pathsReferToSameLocation(alloc, io, fx_home_path, default_fx);
}

fn canonicalPathIsEqualOrAncestorOf(candidate: []const u8, target: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, candidate, "/");
    if (trimmed.len == 0) return std.mem.startsWith(u8, target, "/");
    if (std.mem.eql(u8, trimmed, target)) return true;
    return target.len > trimmed.len and
        std.mem.startsWith(u8, target, trimmed) and
        target[trimmed.len] == '/';
}

/// Returns whether `fx_home_path` canonically equals `home_dir` or is a strict
/// ancestor of `home_dir` (including through symlinks or distinct mounts).
/// Returns `false` when `home_dir` is null or not absolute.
pub fn isCanonicalFxHomeHomeOrAncestor(alloc: Allocator, io: std.Io, fx_home_path: []const u8, home_dir: ?[]const u8) !bool {
    const home = home_dir orelse return false;
    if (home.len == 0 or !std.Io.Dir.path.isAbsolute(home)) return false;
    const canon_fx = try canonicalizePath(alloc, io, fx_home_path);
    defer canon_fx.deinit(alloc);
    const canon_home = try canonicalizePath(alloc, io, home);
    defer canon_home.deinit(alloc);
    if (canon_fx.dev_ino != null and canon_home.dev_ino != null and std.meta.eql(canon_fx.dev_ino.?, canon_home.dev_ino.?)) {
        return true;
    }
    if (canonicalPathIsEqualOrAncestorOf(canon_fx.path, canon_home.path)) return true;
    if (canon_fx.dev_ino) |fx_id| {
        var cursor: []const u8 = canon_home.path;
        while (std.Io.Dir.path.dirname(cursor)) |parent| {
            if (statDevIno(io, parent)) |parent_id| {
                if (std.meta.eql(fx_id, parent_id)) return true;
            }
            if (std.mem.eql(u8, parent, cursor)) break;
            cursor = parent;
        }
    }
    return false;
}

/// Returns whether `fx_home_path` canonically aliases `home_dir` (including
/// through symlinks). Returns `false` when `home_dir` is null or not absolute.
fn isCanonicalFxHomeSameAsHome(alloc: Allocator, io: std.Io, fx_home_path: []const u8, home_dir: ?[]const u8) !bool {
    const home = home_dir orelse return false;
    if (home.len == 0 or !std.Io.Dir.path.isAbsolute(home)) return false;
    return pathsReferToSameLocation(alloc, io, fx_home_path, home);
}

/// Clears the FX_HOME override for tests, which must restore the default.
pub fn resetFxHomeForTest() void {
    fx_home = null;
}

/// The folder that holds `$FX_HOME`, or null when it isn't set. fx uses it
/// as the home folder when `HOME` is unset, since profile paths then come
/// from `FX_HOME` alone.
pub fn fxHomeParent() ?[]const u8 {
    const root = fx_home orelse return null;
    return std.Io.Dir.path.dirname(root) orelse "/";
}

/// Whether `FX_HOME` moved fx's folder for this process.
pub fn fxHomeActive() bool {
    return fx_home != null;
}

const display_default = "~/" ++ root_dir_name;
const display_moved = "$FX_HOME";

/// How messages name fx's folder: `~/.fx`, or `$FX_HOME` when it is set.
pub fn displayRoot() []const u8 {
    return if (fx_home != null) display_moved else display_default;
}

/// `text` as written, with each `~/.fx` read as `$FX_HOME` when it is set.
/// Both versions are built at compile time.
pub fn displayText(comptime text: []const u8) []const u8 {
    const moved = comptime movedText(text);
    return if (fx_home != null) moved else text;
}

fn movedText(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var out: []const u8 = "";
        var rest: []const u8 = text;
        while (std.mem.find(u8, rest, display_default)) |at| {
            out = out ++ rest[0..at] ++ display_moved;
            rest = rest[at + display_default.len ..];
        }
        return out ++ rest;
    }
}

/// Writes runtime `text` the way `displayText` reads it.
pub fn writeDisplayText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    if (fx_home == null) return writer.writeAll(text);
    var rest = text;
    while (std.mem.find(u8, rest, display_default)) |at| {
        try writer.writeAll(rest[0..at]);
        try writer.writeAll(display_moved);
        rest = rest[at + display_default.len ..];
    }
    try writer.writeAll(rest);
}

/// The folder that holds fx's folder: `home`, or the parent of `$FX_HOME`.
/// Code that opens fx's folder without following symlinks opens this, then
/// `rootName()` inside it.
pub fn rootParent(home: []const u8) []const u8 {
    const root = fx_home orelse return home;
    return std.Io.Dir.path.dirname(root) orelse "/";
}

/// The name of fx's folder inside `rootParent`: `.fx`, or the last part of
/// `$FX_HOME`.
pub fn rootName() []const u8 {
    const root = fx_home orelse return root_dir_name;
    return std.Io.Dir.path.basename(root);
}

/// Joins `parts` under fx's folder. The caller owns the result.
pub fn rootPath(alloc: Allocator, home: []const u8, parts: []const []const u8) ![]u8 {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(alloc);
    try all.appendSlice(alloc, &.{ rootParent(home), rootName() });
    try all.appendSlice(alloc, parts);
    return std.Io.Dir.path.join(alloc, all.items);
}

pub fn rootDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{});
}

/// fx's folder as `fx status` shows it, or null when neither `FX_HOME` nor
/// `home` names one. The caller owns the result.
pub fn activeRoot(alloc: Allocator, home: ?[]const u8) !?[]u8 {
    if (fx_home == null and home == null) return null;
    return try rootDir(alloc, home orelse "");
}

pub fn settingsPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{settings_file_name});
}

pub fn settingsLockPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{settings_lock_file_name});
}

pub fn mcpConfigPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mcp_config_file_name});
}

fn mcpCredentialsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mcp_credentials_dir_name});
}

fn mcpCredentialsPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ mcp_credentials_dir_name, mcp_credentials_file_name });
}

pub fn mcpToolNamesDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mcp_tool_names_dir_name});
}

pub fn managedSkillsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{managed_skills_dir_name});
}

pub fn modsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mods_dir_name});
}

/// The mods folder that sits beside a managed skills folder under the same
/// fx folder (`rootPath` joins both). Null when the path has no parent.
pub fn modsDirBesideSkills(alloc: Allocator, managed_skills_dir: []const u8) !?[]u8 {
    const fx_folder = std.Io.Dir.path.dirname(managed_skills_dir) orelse return null;
    return try std.Io.Dir.path.join(alloc, &.{ fx_folder, mods_dir_name });
}

/// `managedSkillsDir` inside `root_parent`, the folder that holds fx's
/// folder, such as the real path of `rootParent`. The caller owns the result.
pub fn managedSkillsDirIn(alloc: Allocator, root_parent: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ root_parent, rootName(), managed_skills_dir_name });
}

/// Agent profiles, one folder each. A repository keeps its own under
/// `<workspace>/.fx/agents`.
pub const agents_dir_name = "agents";

pub fn agentsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{agents_dir_name});
}

pub fn authPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{auth_file_name});
}

fn chatgptAuthPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{chatgpt_auth_file_name});
}

fn googleAuthPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{google_auth_file_name});
}

fn apiKeyPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{api_key_file_name});
}

fn geminiApiKeyPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{gemini_api_key_file_name});
}

pub fn sessionsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{sessions_dir_name});
}

/// The host records, which list the sessions that ran together in one fx
/// process.
pub fn hostsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{hosts_dir_name});
}

pub fn promptHistoryPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{prompt_history_file_name});
}

fn backupsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{backups_dir_name});
}

/// Workspace file index snapshots. Follows `FX_HOME` like every fx folder.
pub fn fileIndexDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{file_index_dir_name});
}

pub fn logsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{logs_dir_name});
}

pub fn traceLogPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ logs_dir_name, trace_log_file_name });
}

pub const diagnostics_dir_name = "diagnostics";
pub const last_shutdown_report_file_name = "last-shutdown.json";
pub const last_crash_report_file_name = "last-crash.jsonl";

pub fn lastShutdownReportPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ diagnostics_dir_name, last_shutdown_report_file_name });
}

pub fn lastCrashReportPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ diagnostics_dir_name, last_crash_report_file_name });
}

pub fn recordingsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{recordings_dir_name});
}

/// The folder where `FX_DEBUG_REVIEW_RECORD=1` saves each auto-mode review
/// request and the reviewer's answer. It sits under the profile folder.
pub fn reviewRecordsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{review_records_dir_name});
}

test "profile path helpers preserve current default locations" {
    const alloc = std.testing.allocator;

    const root = try rootDir(alloc, "/tmp/fake-home");
    defer alloc.free(root);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx", root);

    const settings = try settingsPath(alloc, "/tmp/fake-home");
    defer alloc.free(settings);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/settings.json", settings);

    const mcp = try mcpConfigPath(alloc, "/tmp/fake-home");
    defer alloc.free(mcp);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/mcp.json", mcp);

    const mcp_credentials_dir = try mcpCredentialsDir(alloc, "/tmp/fake-home");
    defer alloc.free(mcp_credentials_dir);
    try std.testing.expectEqualStrings(
        "/tmp/fake-home/.fx/mcp-credentials",
        mcp_credentials_dir,
    );

    const mcp_credentials = try mcpCredentialsPath(alloc, "/tmp/fake-home");
    defer alloc.free(mcp_credentials);
    try std.testing.expectEqualStrings(
        "/tmp/fake-home/.fx/mcp-credentials/credentials.json",
        mcp_credentials,
    );

    const skills = try managedSkillsDir(alloc, "/tmp/fake-home");
    defer alloc.free(skills);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/skills", skills);

    const mods = try modsDir(alloc, "/tmp/fake-home");
    defer alloc.free(mods);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/mods", mods);

    const auth = try authPath(alloc, "/tmp/fake-home");
    defer alloc.free(auth);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/auth.json", auth);

    const chatgpt_auth = try chatgptAuthPath(alloc, "/tmp/fake-home");
    defer alloc.free(chatgpt_auth);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/chatgpt-auth.json", chatgpt_auth);

    const google_auth = try googleAuthPath(alloc, "/tmp/fake-home");
    defer alloc.free(google_auth);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/google-auth.json", google_auth);

    const api_key = try apiKeyPath(alloc, "/tmp/fake-home");
    defer alloc.free(api_key);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/api-key", api_key);

    const gemini_api_key = try geminiApiKeyPath(alloc, "/tmp/fake-home");
    defer alloc.free(gemini_api_key);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/gemini-api-key", gemini_api_key);

    const sessions = try sessionsDir(alloc, "/tmp/fake-home");
    defer alloc.free(sessions);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/sessions", sessions);

    const history = try promptHistoryPath(alloc, "/tmp/fake-home");
    defer alloc.free(history);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/history.jsonl", history);

    const backups = try backupsDir(alloc, "/tmp/fake-home");
    defer alloc.free(backups);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/backups", backups);

    const logs = try logsDir(alloc, "/tmp/fake-home");
    defer alloc.free(logs);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/logs", logs);

    const trace = try traceLogPath(alloc, "/tmp/fake-home");
    defer alloc.free(trace);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/logs/trace.log", trace);

    const recordings = try recordingsDir(alloc, "/tmp/fake-home");
    defer alloc.free(recordings);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/recordings", recordings);

    const review_records = try reviewRecordsDir(alloc, "/tmp/fake-home");
    defer alloc.free(review_records);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/review-records", review_records);
}

test "FX_HOME moves every profile path and how messages name it" {
    const alloc = std.testing.allocator;
    defer fx_home = null;

    try std.testing.expectEqualStrings("~/.fx", displayRoot());
    try std.testing.expectEqualStrings("/tmp/fake-home", rootParent("/tmp/fake-home"));
    try std.testing.expectEqualStrings(".fx", rootName());
    try std.testing.expectEqualStrings("back up ~/.fx/sessions", displayText("back up ~/.fx/sessions"));
    try useFxHome("", null);
    try std.testing.expect(!fxHomeActive());
    try std.testing.expectError(error.FxHomeNotAbsolute, useFxHome("profiles/work", null));
    try std.testing.expectError(error.FxHomeIsRoot, useFxHome("///", null));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users/me/", "/Users/me"));
    try std.testing.expect(!fxHomeActive());

    try useFxHome("/tmp/fx-profile/", "/Users/me");
    try std.testing.expectEqualStrings("/tmp", fxHomeParent().?);
    try std.testing.expect(fxHomeActive());
    try std.testing.expectEqualStrings("$FX_HOME", displayRoot());
    try std.testing.expectEqualStrings(
        "back up $FX_HOME/sessions, or $FX_HOME/backups",
        displayText("back up ~/.fx/sessions, or ~/.fx/backups"),
    );
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeDisplayText(&writer, "edit ~/.fx/settings.json");
    try std.testing.expectEqualStrings("edit $FX_HOME/settings.json", writer.buffered());
    try std.testing.expectEqualStrings("/tmp", rootParent("/tmp/fake-home"));
    try std.testing.expectEqualStrings("fx-profile", rootName());

    const root = try rootDir(alloc, "/tmp/fake-home");
    defer alloc.free(root);
    try std.testing.expectEqualStrings("/tmp/fx-profile", root);
    const settings = try settingsPath(alloc, "/tmp/fake-home");
    defer alloc.free(settings);
    try std.testing.expectEqualStrings("/tmp/fx-profile/settings.json", settings);
    const trace = try traceLogPath(alloc, "/tmp/fake-home");
    defer alloc.free(trace);
    try std.testing.expectEqualStrings("/tmp/fx-profile/logs/trace.log", trace);
    const mods = try modsDir(alloc, "/tmp/fake-home");
    defer alloc.free(mods);
    try std.testing.expectEqualStrings("/tmp/fx-profile/mods", mods);

    try useFxHome("/fx", null);
    try std.testing.expectEqualStrings("/", rootParent("/tmp/fake-home"));
    try std.testing.expectEqualStrings("fx", rootName());
}

test "file index folder follows FX_HOME" {
    const alloc = std.testing.allocator;
    defer resetFxHomeForTest();

    resetFxHomeForTest();
    const default_dir = try fileIndexDir(alloc, "/home/u");
    defer alloc.free(default_dir);
    try std.testing.expectEqualStrings("/home/u/.fx/file-index", default_dir);

    try useFxHome("/tmp/fx-profile", "/home/u");
    const moved_dir = try fileIndexDir(alloc, "/home/u");
    defer alloc.free(moved_dir);
    try std.testing.expectEqualStrings("/tmp/fx-profile/file-index", moved_dir);
}

test "agent profiles and host records follow FX_HOME" {
    const alloc = std.testing.allocator;
    defer resetFxHomeForTest();

    resetFxHomeForTest();
    const default_agents = try agentsDir(alloc, "/h");
    defer alloc.free(default_agents);
    try std.testing.expectEqualStrings("/h/.fx/agents", default_agents);
    const default_hosts = try hostsDir(alloc, "/h");
    defer alloc.free(default_hosts);
    try std.testing.expectEqualStrings("/h/.fx/hosts", default_hosts);

    try useFxHome("/tmp/fx-profile", "/h");
    const moved_agents = try agentsDir(alloc, "/h");
    defer alloc.free(moved_agents);
    try std.testing.expectEqualStrings("/tmp/fx-profile/agents", moved_agents);
    const moved_hosts = try hostsDir(alloc, "/h");
    defer alloc.free(moved_hosts);
    try std.testing.expectEqualStrings("/tmp/fx-profile/hosts", moved_hosts);
}

test "useFxHome rejects lexical aliases and ancestors of home without allocating" {
    defer resetFxHomeForTest();
    resetFxHomeForTest();

    try std.testing.expectError(error.FxHomeIsRoot, useFxHome("//.", null));
    try std.testing.expectError(error.FxHomeIsRoot, useFxHome("/a/..", null));
    try std.testing.expectError(error.FxHomeIsRoot, useFxHome("/a/../..", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsRoot, useFxHome("/Users/example/../..", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users/example/.", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users/example//", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users//example/sub/..", "/Users/example/"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users/example/..", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users/example/../.", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/Users/example/nonexistent/..", "/Users/example"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/a", "/a/b/c"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/a/b", "/a/b/c"));
    try std.testing.expectError(error.FxHomeIsHome, useFxHome("/a/b/c", "/a/b/c"));
    try std.testing.expect(fxHomeRaw() == null);

    try useFxHome("/Users/example2", "/Users/example");
    try std.testing.expectEqualStrings("/Users/example2", fxHomeRaw().?);
    try useFxHome("/a/b/c2", "/a/b/c");
    try useFxHome("/a/b/other", "/a/b/c");
    try useFxHome("/a/b/c/.fx", "/a/b/c");
    try useFxHome("/Users/example/work/", "/Users/example");
    try std.testing.expectEqualStrings("/Users/example/work", fxHomeRaw().?);
}

test "canonicalizePath resolves symlink ancestors, missing leaves, and default FX_HOME" {
    if (comptime !is_posix_fs or !builtin.link_libc) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "real-home");
    tmp.dir.symLink(io, "real-home", "link-home", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };

    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const real_home = try std.Io.Dir.path.join(alloc, &.{ base, "real-home" });
    defer alloc.free(real_home);
    const link_home = try std.Io.Dir.path.join(alloc, &.{ base, "link-home" });
    defer alloc.free(link_home);
    const real_fx = try std.Io.Dir.path.join(alloc, &.{ real_home, ".fx" });
    defer alloc.free(real_fx);
    const link_fx_missing = try std.Io.Dir.path.join(alloc, &.{ link_home, ".fx" });
    defer alloc.free(link_fx_missing);
    const other_fx = try std.Io.Dir.path.join(alloc, &.{ base, "other-fx" });
    defer alloc.free(other_fx);

    const canon_missing = try canonicalizePath(alloc, io, link_fx_missing);
    defer canon_missing.deinit(alloc);
    try std.testing.expectEqualStrings(real_fx, canon_missing.path);
    try std.testing.expect(canon_missing.dev_ino == null);

    try std.testing.expect(try isSameAsDefaultFxHome(alloc, io, link_fx_missing, real_home));
    try std.testing.expect(!(try isSameAsDefaultFxHome(alloc, io, other_fx, real_home)));
    try std.testing.expect(!(try isSameAsDefaultFxHome(alloc, io, real_fx, null)));
    try std.testing.expect(try isCanonicalFxHomeSameAsHome(alloc, io, link_home, real_home));

    try tmp.dir.createDirPath(io, "real-home/.fx");
    const canon_real = try canonicalizePath(alloc, io, real_fx);
    defer canon_real.deinit(alloc);
    const canon_link = try canonicalizePath(alloc, io, link_fx_missing);
    defer canon_link.deinit(alloc);
    try std.testing.expect(canon_real.dev_ino != null);
    try std.testing.expectEqual(canon_real.dev_ino, canon_link.dev_ino);
    try std.testing.expect(try isSameAsDefaultFxHome(alloc, io, link_fx_missing, real_home));

    try tmp.dir.createDirPath(io, "parent/nested-home");
    try tmp.dir.createDirPath(io, "parent/nested-home2");
    try tmp.dir.symLink(io, "parent", "link-parent", .{ .is_directory = true });
    const nested_home = try std.Io.Dir.path.join(alloc, &.{ base, "parent", "nested-home" });
    defer alloc.free(nested_home);
    const sibling_home = try std.Io.Dir.path.join(alloc, &.{ base, "parent", "nested-home2" });
    defer alloc.free(sibling_home);
    const link_parent = try std.Io.Dir.path.join(alloc, &.{ base, "link-parent" });
    defer alloc.free(link_parent);
    const nested_parent_dot = try std.Io.Dir.path.join(alloc, &.{ nested_home, "..", "." });
    defer alloc.free(nested_parent_dot);
    const nested_nonexistent_up = try std.Io.Dir.path.join(alloc, &.{ nested_home, "nonexistent", ".." });
    defer alloc.free(nested_nonexistent_up);
    try std.testing.expect(try isCanonicalFxHomeHomeOrAncestor(alloc, io, link_parent, nested_home));
    try std.testing.expect(try isCanonicalFxHomeHomeOrAncestor(alloc, io, nested_parent_dot, nested_home));
    try std.testing.expect(try isCanonicalFxHomeHomeOrAncestor(alloc, io, nested_nonexistent_up, nested_home));
    try std.testing.expect(!(try isCanonicalFxHomeHomeOrAncestor(alloc, io, sibling_home, nested_home)));
    try std.testing.expect(!(try isCanonicalFxHomeHomeOrAncestor(alloc, io, link_parent, null)));
}

test "canonicalizePath pops dot-dot after resolving preceding symlink target" {
    if (comptime !is_posix_fs or !builtin.link_libc) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "other/sub");
    try tmp.dir.createDirPath(io, "holder");
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);
    const target = try std.Io.Dir.path.join(alloc, &.{ base, "other", "sub" });
    defer alloc.free(target);
    tmp.dir.symLink(io, target, "holder/link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };

    const raw = try std.Io.Dir.path.join(alloc, &.{ base, "holder", "link", "..", ".fx" });
    defer alloc.free(raw);
    const expected = try std.Io.Dir.path.join(alloc, &.{ base, "other", ".fx" });
    defer alloc.free(expected);
    const wrong = try std.Io.Dir.path.join(alloc, &.{ base, "holder", ".fx" });
    defer alloc.free(wrong);

    const canon = try canonicalizePath(alloc, io, raw);
    defer canon.deinit(alloc);
    try std.testing.expectEqualStrings(expected, canon.path);
    try std.testing.expect(!std.mem.eql(u8, wrong, canon.path));
    try std.testing.expect(canon.dev_ino == null);
}

const fx_home_canonical_alias_buffer_bytes = 256;

fn checkFxHomeFuzzCase(alloc: Allocator, value: []const u8, home: ?[]const u8) !void {
    resetFxHomeForTest();
    if (useFxHome(value, home)) |_| {
        if (value.len == 0) {
            try std.testing.expect(fxHomeRaw() == null);
            return;
        }
        try std.testing.expect(std.Io.Dir.path.isAbsolute(value));
        try std.testing.expectEqualStrings(std.mem.trimEnd(u8, value, "/"), fxHomeRaw().?);
        if (comptime is_posix_fs) {
            const resolved_value = try std.Io.Dir.path.resolveAlloc(alloc, &.{value});
            defer alloc.free(resolved_value);
            try std.testing.expect(!std.mem.eql(u8, resolved_value, "/"));
            if (home) |home_path| {
                if (home_path.len > 0 and std.Io.Dir.path.isAbsolute(home_path)) {
                    const resolved_home = try std.Io.Dir.path.resolveAlloc(alloc, &.{home_path});
                    defer alloc.free(resolved_home);
                    if (resolved_home.len > 1) {
                        try std.testing.expect(!canonicalPathIsEqualOrAncestorOf(resolved_value, resolved_home));
                    }
                }
            }
        }
    } else |_| {
        try std.testing.expect(fxHomeRaw() == null);
    }
}

fn fuzzFxHomeCanonicalAlias(_: void, smith: *std.testing.Smith) !void {
    defer resetFxHomeForTest();
    const alloc = std.testing.allocator;
    var buffer: [fx_home_canonical_alias_buffer_bytes]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    for ([_]?[]const u8{ null, "/", "/Users/example", "/Users/example/", "//Users//example/.", "/a/b/c" }) |home| {
        try checkFxHomeFuzzCase(alloc, raw, home);
    }
    if (std.mem.findScalar(u8, raw, 0)) |sep| {
        try checkFxHomeFuzzCase(alloc, raw[0..sep], raw[sep + 1 ..]);
    }
}

test "fx_home_canonical_alias: useFxHome rejects home and ancestor aliases on fuzzed paths" {
    const seeds = @import("fuzz_seed").slices(.{
        "",
        "/",
        "//.",
        "/a/..",
        "relative/path",
        "/Users/example",
        "/Users/example/.",
        "/Users//example/sub/..",
        "/Users/example/..",
        "/Users/example2",
        "/Users/example/.fx",
        "/a/b\x00/a/b/c",
        "/a/b/c/..\x00/a/b/d",
        "/a/b/c2\x00/a/b/c",
    });
    try std.testing.fuzz({}, fuzzFxHomeCanonicalAlias, .{ .corpus = &(seeds ++ @import("fuzz_corpus").fx_home_canonical_alias.*) });
}
