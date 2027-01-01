const std = @import("std");

const Allocator = std.mem.Allocator;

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

const settings_file_name = "settings.json";
/// The lock a settings save holds, beside the settings file.
pub const settings_lock_file_name = "settings.lock";
const mcp_config_file_name = "mcp.json";
const managed_skills_dir_name = "skills";
const logs_dir_name = "logs";
const trace_log_file_name = "trace.log";
const recordings_dir_name = "recordings";
const review_records_dir_name = "review-records";

/// The folder `FX_HOME` names, set once at startup by `useFxHome` before any
/// other thread runs. Null means fx keeps its files in `~/.fx`.
var fx_home: ?[]const u8 = null;
var fx_home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

pub const FxHomeError = error{ FxHomeNotAbsolute, FxHomeIsRoot, FxHomeIsHome, FxHomeUnresolvable };

/// Collapses `//`, `.`, and `..` in an absolute POSIX path into `out`.
/// Returns null if `path` is not absolute, holds a NUL byte, or cannot fit
/// in `out` with a trailing NUL byte.
pub fn normalizeAbsolutePosix(path: []const u8, out: []u8) ?[]const u8 {
    if (path.len == 0 or !std.Io.Dir.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return null;
    var len: usize = 0;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            len = std.mem.findScalarLast(u8, out[0..len], '/') orelse 0;
        } else {
            if (len + 1 + part.len >= out.len) return null;
            out[len] = '/';
            @memcpy(out[len + 1 ..][0..part.len], part);
            len += 1 + part.len;
        }
    }
    return if (len == 0) "/" else out[0..len];
}

/// Whether `candidate` equals `target` or names a folder above it.
/// Both arguments must be lexically normalized absolute POSIX paths.
pub fn isSameOrAncestor(candidate: []const u8, target: []const u8) bool {
    return std.mem.eql(u8, candidate, "/") or std.mem.eql(u8, candidate, target) or (target.len > candidate.len and std.mem.startsWith(u8, target, candidate) and target[candidate.len] == '/');
}

/// Points every profile path at `value`, which must be an absolute path
/// other than `/`, `home`, or a folder above `home`: fx keeps its folder
/// private, which would close the home folder to everyone else. The path is
/// stored lexically normalized without `//`, `.`, `..`, or a trailing `/`.
/// An empty value leaves the default.
pub fn useFxHome(value: []const u8, home: ?[]const u8) FxHomeError!void {
    if (value.len == 0) return;
    if (!std.Io.Dir.path.isAbsolute(value) or std.mem.findScalar(u8, value, 0) != null) return error.FxHomeNotAbsolute;
    var norm_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const norm_val = normalizeAbsolutePosix(value, &norm_buf) orelse return error.FxHomeUnresolvable;
    if (std.mem.eql(u8, norm_val, "/")) return error.FxHomeIsRoot;
    if (home) |path| if (std.Io.Dir.path.isAbsolute(path) and std.mem.findScalar(u8, path, 0) == null) {
        var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const norm_home = normalizeAbsolutePosix(path, &home_buf) orelse return error.FxHomeUnresolvable;
        if (isSameOrAncestor(norm_val, norm_home)) return error.FxHomeIsHome;
    };
    @memcpy(fx_home_buf[0..norm_val.len], norm_val);
    fx_home = fx_home_buf[0..norm_val.len];
}

/// Clears the FX_HOME override for tests, which must restore the default.
pub fn resetFxHomeForTest() void {
    fx_home = null;
}

/// The folder that holds `$FX_HOME`, or null when it isn't set. fx uses it
/// as the home folder when `HOME` is unset, since profile paths then come
/// from `FX_HOME` alone.
pub noinline fn fxHomeParent() ?[]const u8 {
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

pub fn mcpToolNamesDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mcp_tool_names_dir_name});
}

pub fn managedSkillsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{managed_skills_dir_name});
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

    const skills = try managedSkillsDir(alloc, "/tmp/fake-home");
    defer alloc.free(skills);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/skills", skills);

    const sessions = try sessionsDir(alloc, "/tmp/fake-home");
    defer alloc.free(sessions);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/sessions", sessions);

    const history = try promptHistoryPath(alloc, "/tmp/fake-home");
    defer alloc.free(history);
    try std.testing.expectEqualStrings("/tmp/fake-home/.fx/history.jsonl", history);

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

test "FX_HOME normalizes lexical segments and rejects root, home, ancestors, and NUL" {
    defer resetFxHomeForTest();
    const home = "/home/example";

    try std.testing.expect(isSameOrAncestor("/home/example", "/home/example"));
    try std.testing.expect(isSameOrAncestor("/home", "/home/example"));
    try std.testing.expect(isSameOrAncestor("/", "/home/example"));
    try std.testing.expect(!isSameOrAncestor("/home/example", "/home/example-other"));
    try std.testing.expect(!isSameOrAncestor("/home/example/.fx", "/home/example"));

    for ([_][]const u8{ "/", "///", "/.", "/..", "/a/..", "/a/b/../.." }) |bad| {
        try std.testing.expectError(error.FxHomeIsRoot, useFxHome(bad, home));
        try std.testing.expectError(error.FxHomeIsRoot, useFxHome(bad, null));
    }
    for ([_][]const u8{
        "/home/example",
        "/home/example/",
        "/home/example/.",
        "/home/example/./",
        "/home/example/sub/..",
        "/home/example/..",
        "/home",
        "//home//example",
        "/home/./example/a/..",
    }) |bad| {
        try std.testing.expectError(error.FxHomeIsHome, useFxHome(bad, home));
    }
    try std.testing.expectError(error.FxHomeNotAbsolute, useFxHome("relative", home));
    try std.testing.expectError(error.FxHomeNotAbsolute, useFxHome("/tmp/fx\x00home", home));
    try std.testing.expect(!fxHomeActive());

    // Relative home and NUL home do not block valid absolute FX_HOME; overlong home fails closed.
    try useFxHome("/tmp/fx-ok", "relative/home");
    try std.testing.expectEqualStrings("fx-ok", rootName());
    try std.testing.expectError(error.FxHomeIsRoot, useFxHome("/.", home));
    try std.testing.expectEqualStrings("fx-ok", rootName());

    var long_home: [std.Io.Dir.max_path_bytes + 8]u8 = @splat('a');
    long_home[0] = '/';
    try std.testing.expectError(error.FxHomeUnresolvable, useFxHome("/tmp/fx-ok", &long_home));

    var exact_val: [std.Io.Dir.max_path_bytes]u8 = @splat('b');
    exact_val[0] = '/';
    try std.testing.expectError(error.FxHomeUnresolvable, useFxHome(&exact_val, home));
    try std.testing.expectError(error.FxHomeUnresolvable, useFxHome("/tmp/fx-ok", &exact_val));

    var max_ok: [std.Io.Dir.max_path_bytes - 1]u8 = @splat('c');
    max_ok[0] = '/';
    try useFxHome(&max_ok, home);
    try std.testing.expectEqualStrings(max_ok[1..], rootName());

    var long_val: [std.Io.Dir.max_path_bytes + 8]u8 = @splat('b');
    long_val[0] = '/';
    try std.testing.expectError(error.FxHomeUnresolvable, useFxHome(&long_val, home));

    // Normalized allowed paths never keep "." or ".." as rootName().
    const allowed = [_]struct { raw: []const u8, parent: []const u8, name: []const u8 }{
        .{ .raw = "/home/example/.fx", .parent = "/home/example", .name = ".fx" },
        .{ .raw = "/home/example/custom", .parent = "/home/example", .name = "custom" },
        .{ .raw = "/home/example-other", .parent = "/home", .name = "example-other" },
        .{ .raw = "/tmp/fx-profile/", .parent = "/tmp", .name = "fx-profile" },
        .{ .raw = "/fx", .parent = "/", .name = "fx" },
        .{ .raw = "/tmp/sub/../fx", .parent = "/tmp", .name = "fx" },
        .{ .raw = "/tmp/fx/.", .parent = "/tmp", .name = "fx" },
        .{ .raw = "//tmp///a//./../fx/.", .parent = "/tmp", .name = "fx" },
    };
    for (allowed) |case| {
        try useFxHome(case.raw, home);
        try std.testing.expectEqualStrings(case.parent, rootParent(home));
        try std.testing.expectEqualStrings(case.name, rootName());
    }

    // HOME=/ allows any non-root FX_HOME.
    try useFxHome("/tmp/fx", "/");
    try std.testing.expectEqualStrings("fx", rootName());
}

test "fixed-seed fuzz: FX_HOME matches reference normalization and containment" {
    defer resetFxHomeForTest();
    var prng = std.Random.DefaultPrng.init(0x2026_1230);
    const rand = prng.random();
    const tokens = [_][]const u8{ "", ".", "..", "home", "example", "example-other", "sub", "fx", "a", "b" };
    const home_norm = "/home/example";
    var raw_buf: [256]u8 = undefined;
    var ref_buf: [256]u8 = undefined;
    var segs: [32][]const u8 = undefined;

    for (0..512) |_| {
        resetFxHomeForTest();
        var raw_len: usize = 0;
        var seg_len: usize = 0;
        const count = 1 + rand.uintLessThan(usize, 8);
        for (0..count) |_| {
            const slashes: usize = if (rand.boolean()) 1 else 2;
            for (0..slashes) |_| {
                raw_buf[raw_len] = '/';
                raw_len += 1;
            }
            const tok = tokens[rand.uintLessThan(usize, tokens.len)];
            @memcpy(raw_buf[raw_len..][0..tok.len], tok);
            raw_len += tok.len;
            if (tok.len == 0 or std.mem.eql(u8, tok, ".")) continue;
            if (std.mem.eql(u8, tok, "..")) {
                if (seg_len > 0) seg_len -= 1;
                continue;
            }
            segs[seg_len] = tok;
            seg_len += 1;
        }
        var ref_len: usize = 0;
        if (seg_len == 0) {
            ref_buf[0] = '/';
            ref_len = 1;
        } else {
            for (segs[0..seg_len]) |seg| {
                ref_buf[ref_len] = '/';
                ref_len += 1;
                @memcpy(ref_buf[ref_len..][0..seg.len], seg);
                ref_len += seg.len;
            }
        }
        const raw = raw_buf[0..raw_len];
        const expected = ref_buf[0..ref_len];
        const is_root = std.mem.eql(u8, expected, "/");
        const is_home_or_anc = std.mem.eql(u8, expected, home_norm) or
            std.mem.eql(u8, expected, "/home");
        if (is_root) {
            try std.testing.expectError(error.FxHomeIsRoot, useFxHome(raw, home_norm));
            try std.testing.expect(!fxHomeActive());
        } else if (is_home_or_anc) {
            try std.testing.expectError(error.FxHomeIsHome, useFxHome(raw, home_norm));
            try std.testing.expect(!fxHomeActive());
        } else {
            try useFxHome(raw, home_norm);
            const leaf = rootName();
            try std.testing.expect(!std.mem.eql(u8, leaf, "."));
            try std.testing.expect(!std.mem.eql(u8, leaf, ".."));
            try std.testing.expectEqualStrings(segs[seg_len - 1], leaf);
            const full = try std.Io.Dir.path.join(std.testing.allocator, &.{ rootParent(home_norm), leaf });
            defer std.testing.allocator.free(full);
            try std.testing.expectEqualStrings(expected, full);
        }
    }
}
