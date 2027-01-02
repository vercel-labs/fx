//! The one way fx runs git itself: the `fx pr` and `fx issue` snapshot, the
//! agent's auto-run `git status`, `git diff` and `git log`, and the workspace
//! capture route into an fx-owned store. A repository's own
//! config can name programs: fsmonitor, hooks, a pager, diff drivers, filter
//! drivers and a signature verifier. Every invocation turns those off, while
//! the user's global and system config stay trusted, so a global Git LFS still
//! works. When fx cannot establish that, `prepare` refuses and git does not run.
//!
//! TLA+ model: `tests/tla/shell_command/GitAdmission.tla`.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const indexer = @import("../indexer/indexer.zig");
const packed_words = @import("../shared/packed_words.zig");
const repo_path = @import("../shared/repo_path.zig");

const Allocator = std.mem.Allocator;

/// The oldest git these settings were checked against with planted programs
/// for every route: 2.25.1, 2.34.1 and 2.54.0. `core.fsmonitor` became a
/// boolean in git 2.36; older git runs the value as a hook command, and the
/// fixed PATH resolves `false` to the system `false`, which does nothing.
const minimum_major: u32 = 2;
const minimum_minor: u32 = 25;
/// `git config --show-scope` was added in git 2.26; 2.25.x queries hooks and
/// local/worktree config separately.
const scope_flag_minimum_minor: u32 = 26;
/// The capture route needs `init --object-format` and `rev-parse
/// --show-object-format`, both from git 2.29.
const store_minimum_minor: u32 = 29;

const max_probe_output: usize = 4096;

pub const Refusal = enum {
    git_missing,
    git_version_unknown,
    git_too_old,
    repo_config_unavailable,
    /// `-c` splits at the first `=`, so such a driver cannot be blanked.
    unsupported_filter_name,
    /// git would use a different repository than the one whose config fx read.
    repository_mismatch,
    /// git could not list the hooks that config defines.
    hook_config_unavailable,
    /// `-c` splits at the first `=`, so such a hook cannot be turned off.
    unsupported_hook_name,
    /// The caller's deadline passed before git's own checks finished
    /// (`prepareWithin`).
    timed_out,
    /// The caller's cancel flag ended git's own checks (`prepareWithin`, `prepareStore`).
    cancelled,
};

pub const repo_config_null_byte_warning = "Git config contains a null byte and cannot be verified automatically.";

/// Whether a filter or hook name holds `=` or a null byte, either of which
/// cannot be passed safely in a `-c key=value` argument.
fn hasUnsafeOverrideByte(name: []const u8) bool {
    return std.mem.findScalar(u8, name, '=') != null or std.mem.findScalar(u8, name, 0) != null;
}

/// Whether the repository config covering `cwd` fails to load solely because it
/// holds a null byte. Reads config as data only and starts no process.
pub fn repoConfigHasNullByte(alloc: Allocator, cwd: []const u8) Allocator.Error!bool {
    if (comptime !supports_local_git) return false;
    const filters = indexer.repoFilters(alloc, cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RepoConfigUnavailable => return false,
    };
    defer filters.deinit(alloc);
    return filters.has_null_byte;
}

pub const Ready = struct {
    /// Static path from `trustedExecutable`.
    executable: []const u8,
    /// Filter drivers defined by repository-scope config.
    filter_names: []const []const u8,
    /// Hooks that config defines with `hook.<name>.command` (git 2.54), as git reads config in this repository: its own, global and system config and their includes. Each command turns them off.
    hook_names: []const []const u8 = &.{},
    /// The git directory fx's discovery found for the directory, without
    /// running git; null when no repository holds it.
    git_dir: ?[]const u8 = null,
    /// Whether `requiresReview` routes auto-mode git reads to review (repo or
    /// active global filter, submodule, outside `core.worktree`, custom object
    /// format, or unverifiable index/probe).
    has_filter: bool = false,
    /// Whether `cwd` is inside a verified linked worktree (so only `git status`
    /// may stay review-free; `git diff` and `git log` still route to review).
    linked_worktree: bool = false,
};

pub const Prepared = union(enum) {
    ready: Ready,
    refused: Refusal,
};

pub const Subcommand = enum { status, diff, log, branch, rev_parse };

/// Default total budget across `prepare`'s own git probes so a blocking include
/// (such as a FIFO without a writer) cannot stall admission or `fx doctor`.
const default_prepare_timeout_ms: i64 = 5_000;

/// Decides whether git may run in the absolute directory `cwd`: reads the
/// repository's config as data, checks the trusted git's version once per
/// process, and confirms git resolves the same repository fx read, all within
/// `default_prepare_timeout_ms`. All memory belongs to `arena`.
pub fn prepare(arena: Allocator, cwd: []const u8) Allocator.Error!Prepared {
    return prepareWithin(arena, cwd, .{ .timeout_ms = default_prepare_timeout_ms });
}

/// `prepare` whose own git runs (version check, `rev-parse`, and config
/// listings) stop at `limits`' deadline and cancel flag, for a caller with one
/// budget for all its work. When `limits.deadline` is null, all probes share a
/// single deadline computed from `limits.timeout_ms`. A check the deadline ends
/// kills and reaps the child process group and refuses with `timed_out`.
pub fn prepareWithin(arena: Allocator, cwd: []const u8, limits: Limits) Allocator.Error!Prepared {
    var bounded = limits;
    if (bounded.deadline == null) {
        bounded.deadline = .fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(bounded.timeout_ms) });
    }
    return prepareWith(arena, cwd, boundedChecks(&bounded)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TimeoutExpired => return refuse(stoppedBy(bounded), cwd),
    };
}

const CheckError = Allocator.Error || error{TimeoutExpired};

const CheckOutput = union(enum) {
    exited: struct {
        code: u8,
        stdout: []const u8,
    },
    failed,
};

/// Runs one of `prepare`'s own git checks, `argv` in `cwd`, in safe git's
/// environment. Returns its exit code and standard output when the process
/// exited normally within `output_limit` bytes, or `.failed` when it could not
/// start, was terminated by a signal, or exceeded `output_limit`. Memory
/// belongs to `arena`.
const CheckRunner = struct {
    context: ?*const anyopaque = null,
    run: *const fn (
        context: ?*const anyopaque,
        arena: Allocator,
        argv: []const []const u8,
        cwd: []const u8,
        output_limit: usize,
    ) CheckError!CheckOutput,

    fn runOk(
        self: CheckRunner,
        arena: Allocator,
        argv: []const []const u8,
        cwd: []const u8,
        output_limit: usize,
    ) CheckError!?[]const u8 {
        return switch (try self.run(self.context, arena, argv, cwd, output_limit)) {
            .exited => |res| if (res.code == 0) res.stdout else null,
            .failed => null,
        };
    }
};

/// Checks that stop at `limits`' deadline and its cancel flag, both of which
/// end them with `error.TimeoutExpired`. `limits` must outlive the runner.
fn boundedChecks(limits: *const Limits) CheckRunner {
    return .{ .context = limits, .run = runCheckBounded };
}

fn runCheckBounded(context: ?*const anyopaque, arena: Allocator, argv: []const []const u8, cwd: []const u8, output_limit: usize) CheckError!CheckOutput {
    const limits: *const Limits = @ptrCast(@alignCast(context.?));
    const io = io_mod.getIo();
    if (limits.deadline) |at| {
        if (at.compare(.lte, .now(io, at.clock))) return error.TimeoutExpired;
    }
    if (cancelRequested(limits.cancel)) return error.TimeoutExpired;
    var env = try environment(arena);
    var probe = limits.*;
    probe.max_stdout = output_limit;
    // N1008: a scheduled monitor's git command is planned on the input loop,
    // and its plan runs these bounded probes there.
    const known = input_loop_guard.beginKnownWait(.safe_git_check, &.{.process_spawn});
    defer known.end();
    const run = try runBoundedWithStderr(arena, argv, cwd, &env, null, null, probe);
    return switch (run.result) {
        .ok => |stdout| .{ .exited = .{ .code = 0, .stdout = stdout } },
        .failed => |failure| switch (failure) {
            .timeout, .cancelled => error.TimeoutExpired,
            .exited_nonzero => .{ .exited = .{ .code = run.exit_code.?, .stdout = run.stdout } },
            else => .failed,
        },
    };
}

const supports_local_git = builtin.target.os.tag != .wasi and builtin.target.os.tag != .freestanding;

/// `prepare` with `checks` running its git checks, so a caller can give them
/// a deadline. A check that returns `error.TimeoutExpired` ends it with no
/// decision, and git does not run; a timed-out version check is not cached.
fn prepareWith(arena: Allocator, cwd: []const u8, checks: CheckRunner) CheckError!Prepared {
    // WebAssembly/freestanding targets cannot spawn a local git binary, so
    // skip filter discovery and the subprocess probe graph at compile time
    // (`fx-term.wasm` stays under its size ceiling and returns `.git_missing`).
    if (comptime !supports_local_git) {
        return refuse(.git_missing, cwd);
    }
    const filters = indexer.repoFilters(arena, cwd) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RepoConfigUnavailable => return refuse(.repo_config_unavailable, cwd),
    };
    const executable = trustedExecutable() orelse return refuse(.git_missing, cwd);
    switch (try versionCheck(arena, executable, checks)) {
        .supported => {},
        .too_old => return refuse(.git_too_old, cwd),
        .unknown => return refuse(.git_version_unknown, cwd),
    }
    const use_show_scope = try versionCheckAtLeast(arena, executable, scope_flag_minimum_minor, checks) == .supported;
    const dirs: RepoDirs = .{
        .worktree_root = filters.worktree_root,
        .git_dir = filters.git_dir,
        .common_dir = filters.common_dir,
    };
    // When `git_config.zig` stopped on a raw null byte, validate every declared
    // repository include with `--no-includes` before `rev-parse` or `--list`
    // can open a FIFO, device, or symlink (pinned by
    // "safe git prepare refuses non-regular, nested, cyclic, and tilde includes behind a null byte").
    if (filters.git_dir != null and filters.has_null_byte) {
        if (!try validateIncludeGraph(arena, executable, dirs, io_mod.getenv("HOME"), checks)) {
            return refuse(.repo_config_unavailable, cwd);
        }
    }
    var ready: Ready = .{ .executable = executable, .filter_names = &.{}, .git_dir = filters.git_dir };
    if (!try sameRepository(arena, ready, cwd, filters.git_dir, checks)) return refuse(.repository_mismatch, cwd);
    // Ask git itself for both hook names (all scopes) and repository filter
    // names (`local` and `worktree` scopes) for every repository so fx and git
    // never disagree on config parsing (including raw null bytes), while global
    // and system filters stay enabled.
    const config_names = switch (try collectConfigNames(arena, executable, cwd, dirs, use_show_scope, checks)) {
        .ok => |names| names,
        .refused => |reason| return refuse(reason, cwd),
    };
    if (filters.git_dir != null and !filters.has_null_byte and config_names.saw_include) {
        if (!try validateIncludeGraph(arena, executable, dirs, io_mod.getenv("HOME"), checks)) {
            return refuse(.repo_config_unavailable, cwd);
        }
    }
    ready.filter_names = config_names.filter_names;
    ready.hook_names = config_names.hook_names;
    ready.has_filter = try requiresReview(arena, executable, cwd, dirs, config_names, checks, &ready.linked_worktree);
    return .{ .ready = ready };
}

/// Fast path is only for a repository where plain git without any program gives
/// the same answer; when unsure, review.
fn requiresReview(arena: Allocator, executable: []const u8, cwd: []const u8, dirs: RepoDirs, cfg: anytype, checks: CheckRunner, linked: *bool) CheckError!bool {
    const git_dir = dirs.git_dir orelse return false;
    if (cfg.filter_names.len > 0 or cfg.review.object_format or cfg.review.core_worktree) return true;
    const dot_git = try std.Io.Dir.path.join(arena, &.{ dirs.worktree_root orelse return true, ".git" });
    const kind = (io_mod.statFile(std.Io.Dir.cwd(), dot_git, .{ .follow_symlinks = false }) catch return true).kind;
    const gd_r = trimTrailingSep(try realpathOrNull(arena, git_dir) orelse return true);
    const scan_dir = if (kind == .directory and (dirs.common_dir == null or std.mem.eql(u8, dirs.common_dir.?, git_dir))) gd_r else if (kind == .file) (try verifiedWorktreeCommon(arena, dirs.common_dir, dot_git, gd_r) orelse return true) else return true;
    linked.* = kind == .file;
    const head = if ((if (std.mem.cutPrefix(u8, trimTrailingSep(try realpathOrNull(arena, cwd) orelse return true), scan_dir)) |r| r.len == 0 or isPathSep(r[0]) else false) or try scanGitDir(arena, scan_dir, 16_384)) return true else if (try indexer.indexHasGitlink(arena, git_dir)) |h| (if (h) return true else CheckOutput{ .exited = .{ .code = 0, .stdout = "" } }) else checks.run(checks.context, arena, &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "rev-parse", "--verify", "--quiet", "HEAD" }, cwd, 128) catch |e| if (e == error.TimeoutExpired) return true else return e;
    var it = std.mem.splitScalar(u8, if (head != .exited or head.exited.code > 1) return true else if (head.exited.code == 1) "" else (checks.runOk(arena, &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "diff-index", "--cached", "--diff-filter=DT", "--raw", "-z", "HEAD" }, cwd, max_config_output) catch |e| if (e == error.TimeoutExpired) null else return e) orelse return true, 0);
    while (it.next()) |meta| if (std.mem.startsWith(u8, meta, ":160000 ") or (it.next() == null and meta.len > 0)) return true;
    if ((cfg.review.global_filters orelse return true).len == 0) return false;
    var argv: std.ArrayList([]const u8) = .fromOwnedSlice(try arena.dupe([]const u8, &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "ls-files", "-z", "--" }));
    for (cfg.review.global_filters.?) |name| try argv.append(arena, try fmt_rt.allocPrint(arena, ":(top,attr:filter={s})", .{name}));
    return if (checks.runOk(arena, argv.items, cwd, max_config_output) catch |e| if (e == error.TimeoutExpired) null else return e) |o| o.len > 0 else true;
}

fn verifiedWorktreeCommon(arena: Allocator, common_opt: ?[]const u8, dot_git: []const u8, gd_r: []const u8) Allocator.Error!?[]const u8 {
    const common_r = if (common_opt) |c| (if ((io_mod.statFile(std.Io.Dir.cwd(), c, .{ .follow_symlinks = false }) catch return null).kind == .directory) trimTrailingSep(try realpathOrNull(arena, c) orelse return null) else return null) else return null;
    if (std.mem.cutPrefix(u8, gd_r, common_r)) |r1| (if (std.mem.cutPrefix(u8, r1, "/worktrees/")) |r2| (if (r2.len == 0 or std.mem.findScalar(u8, r2, '/') != null) return null) else return null) else return null;
    const raw = try indexer.readRegularFile(arena, try std.Io.Dir.path.join(arena, &.{ gd_r, "gitdir" }), 4096);
    const back = if (raw == .content) std.mem.trimEnd(u8, raw.content, " \t\r\n") else return null;
    return if (back.len > 0 and std.mem.eql(u8, trimTrailingSep(try realpathOrNull(arena, try std.Io.Dir.path.resolveAlloc(arena, &.{ gd_r, back })) orelse return null), trimTrailingSep(try realpathOrNull(arena, dot_git) orelse return null))) common_r else null;
}

fn scanGitDir(arena: Allocator, dir_path: []const u8, max_entries: usize) Allocator.Error!bool {
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{ .iterate = true, .follow_symlinks = false }) catch return true;
    defer dir.close(io_mod.getIo());
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var i: usize = 0;
    while (walker.next(io_mod.getIo()) catch return true) |e| : (i += 1) if (i == max_entries or std.ascii.eqlIgnoreCase(e.path, "objects/info/alternates") or (e.kind != .directory and e.kind != .file and !(e.kind == .unix_domain_socket and (std.mem.eql(u8, e.path, "fsmonitor--daemon.ipc") or (e.path.len > 32 and std.mem.startsWith(u8, e.path, "worktrees/") and std.mem.endsWith(u8, e.path, "/fsmonitor--daemon.ipc") and std.mem.findScalar(u8, e.path[10 .. e.path.len - 22], '/') == null))))) return true;
    return false;
}

fn refuse(reason: Refusal, cwd: []const u8) Prepared {
    debug_trace.logf("core", "safe git refused reason={s} cwd={s}", .{ @tagName(reason), cwd });
    return .{ .refused = reason };
}

/// The refusal for a check that `limits` ended: `cancelled` once its flag is
/// set, else `timed_out`.
fn stoppedBy(limits: Limits) Refusal {
    if (limits.cancel) |flag| if (flag.load(.acquire)) return .cancelled;
    return .timed_out;
}

/// Appends the trusted executable, the global options and `-c` overrides that
/// turn off repository programs, then `subcommand` with its own safety flags.
/// Callers append the remaining arguments. Formatted overrides are allocated
/// with `arena`; the other strings are static or borrowed from `ready`.
pub fn appendCommand(
    arena: Allocator,
    argv: *std.ArrayList([]const u8),
    ready: Ready,
    subcommand: Subcommand,
) Allocator.Error!void {
    try appendPrelude(arena, argv, ready);
    try argv.appendSlice(arena, switch (subcommand) {
        .status => &.{ "status", "--ignore-submodules=all" },
        .diff => &.{ "diff", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all" },
        .log => &.{ "log", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all" },
        .branch => &.{"branch"},
        .rev_parse => &.{"rev-parse"},
    });
}

/// A repository's `format.pretty` can ask `git log` to check signatures, which starts the signature program its config
/// names, so the log keeps git's own format and every signature program is `false`.
const prelude_args_src = [_][]const u8{
    "--no-pager",
    "--no-optional-locks",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "log.showSignature=false",
    "-c",
    "format.pretty=medium",
    "-c",
    "gpg.program=false",
    "-c",
    "gpg.openpgp.program=false",
    "-c",
    "gpg.ssh.program=false",
    "-c",
    "gpg.x509.program=false",
};
const prelude_args = packed_words.pack(prelude_args_src);

const filter_programs_src = [_][]const u8{ "clean", "smudge", "process" };
const filter_programs = packed_words.pack(filter_programs_src);

const inherited_env_keys_src = [_][]const u8{
    "HOME",
    "XDG_CONFIG_HOME",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_SYSTEM",
    "GIT_CONFIG_NOSYSTEM",
};
const inherited_env_keys = packed_words.pack(inherited_env_keys_src);

const trusted_executables_src = [_][]const u8{
    "/usr/bin/git",
    "/bin/git",
    "/usr/local/bin/git",
    "/opt/homebrew/bin/git",
    "/opt/local/bin/git",
    "/run/current-system/sw/bin/git",
};
const trusted_executables = packed_words.pack(trusted_executables_src);

fn appendPackedArgs(arena: Allocator, argv: *std.ArrayList([]const u8), args: []const u8) Allocator.Error!void {
    var iter: packed_words.Iter = .{ .bytes = args };
    while (iter.next()) |arg| try argv.append(arena, arg);
}

fn appendPrelude(arena: Allocator, argv: *std.ArrayList([]const u8), ready: Ready) Allocator.Error!void {
    try argv.append(arena, ready.executable);
    try appendPackedArgs(arena, argv, &prelude_args);
    for (ready.filter_names) |name| {
        var prog_iter: packed_words.Iter = .{ .bytes = &filter_programs };
        while (prog_iter.next()) |program| {
            try argv.append(arena, "-c");
            try argv.append(arena, try fmt_rt.allocPrint(arena, "filter.{s}.{s}=", .{ name, program }));
        }
        try argv.append(arena, "-c");
        try argv.append(arena, try fmt_rt.allocPrint(arena, "filter.{s}.required=false", .{name}));
    }
    try appendHooksOff(arena, argv, ready.hook_names);
}

/// `appendPrelude` for fx's own capture reads, which never fetch: a
/// repository whose config names a promisor remote cannot make them start a
/// transport. git before 2.45 ignores `GIT_NO_LAZY_FETCH` (`blockLazyFetch`),
/// and `protocol.allow=never` makes any fetch fail before it starts one.
fn appendCapturePrelude(arena: Allocator, argv: *std.ArrayList([]const u8), ready: Ready) Allocator.Error!void {
    try appendPrelude(arena, argv, ready);
    try argv.appendSlice(arena, &.{ "-c", "protocol.allow=never" });
}

/// Turns off fetching in `base`: no lazy fetch of an object a partial clone
/// lacks, and no transport at all, which the repository's config cannot allow
/// again (`protocol.<name>.allow` does not override `GIT_ALLOW_PROTOCOL`).
/// git before 2.45 ignores `GIT_NO_LAZY_FETCH`; an empty allow list still
/// stops the transport before it starts a program or a connection.
fn blockLazyFetch(base: *std.process.Environ.Map) Allocator.Error!void {
    try base.put("GIT_NO_LAZY_FETCH", "1");
    try base.put("GIT_ALLOW_PROTOCOL", "");
}

/// The child environment for every safe git call: a fixed PATH and locale, no
/// prompts, pagers, optional locks, or fetches, and only the variables that
/// locate the user's own git config. Nothing else from fx's environment, such
/// as `GIT_DIR` or `GIT_CONFIG_PARAMETERS`, reaches git. A fetch would start a
/// transport the repository's config names, so no safe git command fetches:
/// in a partial clone, a read that needs an object the clone lacks fails with
/// git's own error, and every other read works as before.
pub fn environment(alloc: Allocator) Allocator.Error!std.process.Environ.Map {
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    try map.put("PATH", "/usr/bin:/bin");
    try map.put("LC_ALL", "C");
    try map.put("LANG", "C");
    try map.put("GIT_OPTIONAL_LOCKS", "0");
    try map.put("GIT_TERMINAL_PROMPT", "0");
    try map.put("GIT_PAGER", "cat");
    try map.put("PAGER", "cat");
    try blockLazyFetch(&map);
    var key_iter: packed_words.Iter = .{ .bytes = &inherited_env_keys };
    while (key_iter.next()) |key| {
        if (io_mod.getenv(key)) |value| try map.put(key, value);
    }
    return map;
}

/// The first git found at a fixed system location. git from PATH is never
/// used, because PATH can include directories a repository controls.
fn trustedExecutable() ?[]const u8 {
    var iter: packed_words.Iter = .{ .bytes = &trusted_executables };
    while (iter.next()) |candidate| {
        const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), candidate, .{ .follow_symlinks = true }) catch continue;
        if (stat.kind == .file) return candidate;
    }
    return null;
}

const VersionCheck = enum { supported, too_old, unknown };

var version_lock: std.Io.Mutex = .init;
var cached_version: ?struct { executable: []const u8, output: [64]u8, len: usize } = null;

/// Runs `git --version` once per executable and process. A failed probe is not
/// cached, so a transient spawn failure does not disable git for the session.
fn versionCheck(arena: Allocator, executable: []const u8, checks: CheckRunner) CheckError!VersionCheck {
    return versionCheckAtLeast(arena, executable, minimum_minor, checks);
}

/// `versionCheck` against `min_minor`. The cache keeps git's own output, so
/// routes with different minimums share one probe.
fn versionCheckAtLeast(arena: Allocator, executable: []const u8, min_minor: u32, checks: CheckRunner) CheckError!VersionCheck {
    const io = io_mod.getIo();
    version_lock.lockUncancelable(io);
    defer version_lock.unlock(io);
    if (cached_version) |*cached| {
        if (std.mem.eql(u8, cached.executable, executable)) return classifyVersionAtLeast(cached.output[0..cached.len], min_minor);
    }
    const output = try checks.runOk(arena, &.{ executable, "--version" }, "/", max_probe_output) orelse return .unknown;
    var entry: @TypeOf(cached_version.?) = .{ .executable = executable, .output = undefined, .len = @min(output.len, 64) };
    @memcpy(entry.output[0..entry.len], output[0..entry.len]);
    cached_version = entry;
    return classifyVersionAtLeast(output, min_minor);
}

fn classifyVersionAtLeast(output: []const u8, min_minor: u32) VersionCheck {
    const prefix = "git version ";
    if (!std.mem.startsWith(u8, output, prefix)) return .unknown;
    var parts = std.mem.splitScalar(u8, output[prefix.len..], '.');
    const major = leadingNumber(parts.next() orelse "") orelse return .unknown;
    const minor = leadingNumber(parts.next() orelse "") orelse return .unknown;
    if (major != minimum_major) return if (major > minimum_major) .supported else .too_old;
    return if (minor >= min_minor) .supported else .too_old;
}

fn leadingNumber(text: []const u8) ?u32 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseUnsigned(u32, text[0..end], 10) catch null;
}

/// Confirms git resolves the repository whose config fx read. git accepts a
/// git directory used as the workspace, and fx's discovery does not, so
/// without this check git could run with config fx never read. `rev-parse`
/// reads config but runs none of the programs above.
fn sameRepository(arena: Allocator, ready: Ready, cwd: []const u8, expected: ?[]const u8, checks: CheckRunner) CheckError!bool {
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(arena, &argv, ready, .rev_parse);
    try argv.append(arena, "--absolute-git-dir");
    const output = try checks.runOk(arena, argv.items, cwd, max_probe_output);
    const expected_dir = expected orelse return output == null;
    const reported = std.mem.trimEnd(u8, output orelse return false, "\r\n");
    const expected_real = io_mod.realpathAlloc(arena, expected_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const reported_real = io_mod.realpathAlloc(arena, reported) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return std.mem.eql(u8, expected_real, reported_real);
}

// Workspace capture route. Captures write objects only into an fx-owned bare
// store whose config fx created; the user's repository config is never read
// there. `GIT_DIR`, the capture index and the work tree are set explicitly, so
// git does not discover the user's `.git`. Every command is typed: there is no
// pass-through of arbitrary arguments. Global and system config stay trusted,
// so a worktree `.gitattributes` can still select a filter they define.

/// Bounds for one capture git command. `deadline`, when set, replaces
/// `timeout_ms`, so a whole capture can share one budget.
pub const Limits = struct {
    timeout_ms: i64 = 2000,
    deadline: ?std.Io.Clock.Timestamp = null,
    max_stdout: usize = 64 * 1024 * 1024,
    /// A flag that ends the run as `cancelled` once set: git does not start,
    /// or a running git's process group is ended within `cancel_poll_ms`.
    /// It works apart from `std.Io` cancellation, whose request is spent by
    /// the first cancelation point that sees it, so a helper that swallowed
    /// it cannot leave git running to its deadline.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// How often a running git with a `Limits.cancel` flag looks at it.
const cancel_poll_ms: i64 = 20;

fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    const flag = cancel orelse return false;
    return flag.load(.acquire);
}

/// Re-arms a `std.Io` cancel request that `err` consumed, so the next
/// cancelation point still sees it. Call once for each `error.Canceled` a
/// helper swallows instead of returning.
fn keepCancel(io: std.Io, err: anyerror) void {
    if (err == error.Canceled) io.recancel();
}

const max_capture_stderr: usize = 1024 * 1024;

pub const Failure = enum {
    spawn_failed,
    input_failed,
    read_failed,
    timeout,
    cancelled,
    output_too_large,
    exited_nonzero,
    terminated,
    /// git exited 0 but dropped a path it would not record.
    path_rejected,
    /// Config defines a hook for the store that fx cannot turn off, or the store's hooks could not be listed.
    hooks_refused,
};

pub const Outcome = union(enum) {
    /// Standard output, owned by the arena.
    ok: []const u8,
    failed: Failure,
};

/// The trusted git, checked without reading any repository. Distinct from
/// `Ready` so a store handle cannot reach a route that must blank the
/// repository's own filters.
pub const StoreReady = struct {
    /// Static path from `trustedExecutable`.
    executable: []const u8,
    /// Names of hooks that global or system config defines with
    /// `hook.<name>.command`; each store command turns them off.
    hook_names: []const []const u8 = &.{},
    /// The store whose own hooks `hook_names` already holds (`scopeStore`).
    /// A command for exactly this store skips listing them again; a command
    /// for any other store lists its own.
    scope: ?StoreScope = null,

    fn scopedTo(self: StoreReady, store: Store) bool {
        const scope = self.scope orelse return false;
        return std.mem.eql(u8, scope.git_dir, store.git_dir) and
            std.mem.eql(u8, scope.index_file, store.index_file) and
            std.mem.eql(u8, scope.work_tree, store.work_tree);
    }
};

/// The paths that set a store command's config context.
const StoreScope = struct {
    git_dir: []const u8,
    index_file: []const u8,
    work_tree: []const u8,
};

/// Most bytes a `git config --name-only --list` reply may have.
const max_config_output: usize = 1 << 20;
/// Matches git's `MAX_INCLUDE_DEPTH` (`config.c`) and `git_config.zig`.
const max_include_depth: usize = 10;
/// Maximum distinct repository config and include paths inspected per `prepare`.
const max_include_files: usize = 64;
/// Largest regular config or include file validated before passing `--file` to git.
const max_include_file_bytes: u64 = max_config_output;
const include_path_regexp = "^(include|includeif\\..*)\\.path$";

const ExtractedName = union(enum) {
    none,
    name: []const u8,
    unsupported,
};

fn containsString(list: []const []const u8, item: []const u8) bool {
    for (list) |seen| {
        if (std.mem.eql(u8, seen, item)) return true;
    }
    return false;
}

fn appendUnique(arena: Allocator, list: *std.ArrayList([]const u8), item: []const u8) Allocator.Error!void {
    if (containsString(list.items, item)) return;
    try list.append(arena, item);
}

fn extractHookName(key: []const u8) ExtractedName {
    if (!std.ascii.startsWithIgnoreCase(key, "hook.") or !std.ascii.endsWithIgnoreCase(key, ".command")) return .none;
    // `hook.command` (a `[hook]` section) and `hook..command` (`[hook ""]`)
    // both define a hook whose name is empty, which git still runs.
    const name = if (key.len < "hook.".len + ".command".len) "" else key["hook.".len .. key.len - ".command".len];
    if (hasUnsafeOverrideByte(name)) return .unsupported;
    return .{ .name = name };
}

fn extractFilterName(key: []const u8) ExtractedName {
    if (!std.ascii.startsWithIgnoreCase(key, "filter.")) return .none;
    for ([_][]const u8{ ".clean", ".smudge", ".process" }) |suffix| {
        if (!std.ascii.endsWithIgnoreCase(key, suffix)) continue;
        // Bare `filter.clean` (`[filter]` without subsection) does not run in
        // git; `filter..clean` (`[filter ""]` or `[filter ".clean\x00"]`) does
        // and yields `""`.
        if (key.len < "filter.".len + suffix.len) return .none;
        const name = key["filter.".len .. key.len - suffix.len];
        if (hasUnsafeOverrideByte(name)) return .unsupported;
        return .{ .name = name };
    }
    return .none;
}

/// Tracks `core.worktree`, `extensions.objectformat`, and (outside repo scopes)
/// up to 8 unique pathspec-safe filter names (Git rejects `.` and other
/// punctuation in `:(attr:filter=<value>)`); sets `cfg.filters` to null on any
/// `.unsupported`, unsafe, or 9th unique name so the caller fails safe.
fn recordConfigKey(arena: Allocator, key: []const u8, is_repo: bool, cfg: anytype) Allocator.Error!void {
    if (std.ascii.eqlIgnoreCase(key, "core.worktree")) cfg.core_worktree = true else if (std.ascii.eqlIgnoreCase(key, "extensions.objectformat")) cfg.object_format = true;
    const list = if (is_repo) return else if (cfg.filters) |*l| l else return;
    const ext = extractFilterName(key);
    const name = if (ext == .none) return else if (ext == .name) ext.name else "";
    var safe = name.len > 0 and (containsString(list.items, name) or list.items.len < 8);
    for (name) |c| safe = safe and (std.ascii.isAlphanumeric(c) or c == '_' or c == '-');
    if (safe) try appendUnique(arena, list, name) else cfg.filters = null;
}

/// Hook names that config defines with `hook.<name>.command`, read from
/// `git config -z --name-only --list` output, each once; `unsupported` when
/// a name holds `=`, which `-c` cannot turn off.
const HookNames = union(enum) { names: []const []const u8, unsupported };

fn parseHookNames(arena: Allocator, listing: []const u8) Allocator.Error!HookNames {
    var names: std.ArrayList([]const u8) = .empty;
    var keys = std.mem.splitScalar(u8, listing, 0);
    while (keys.next()) |key| {
        switch (extractHookName(key)) {
            .none => {},
            .unsupported => return .unsupported,
            .name => |name| try appendUnique(arena, &names, name),
        }
    }
    return .{ .names = names.items };
}

const RepoDirs = struct {
    worktree_root: ?[]const u8 = null,
    git_dir: ?[]const u8 = null,
    common_dir: ?[]const u8 = null,
};

const RegularFileStatus = enum { regular, missing, unsafe };

fn statRegularNoFollow(path: []const u8) RegularFileStatus {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .unsafe,
    };
    return if (stat.kind == .file) .regular else .unsafe;
}

const RealpathStatus = union(enum) {
    ok: []const u8,
    missing,
    failed,
};

fn realpathStatus(arena: Allocator, path: []const u8) Allocator.Error!RealpathStatus {
    const resolved = io_mod.realpathAlloc(arena, path) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.NotDir => .missing,
        else => .failed,
    };
    return .{ .ok = resolved };
}

fn realpathOrNull(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    return switch (try realpathStatus(arena, path)) {
        .ok => |resolved| resolved,
        .missing, .failed => null,
    };
}

const IncludeFileStatus = union(enum) {
    /// Canonical path of the verified regular file.
    regular: []const u8,
    missing,
    unsafe,
};

fn isPathSep(c: u8) bool {
    return c == '/';
}

fn trimTrailingSep(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and isPathSep(path[end - 1])) end -= 1;
    return path[0..end];
}

const SeenOrigin = struct {
    origin: []const u8,
    is_main_config: bool,
};

const OriginChecker = struct {
    dirs: RepoDirs,
    /// Canonicalized repository anchors; every component whose canonical parent
    /// is at or beneath one of these is checked with `NOFOLLOW`.
    anchors: [5][]const u8 = undefined,
    anchor_len: usize = 0,
    anchors_ok: bool = true,
    worktree_root_real: ?[]const u8 = null,
    git_dir_real: ?[]const u8 = null,
    common_config_real: ?[]const u8 = null,
    seen: std.ArrayList(SeenOrigin) = .empty,

    fn init(arena: Allocator, dirs: RepoDirs) Allocator.Error!OriginChecker {
        var self: OriginChecker = .{ .dirs = dirs };
        if (dirs.worktree_root) |dir| {
            if (try realpathOrNull(arena, dir)) |real| {
                self.worktree_root_real = trimTrailingSep(real);
                self.addAnchor(real);
            } else self.anchors_ok = false;
        }
        if (dirs.git_dir) |dir| {
            if (try realpathOrNull(arena, dir)) |real| {
                self.git_dir_real = trimTrailingSep(real);
                self.addAnchor(real);
            } else self.anchors_ok = false;
        }
        if (dirs.common_dir) |dir| {
            if (try realpathOrNull(arena, dir)) |real| {
                self.addAnchor(real);
            } else self.anchors_ok = false;
        }
        // When `git_dir` or `common_dir` is a `.git` directory (for example, the
        // main repository of a linked worktree), anchor its parent repository
        // root as well without widening to arbitrary parents like `/tmp`.
        for ([_]?[]const u8{ dirs.git_dir, dirs.common_dir }) |maybe_dir| {
            const dir = maybe_dir orelse continue;
            if (!std.mem.eql(u8, std.Io.Dir.path.basename(trimTrailingSep(dir)), ".git")) continue;
            const parent = std.Io.Dir.path.dirname(trimTrailingSep(dir)) orelse continue;
            if (try realpathOrNull(arena, parent)) |real| self.addAnchor(real);
        }
        if (dirs.common_dir orelse dirs.git_dir) |common| {
            const cfg = try std.Io.Dir.path.join(arena, &.{ common, "config" });
            self.common_config_real = try realpathOrNull(arena, cfg);
        }
        return self;
    }

    fn addAnchor(self: *OriginChecker, path: []const u8) void {
        const trimmed = trimTrailingSep(path);
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "/")) return;
        for (self.anchors[0..self.anchor_len]) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) return;
        }
        if (self.anchor_len < self.anchors.len) {
            self.anchors[self.anchor_len] = trimmed;
            self.anchor_len += 1;
        }
    }

    fn isAtOrUnderAnyAnchor(self: *const OriginChecker, canonical_dir: []const u8) bool {
        for (self.anchors[0..self.anchor_len]) |anchor| {
            if (!std.mem.startsWith(u8, canonical_dir, anchor)) continue;
            if (canonical_dir.len == anchor.len or isPathSep(canonical_dir[anchor.len])) return true;
        }
        return false;
    }

    /// Confirms `origin` is a `file:` regular file by walking it component by
    /// component without lexically collapsing `..`. Returns null when invalid
    /// or unreadable; otherwise whether the resolved file matches
    /// `common_dir/config`.
    fn verify(self: *OriginChecker, arena: Allocator, origin: []const u8) Allocator.Error!?bool {
        for (self.seen.items) |entry| {
            if (std.mem.eql(u8, entry.origin, origin)) return entry.is_main_config;
        }
        if (!std.mem.startsWith(u8, origin, "file:")) return null;
        const cur_real = switch (try self.verifyPath(arena, origin["file:".len..], null)) {
            .regular => |real| real,
            .missing, .unsafe => return null,
        };
        const is_main_config = if (self.common_config_real) |common_real|
            std.mem.eql(u8, cur_real, common_real)
        else
            false;
        try self.seen.append(arena, .{ .origin = origin, .is_main_config = is_main_config });
        return is_main_config;
    }

    /// Confirms an absolute repository config or include path is either missing
    /// or a bounded regular file, without opening it. Rejects symlinks (live or
    /// broken), FIFOs, devices, sockets, directories, descriptor-backed `/dev/fd`
    /// paths, and files exceeding `max_include_file_bytes`.
    fn verifyInclude(self: *const OriginChecker, arena: Allocator, resolved_path: []const u8) Allocator.Error!IncludeFileStatus {
        if (!std.Io.Dir.path.isAbsolute(resolved_path)) return .unsafe;
        return self.verifyPath(arena, resolved_path, max_include_file_bytes);
    }

    /// Walks `raw` component by component without lexically collapsing `..`.
    /// Tracks the canonical parent via `realpath` so OS-level aliases above the
    /// repository (such as `/tmp` -> `/private/tmp`) resolve while every
    /// component at or beneath a canonical repository anchor — plus the final
    /// component itself — is verified with `NOFOLLOW`.
    fn verifyPath(self: *const OriginChecker, arena: Allocator, raw: []const u8, max_bytes: ?u64) Allocator.Error!IncludeFileStatus {
        if (!self.anchors_ok) return .unsafe;
        if (self.dirs.git_dir != null and self.anchor_len == 0) return .unsafe;
        if (raw.len == 0 or isPathSep(raw[raw.len - 1]) or std.mem.findScalar(u8, raw, 0) != null) return .unsafe;

        var cur_real: []const u8 = undefined;
        var rel_slice: []const u8 = undefined;
        if (std.Io.Dir.path.isAbsolute(raw)) {
            const designator = std.Io.Dir.path.diskDesignator(raw);
            cur_real = if (designator.len > 0)
                try fmt_rt.allocPrint(arena, "{s}{c}", .{ designator, std.Io.Dir.path.sep })
            else
                "/";
            rel_slice = raw[designator.len..];
        } else {
            const base = self.dirs.worktree_root orelse
                (if (self.dirs.git_dir) |gd| std.Io.Dir.path.dirname(gd) else null) orelse
                return .unsafe;
            cur_real = try realpathOrNull(arena, base) orelse return .unsafe;
            rel_slice = raw;
        }

        const seps = "/";
        var components: std.ArrayList([]const u8) = .empty;
        var last_non_empty: []const u8 = "";
        var iter = std.mem.splitAny(u8, rel_slice, seps);
        while (iter.next()) |comp| {
            if (comp.len == 0) continue;
            last_non_empty = comp;
            if (std.mem.eql(u8, comp, ".")) continue;
            try components.append(arena, comp);
        }
        if (components.items.len == 0 or
            std.mem.eql(u8, last_non_empty, ".") or
            std.mem.eql(u8, last_non_empty, "..")) return .unsafe;

        for (components.items, 0..) |comp, idx| {
            const is_final = idx + 1 == components.items.len;
            if (std.mem.eql(u8, comp, "..")) {
                cur_real = std.Io.Dir.path.dirname(cur_real) orelse cur_real;
                continue;
            }
            const next = try std.Io.Dir.path.join(arena, &.{ cur_real, comp });
            // On macOS `fdescfs`, `lstat("/dev/fd/0")` reports `.file` when
            // stdin is redirected from a regular file, even though each process
            // sees its own descriptor table; refuse `/dev/fd` traversal outright.
            if (builtin.target.os.tag != .windows and
                (std.mem.eql(u8, cur_real, "/dev/fd") or std.mem.eql(u8, next, "/dev/fd")))
            {
                return .unsafe;
            }
            if (is_final or self.isAtOrUnderAnyAnchor(cur_real)) {
                const stat = io_mod.statFile(std.Io.Dir.cwd(), next, .{ .follow_symlinks = false }) catch |err| return switch (err) {
                    error.FileNotFound, error.NotDir => .missing,
                    else => .unsafe,
                };
                if (stat.kind == .sym_link) {
                    // Allow traversing the repository's own `.git` symlink when
                    // `layout.discover` and `sameRepository` already accepted it
                    // (e.g. `capture_store` classifies it as `foreign_git_dir`);
                    // files and includes inside the target still require `NOFOLLOW`.
                    const is_root_git_link = !is_final and
                        std.mem.eql(u8, comp, ".git") and
                        self.worktree_root_real != null and
                        self.git_dir_real != null and
                        std.mem.eql(u8, cur_real, self.worktree_root_real.?);
                    if (!is_root_git_link) return .unsafe;
                    const resolved = try realpathOrNull(arena, next) orelse return .unsafe;
                    if (!std.mem.eql(u8, trimTrailingSep(resolved), self.git_dir_real.?)) return .unsafe;
                    const target_stat = io_mod.statFile(std.Io.Dir.cwd(), resolved, .{ .follow_symlinks = false }) catch return .unsafe;
                    if (target_stat.kind != .directory) return .unsafe;
                    cur_real = resolved;
                    continue;
                }
                if (is_final) {
                    if (stat.kind != .file) return .unsafe;
                    if (max_bytes) |limit| if (stat.size > limit) return .unsafe;
                } else if (stat.kind != .directory) {
                    return .unsafe;
                }
                cur_real = try realpathOrNull(arena, next) orelse return .unsafe;
            } else {
                cur_real = switch (try realpathStatus(arena, next)) {
                    .ok => |resolved| resolved,
                    .missing => return .missing,
                    .failed => return .unsafe,
                };
            }
        }
        return .{ .regular = cur_real };
    }
};

fn isIncludePathKey(key: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(key, "include.path")) return true;
    return std.ascii.startsWithIgnoreCase(key, "includeif.") and
        std.ascii.endsWithIgnoreCase(key, ".path") and
        key.len >= "includeif.".len + ".path".len;
}

/// Concatenates `dir` and `rel` without lexically collapsing `..`, so symlinks
/// in `dir` (such as a repository's own `.git` symlink) resolve before `..`,
/// matching POSIX and git.
fn joinWithoutCollapsing(arena: Allocator, dir: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    if (dir.len > 0 and isPathSep(dir[dir.len - 1])) {
        return fmt_rt.allocPrint(arena, "{s}{s}", .{ dir, rel });
    }
    return fmt_rt.allocPrint(arena, "{s}{c}{s}", .{ dir, std.Io.Dir.path.sep, rel });
}

/// Resolves an `include.path` or `includeIf.*.path` value per git-config rules:
/// `~/` expands against `home` (failing closed when unset, empty, or relative),
/// other `~...` forms fail closed, absolute paths stay unchanged, and relative
/// paths resolve against the directory of `declaring_file`.
fn resolveIncludePath(arena: Allocator, value: []const u8, declaring_file: []const u8, home: ?[]const u8) Allocator.Error!?[]const u8 {
    if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return null;
    if (value[0] == '~') {
        if (!std.mem.startsWith(u8, value, "~/")) return null;
        const home_dir = home orelse return null;
        if (home_dir.len == 0 or !std.Io.Dir.path.isAbsolute(home_dir)) return null;
        const suffix = value["~/".len..];
        if (suffix.len == 0) return null;
        return try joinWithoutCollapsing(arena, home_dir, suffix);
    }
    if (std.Io.Dir.path.isAbsolute(value)) return value;
    const dir = std.Io.Dir.path.dirname(declaring_file) orelse return null;
    return try joinWithoutCollapsing(arena, dir, value);
}

const IncludeQueueItem = struct {
    /// Raw path as git sees it, used as the base for relative includes.
    raw_path: []const u8,
    depth: usize,
};

/// Validates `common_dir/config`, `git_dir/config.worktree`, and every file
/// reachable through `include.path` or `includeIf.*.path` (including unmatched
/// conditions and empty files) using `git config --file --no-includes` so git
/// never opens an unvalidated target. Fails closed (`false`) on any non-regular
/// existing target, unresolvable path, parse error, malformed output, or depth
/// / file-count overflow.
fn validateIncludeGraph(
    arena: Allocator,
    executable: []const u8,
    dirs: RepoDirs,
    home: ?[]const u8,
    checks: CheckRunner,
) CheckError!bool {
    const git_dir = dirs.git_dir orelse return true;
    const common_dir = dirs.common_dir orelse git_dir;
    const origins = try OriginChecker.init(arena, dirs);
    var visited_real: std.ArrayList([]const u8) = .empty;
    var seen_missing: std.ArrayList([]const u8) = .empty;
    var queue: std.ArrayList(IncludeQueueItem) = .empty;
    var files_inspected: usize = 0;

    const roots = [_][]const u8{
        try std.Io.Dir.path.join(arena, &.{ common_dir, "config" }),
        try std.Io.Dir.path.join(arena, &.{ git_dir, "config.worktree" }),
    };
    for (roots) |root_path| {
        switch (try origins.verifyInclude(arena, root_path)) {
            .missing => continue,
            .unsafe => return false,
            .regular => |real| {
                if (containsString(visited_real.items, real)) continue;
                if (files_inspected >= max_include_files) return false;
                files_inspected += 1;
                try visited_real.append(arena, real);
                try queue.append(arena, .{ .raw_path = root_path, .depth = 0 });
            },
        }
    }

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const item = queue.items[head];
        const output = try checks.run(
            checks.context,
            arena,
            &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "--file", item.raw_path, "--no-includes", "-z", "--get-regexp", include_path_regexp },
            "/",
            max_config_output,
        );
        const stdout = switch (output) {
            .failed => return false,
            .exited => |res| switch (res.code) {
                0 => blk: {
                    if (res.stdout.len == 0 or res.stdout[res.stdout.len - 1] != 0) return false;
                    break :blk res.stdout[0 .. res.stdout.len - 1];
                },
                1 => {
                    if (res.stdout.len != 0) return false;
                    continue;
                },
                else => return false,
            },
        };
        var entries = std.mem.splitScalar(u8, stdout, 0);
        while (entries.next()) |entry| {
            const nl = std.mem.findScalar(u8, entry, '\n') orelse return false;
            if (!isIncludePathKey(entry[0..nl])) return false;
            const value = entry[nl + 1 ..];
            const resolved = try resolveIncludePath(arena, value, item.raw_path, home) orelse return false;
            if (containsString(seen_missing.items, resolved)) {
                if (item.depth >= max_include_depth) return false;
                continue;
            }
            switch (try origins.verifyInclude(arena, resolved)) {
                .unsafe => return false,
                .missing => {
                    if (item.depth >= max_include_depth) return false;
                    if (files_inspected >= max_include_files) return false;
                    files_inspected += 1;
                    try seen_missing.append(arena, resolved);
                },
                .regular => |real| {
                    if (containsString(visited_real.items, real)) continue;
                    if (item.depth >= max_include_depth) return false;
                    if (files_inspected >= max_include_files) return false;
                    files_inspected += 1;
                    try visited_real.append(arena, real);
                    try queue.append(arena, .{ .raw_path = resolved, .depth = item.depth + 1 });
                },
            }
        }
    }
    return true;
}

fn isKnownConfigScope(scope: []const u8) bool {
    // Include `"unknown"` because Apple Git prints it for its vendor-level
    // `share/git-core/gitconfig` file when `GIT_CONFIG_NOSYSTEM` is unset.
    for ([_][]const u8{ "system", "global", "local", "worktree", "command", "submodule", "unknown" }) |known| {
        if (std.mem.eql(u8, scope, known)) return true;
    }
    return false;
}

const OriginKeyResult = union(enum) {
    ok: bool,
    refused: Refusal,
};

fn parseOriginKeyListing(
    arena: Allocator,
    listing: []const u8,
    origins: *OriginChecker,
    filter_names: *std.ArrayList([]const u8),
    saw_include: *bool,
) Allocator.Error!OriginKeyResult {
    if (listing.len == 0) return .{ .ok = false };
    if (listing[listing.len - 1] != 0) return .{ .refused = .repo_config_unavailable };
    var saw_worktree_config = false;
    var iter = std.mem.splitScalar(u8, listing[0 .. listing.len - 1], 0);
    while (iter.next()) |origin| {
        const key = iter.next() orelse return .{ .refused = .repo_config_unavailable };
        const is_main_config = try origins.verify(arena, origin) orelse return .{ .refused = .repo_config_unavailable };
        if (is_main_config and std.ascii.eqlIgnoreCase(key, "extensions.worktreeconfig")) {
            saw_worktree_config = true;
        }
        if (isIncludePathKey(key)) saw_include.* = true;
        switch (extractFilterName(key)) {
            .none => {},
            .unsupported => return .{ .refused = .unsupported_filter_name },
            .name => |name| try appendUnique(arena, filter_names, name),
        }
    }
    return .{ .ok = saw_worktree_config };
}

const ConfigNames = union(enum) {
    ok: struct {
        filter_names: []const []const u8,
        hook_names: []const []const u8,
        saw_include: bool = false,
        /// Global/system filter names (up to 8 unique pathspec-safe names, or
        /// null on unsafe/excess) plus `core.worktree` and `extensions.objectformat`.
        review: struct { global_filters: ?[]const []const u8 = &.{}, core_worktree: bool = false, object_format: bool = false } = .{},
    },
    refused: Refusal,
};

fn collectConfigNames(
    arena: Allocator,
    executable: []const u8,
    cwd: []const u8,
    dirs: RepoDirs,
    use_show_scope: bool,
    checks: CheckRunner,
) CheckError!ConfigNames {
    var filter_names: std.ArrayList([]const u8) = .empty;
    var hook_names: std.ArrayList([]const u8) = .empty;
    var saw_include = false;
    var cfg: struct { filters: ?std.ArrayList([]const u8) = .empty, core_worktree: bool = false, object_format: bool = false } = .{};
    var origins = try OriginChecker.init(arena, dirs);

    if (use_show_scope) {
        const listing = try checks.runOk(
            arena,
            &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "-z", "--show-scope", "--show-origin", "--name-only", "--list" },
            cwd,
            max_config_output,
        ) orelse return .{ .refused = .hook_config_unavailable };
        if (listing.len == 0) return .{ .ok = .{ .filter_names = &.{}, .hook_names = &.{} } };
        if (listing[listing.len - 1] != 0) return .{ .refused = .hook_config_unavailable };
        var iter = std.mem.splitScalar(u8, listing[0 .. listing.len - 1], 0);
        while (iter.next()) |scope| {
            const origin = iter.next() orelse return .{ .refused = .hook_config_unavailable };
            const key = iter.next() orelse return .{ .refused = .hook_config_unavailable };
            if (!isKnownConfigScope(scope)) return .{ .refused = .hook_config_unavailable };
            switch (extractHookName(key)) {
                .none => {},
                .unsupported => return .{ .refused = .unsupported_hook_name },
                .name => |name| try appendUnique(arena, &hook_names, name),
            }
            if (std.mem.eql(u8, scope, "local") or std.mem.eql(u8, scope, "worktree")) {
                if (dirs.git_dir == null) return .{ .refused = .repository_mismatch };
                if (try origins.verify(arena, origin) == null) return .{ .refused = .repo_config_unavailable };
                if (isIncludePathKey(key)) saw_include = true;
                switch (extractFilterName(key)) {
                    .none => {},
                    .unsupported => return .{ .refused = .unsupported_filter_name },
                    .name => |name| try appendUnique(arena, &filter_names, name),
                }
                try recordConfigKey(arena, key, true, &cfg);
            } else try recordConfigKey(arena, key, false, &cfg);
        }
        return .{ .ok = .{ .filter_names = filter_names.items, .hook_names = hook_names.items, .saw_include = saw_include, .review = .{ .global_filters = if (cfg.filters) |g| g.items else null, .core_worktree = cfg.core_worktree, .object_format = cfg.object_format } } };
    }

    // Git 2.25.x lacks `--show-scope`: query all hooks first, then `--local`
    // (and `--worktree` only when `extensions.worktreeConfig` is `true` and
    // `config.worktree` exists as a regular file, avoiding exit 128).
    const all_listing = try checks.runOk(
        arena,
        &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "-z", "--name-only", "--list" },
        cwd,
        max_config_output,
    ) orelse return .{ .refused = .hook_config_unavailable };
    if (all_listing.len > 0 and all_listing[all_listing.len - 1] != 0) return .{ .refused = .hook_config_unavailable };
    var all_it = std.mem.splitScalar(u8, all_listing, 0);
    while (all_it.next()) |key| try recordConfigKey(arena, key, false, &cfg);
    const parsed_hooks = switch (try parseHookNames(arena, all_listing)) {
        .names => |names| names,
        .unsupported => return .{ .refused = .unsupported_hook_name },
    };

    const git_dir = dirs.git_dir orelse return .{ .ok = .{ .filter_names = &.{}, .hook_names = parsed_hooks, .review = .{ .global_filters = if (cfg.filters) |g| g.items else null, .core_worktree = cfg.core_worktree, .object_format = cfg.object_format } } };
    const common_dir = dirs.common_dir orelse git_dir;
    const local_config = try std.Io.Dir.path.join(arena, &.{ common_dir, "config" });
    switch (statRegularNoFollow(local_config)) {
        .missing => return .{ .ok = .{ .filter_names = &.{}, .hook_names = parsed_hooks, .review = .{ .global_filters = if (cfg.filters) |g| g.items else null, .core_worktree = cfg.core_worktree, .object_format = cfg.object_format } } },
        .unsafe => return .{ .refused = .repo_config_unavailable },
        .regular => {},
    }
    const local_listing = try checks.runOk(
        arena,
        &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "--local", "--includes", "-z", "--show-origin", "--name-only", "--list" },
        cwd,
        max_config_output,
    ) orelse return .{ .refused = .repo_config_unavailable };
    const saw_worktree_config = switch (try parseOriginKeyListing(arena, local_listing, &origins, &filter_names, &saw_include)) {
        .ok => |saw| saw,
        .refused => |reason| return .{ .refused = reason },
    };
    if (saw_worktree_config) {
        // Git's `read_repository_format` ignores includes for `extensions.*`,
        // so omit `--includes` when reading `extensions.worktreeConfig`.
        const raw_bool = try checks.runOk(
            arena,
            &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "--local", "--bool", "--get", "extensions.worktreeConfig" },
            cwd,
            max_probe_output,
        ) orelse return .{ .refused = .repo_config_unavailable };
        const trimmed = std.mem.trim(u8, raw_bool, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "true")) {
            const wt_config = try std.Io.Dir.path.join(arena, &.{ git_dir, "config.worktree" });
            switch (statRegularNoFollow(wt_config)) {
                .missing => {},
                .unsafe => return .{ .refused = .repo_config_unavailable },
                .regular => {
                    const wt_listing = try checks.runOk(
                        arena,
                        &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "--worktree", "--includes", "-z", "--show-origin", "--name-only", "--list" },
                        cwd,
                        max_config_output,
                    ) orelse return .{ .refused = .repo_config_unavailable };
                    switch (try parseOriginKeyListing(arena, wt_listing, &origins, &filter_names, &saw_include)) {
                        .ok => {},
                        .refused => |reason| return .{ .refused = reason },
                    }
                },
            }
        } else if (!std.mem.eql(u8, trimmed, "false")) {
            return .{ .refused = .repo_config_unavailable };
        }
    }
    return .{ .ok = .{ .filter_names = filter_names.items, .hook_names = parsed_hooks, .saw_include = saw_include, .review = .{ .global_filters = if (cfg.filters) |g| g.items else null, .core_worktree = cfg.core_worktree, .object_format = cfg.object_format } } };
}

/// Appends `-c hook.<name>.enabled=false` for each of `names`.
fn appendHooksOff(arena: Allocator, argv: *std.ArrayList([]const u8), names: []const []const u8) Allocator.Error!void {
    for (names) |name| {
        try argv.append(arena, "-c");
        try argv.append(arena, try fmt_rt.allocPrint(arena, "hook.{s}.enabled=false", .{name}));
    }
}

const StoreHooks = union(enum) { names: []const []const u8, failed: Failure };

/// The hooks config defines for `store`, listed in the store's own context
/// (`base` already names its GIT_DIR, index and worktree), so a global
/// `includeIf "gitdir:"` that applies to the store applies here too; joined
/// with `ready.hook_names`.
fn storeHookNames(arena: Allocator, ready: StoreReady, store: Store, base: *std.process.Environ.Map, limits: Limits) Allocator.Error!StoreHooks {
    const argv = [_][]const u8{ ready.executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "-z", "--name-only", "--list" };
    const listing = switch (try runBounded(arena, &argv, store.work_tree, base, null, null, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return .{ .failed = switch (failure) {
            .timeout, .cancelled => failure,
            else => .hooks_refused,
        } },
    };
    const found = switch (try parseHookNames(arena, listing)) {
        .names => |names| names,
        .unsupported => return .{ .failed = .hooks_refused },
    };
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, ready.hook_names);
    for (found) |name| {
        for (names.items) |seen| {
            if (std.mem.eql(u8, seen, name)) break;
        } else try names.append(arena, name);
    }
    return .{ .names = names.items };
}

const PreparedStore = union(enum) {
    ready: StoreReady,
    refused: Refusal,
};

pub const ObjectFormat = enum { sha1, sha256 };

/// Content conversion settings copied from the user's repository, so the
/// store records the same tree the user's git would. Null leaves global
/// config in charge.
const Conversions = struct {
    file_mode: ?bool = null,
    symlinks: ?bool = null,
    autocrlf: ?enum { true, false, input } = null,
    eol: ?enum { lf, crlf, native } = null,
};

/// Absolute paths for one capture. `scratch_dir` must exist and be private.
pub const Store = struct {
    git_dir: []const u8,
    index_file: []const u8,
    work_tree: []const u8,
    scratch_dir: []const u8,
    conversions: Conversions = .{},
};

/// The kind of an index entry, as git writes it in octal.
const EntryMode = enum {
    file,
    executable,
    symlink,
    gitlink,

    fn text(mode: EntryMode) []const u8 {
        return switch (mode) {
            .file => "100644",
            .executable => "100755",
            .symlink => "120000",
            .gitlink => "160000",
        };
    }

    fn parse(octal: []const u8) ?EntryMode {
        for ([_]EntryMode{ .file, .executable, .symlink, .gitlink }) |mode| {
            if (std.mem.eql(u8, octal, mode.text())) return mode;
        }
        return null;
    }
};

pub const IndexEntry = struct {
    mode: EntryMode,
    oid: []const u8,
    path: []const u8,
};

/// One entry of `ls-files -z --stage -v`, as the capture reads it.
pub const StagedEntry = struct {
    path: []const u8,
    mode: EntryMode,
    oid: []const u8,
    assume_unchanged: bool,
    skip_worktree: bool,
};

/// Parses `ls-files -z --stage -v`: `<tag> <mode> <oid> <stage>\t<path>`.
/// Unmerged paths appear once per stage and collapse to one entry. Entries
/// borrow `listing`; the list belongs to `arena`.
pub fn parseStageListing(arena: Allocator, listing: []const u8) error{ OutOfMemory, Malformed }![]const StagedEntry {
    var entries: std.ArrayList(StagedEntry) = .empty;
    var records = std.mem.splitScalar(u8, listing, 0);
    while (records.next()) |record| {
        if (record.len == 0) continue;
        const tab = std.mem.findScalar(u8, record, '\t') orelse return error.Malformed;
        var fields = std.mem.splitScalar(u8, record[0..tab], ' ');
        const tag = fields.next() orelse return error.Malformed;
        const mode_text = fields.next() orelse return error.Malformed;
        const oid = fields.next() orelse return error.Malformed;
        _ = fields.next() orelse return error.Malformed;
        if (tag.len != 1 or fields.next() != null) return error.Malformed;
        const path = record[tab + 1 ..];
        if (path.len == 0) return error.Malformed;
        if (entries.items.len > 0 and std.mem.eql(u8, entries.items[entries.items.len - 1].path, path)) continue;
        try entries.append(arena, .{
            .path = path,
            .mode = EntryMode.parse(mode_text) orelse return error.Malformed,
            .oid = oid,
            .assume_unchanged = std.ascii.isLower(tag[0]),
            .skip_worktree = std.ascii.toUpper(tag[0]) == 'S',
        });
    }
    return entries.items;
}

pub const StoreCommand = union(enum) {
    /// Loads a tree into the capture index; null empties it.
    read_tree: ?[]const u8,
    /// Adds, refreshes or removes these worktree paths in the capture index.
    /// A path still on disk is kept: `--remove` only drops missing files.
    add_remove: []const []const u8,
    /// Drops these paths from the capture index even when they exist on disk,
    /// such as an untracked file that became ignored.
    force_remove: []const []const u8,
    /// Clears one flag in the capture index only. git applies just the first
    /// of `--no-assume-unchanged` and `--no-skip-worktree` to each path, so
    /// each flag is its own command.
    clear_flag: struct { flag: enum { assume_unchanged, skip_worktree }, paths: []const []const u8 },
    /// Sets entries to the given mode and object without reading the worktree.
    index_info: []const IndexEntry,
    write_tree,
    commit_tree: struct { tree: []const u8, parent: ?[]const u8, message: []const u8, unix_seconds: i64 },
    /// Compare-and-swap; a null `old` requires that the ref does not exist.
    update_ref: struct { ref: []const u8, new: []const u8, old: ?[]const u8 },
    /// `ls-files -z --stage -v` of the capture index: the same format as
    /// `Listing.tracked`, so inherited flags show.
    list_index,
    /// The object a capture ref names, or empty output when it does not exist.
    resolve_ref: []const u8,
    /// Every object `tree` reaches that no tree of the `except` commits
    /// reaches, one ID per line, `tree` included.
    list_objects: struct { tree: []const u8, except: []const []const u8 },
    /// Writes these objects into one new pack in the store, read from the
    /// store or its alternates, so the store holds each one itself. At least
    /// one object: git writes an empty pack for none.
    pack_objects: []const []const u8,
    /// Every capture ref, one `<ref> <object> <unix seconds>` line each; the
    /// time is the newest capture's.
    list_refs,
    /// Deletes a capture ref only while it still names `old`, so a capture
    /// that just moved it keeps it.
    delete_ref: struct { ref: []const u8, old: []const u8 },
    /// Packs every object the refs reach into one pack, the ones the store
    /// reads through its alternates included, drops every other pack, and
    /// prunes unreachable loose objects modified before `locked_unix`, the
    /// second the caller took every capture lock of the store: `repack -a -d`
    /// and then `prune --expire=@<locked_unix - 1>`. Not `git gc`, whose
    /// repack always passes `-l` and so drops the copies of objects the
    /// alternates also hold, which captures keep so they never depend on the
    /// user's objects. Capture commits link only to earlier captures, so no
    /// user history comes in. Objects a capture writes at or after
    /// `locked_unix`, even while a prune its killed caller left is still
    /// running, are never deleted. Unreachable objects from before go at once.
    gc_locked: struct { locked_unix: i64 },
    /// Packs every object of the store into one new pack, reachable or not,
    /// with the ones refs reach through the alternates, then drops the old
    /// packs and the loose objects: `repack -a -d -k` without `-l`. Deletes
    /// no object the new pack lacks and prunes nothing. Captures keep the
    /// objects they wrote loose, and with `-l` or `--unpacked` git leaves an
    /// object some alternate pack also holds out of the store's pack, so
    /// whether its loose file survived would depend on git's version.
    repack,
};

pub const Listing = enum {
    /// `ls-files -z --stage -v`: lowercase tags mark assume-unchanged, `S`
    /// marks skip-worktree.
    tracked,
    untracked,
};

pub const StoreError = Allocator.Error || error{InvalidArgument};

const capture_ref_prefix = "refs/fx/sessions/";
const capture_identity_name = "fx capture";
const capture_identity_email = "capture@fx.invalid";
/// Whether git runs in its own process group fx can signal. WASI and
/// freestanding builds, such as the libfx WebAssembly core, have no processes.
const has_process_groups = switch (builtin.target.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};
/// The capture route's PATH: the system directories plus the fixed places
/// `trustedExecutable` already trusts for git itself. A filter that global or
/// system config names by bare command, such as Homebrew's `git-lfs`, then
/// resolves; the store's own config names none.
const capture_path = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin:/opt/local/bin:/run/current-system/sw/bin";

var input_counter: std.atomic.Value(u32) = .init(0);

pub fn prepareStore(arena: Allocator, limits: Limits) Allocator.Error!PreparedStore {
    var base = try environment(arena);
    return prepareStoreWith(arena, limits, &base);
}

fn prepareStoreWith(arena: Allocator, limits: Limits, base: *std.process.Environ.Map) Allocator.Error!PreparedStore {
    try blockLazyFetch(base);
    const executable = trustedExecutable() orelse return .{ .refused = refuse(.git_missing, "store").refused };
    const version = versionCheckAtLeast(arena, executable, store_minimum_minor, boundedChecks(&limits)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TimeoutExpired => return .{ .refused = refuse(stoppedBy(limits), "store").refused },
    };
    switch (version) {
        .supported => {},
        .too_old => return .{ .refused = refuse(.git_too_old, "store").refused },
        .unknown => return .{ .refused = refuse(.git_version_unknown, "store").refused },
    }
    // git 2.54 lets config define hooks of its own, which
    // `core.hooksPath=/dev/null` does not turn off, so list them here and turn
    // each one off in every store command.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ executable, "--no-pager", "-c", "core.fsmonitor=false", "config", "-z", "--name-only", "--list" });
    const hook_names: []const []const u8 = switch (try runBounded(arena, argv.items, "/", base, null, null, limits)) {
        .ok => |stdout| switch (try parseHookNames(arena, stdout)) {
            .names => |names| names,
            .unsupported => return .{ .refused = refuse(.unsupported_hook_name, "store").refused },
        },
        .failed => |failure| switch (failure) {
            .timeout => return .{ .refused = refuse(.timed_out, "store").refused },
            .cancelled => return .{ .refused = refuse(.cancelled, "store").refused },
            else => return .{ .refused = refuse(.hook_config_unavailable, "store").refused },
        },
    };
    return .{ .ready = .{ .executable = executable, .hook_names = hook_names } };
}

/// Creates the bare store without templates, so it has no hooks, in the
/// object format of the repository whose objects it borrows.
pub fn initStore(arena: Allocator, ready: StoreReady, git_dir: []const u8, format: ObjectFormat, limits: Limits) StoreError!Outcome {
    var base = try environment(arena);
    return initStoreWith(arena, ready, git_dir, format, limits, &base);
}

fn initStoreWith(
    arena: Allocator,
    ready: StoreReady,
    git_dir: []const u8,
    format: ObjectFormat,
    limits: Limits,
    base: *std.process.Environ.Map,
) StoreError!Outcome {
    try blockLazyFetch(base);
    if (!std.Io.Dir.path.isAbsolute(git_dir)) return error.InvalidArgument;
    var argv: std.ArrayList([]const u8) = .empty;
    try appendStorePrelude(arena, &argv, ready, .{});
    try argv.appendSlice(arena, &.{ "init", "-q", "--bare", "--template=", switch (format) {
        .sha1 => "--object-format=sha1",
        .sha256 => "--object-format=sha256",
    }, git_dir });
    return runBounded(arena, argv.items, "/", base, null, null, limits);
}

/// Runs one typed command against the capture store. Memory belongs to
/// `arena`.
pub fn runStore(arena: Allocator, ready: StoreReady, store: Store, command: StoreCommand, limits: Limits) StoreError!Outcome {
    var base = try environment(arena);
    return runStoreWith(arena, ready, store, command, limits, &base, capture_path);
}

const ScopedStore = union(enum) { ready: StoreReady, failed: Failure };

/// `ready` with the hooks config defines for `store` listed once, in the
/// store's own context, so a run of commands against that one store, such
/// as one capture's, need not list them before each command. The listing is
/// a snapshot: config written after it is not seen until the next one, so a
/// scoped handle is meant for one short run and is not kept between them.
/// Memory belongs to `arena`.
pub fn scopeStore(arena: Allocator, ready: StoreReady, store: Store, limits: Limits) StoreError!ScopedStore {
    var base = try environment(arena);
    return scopeStoreWith(arena, ready, store, limits, &base, capture_path);
}

fn scopeStoreWith(arena: Allocator, ready: StoreReady, store: Store, limits: Limits, base: *std.process.Environ.Map, route_path: []const u8) StoreError!ScopedStore {
    try putStoreEnvironment(base, store, route_path);
    var scoped = ready;
    scoped.hook_names = switch (try storeHookNames(arena, ready, store, base, limits)) {
        .names => |names| names,
        .failed => |failure| return .{ .failed = failure },
    };
    scoped.scope = .{ .git_dir = store.git_dir, .index_file = store.index_file, .work_tree = store.work_tree };
    return .{ .ready = scoped };
}

/// Points `base` at `store` the way every store command runs: its git dir,
/// capture index and worktree, the capture identity, and the fixed PATH.
fn putStoreEnvironment(base: *std.process.Environ.Map, store: Store, route_path: []const u8) StoreError!void {
    try blockLazyFetch(base);
    for ([_][]const u8{ store.git_dir, store.index_file, store.work_tree, store.scratch_dir }) |dir| {
        if (!std.Io.Dir.path.isAbsolute(dir)) return error.InvalidArgument;
    }
    if (comptime builtin.target.os.tag != .windows) try base.put("PATH", route_path);
    try base.put("GIT_DIR", store.git_dir);
    try base.put("GIT_INDEX_FILE", store.index_file);
    try base.put("GIT_WORK_TREE", store.work_tree);
    try base.put("GIT_AUTHOR_NAME", capture_identity_name);
    try base.put("GIT_AUTHOR_EMAIL", capture_identity_email);
    try base.put("GIT_COMMITTER_NAME", capture_identity_name);
    try base.put("GIT_COMMITTER_EMAIL", capture_identity_email);
}

fn runStoreWith(
    arena: Allocator,
    ready: StoreReady,
    store: Store,
    command: StoreCommand,
    limits: Limits,
    base: *std.process.Environ.Map,
    route_path: []const u8,
) StoreError!Outcome {
    try putStoreEnvironment(base, store, route_path);
    var argv: std.ArrayList([]const u8) = .empty;
    var input: std.ArrayList(u8) = .empty;
    var has_input = false;
    var reads_paths = false;
    switch (command) {
        .read_tree => |tree| {
            try argv.append(arena, "read-tree");
            if (tree) |oid| {
                try validateOid(oid);
                try argv.append(arena, oid);
            } else try argv.append(arena, "--empty");
        },
        .add_remove, .force_remove, .clear_flag => {
            const paths = switch (command) {
                .add_remove, .force_remove => |value| value,
                .clear_flag => |value| value.paths,
                else => unreachable,
            };
            try argv.appendSlice(arena, switch (command) {
                .add_remove => &.{ "update-index", "--add", "--remove", "-z", "--stdin" },
                .force_remove => &.{ "update-index", "--force-remove", "-z", "--stdin" },
                .clear_flag => |value| switch (value.flag) {
                    .assume_unchanged => &.{ "update-index", "--no-assume-unchanged", "-z", "--stdin" },
                    .skip_worktree => &.{ "update-index", "--no-skip-worktree", "-z", "--stdin" },
                },
                else => unreachable,
            });
            for (paths) |path| {
                if (!repo_path.isValid(path)) return error.InvalidArgument;
                try input.appendSlice(arena, path);
                try input.append(arena, 0);
            }
            has_input = true;
            reads_paths = true;
        },
        .index_info => |entries| {
            try argv.appendSlice(arena, &.{ "update-index", "-z", "--index-info" });
            for (entries) |entry| {
                try validateOid(entry.oid);
                if (!repo_path.isValid(entry.path)) return error.InvalidArgument;
                try fmt_rt.appendPrint(&input, arena, "{s} {s}\t{s}\x00", .{ entry.mode.text(), entry.oid, entry.path });
            }
            has_input = true;
            reads_paths = true;
        },
        .write_tree => try argv.append(arena, "write-tree"),
        .commit_tree => |commit| {
            try validateOid(commit.tree);
            if (commit.message.len == 0 or std.mem.findScalar(u8, commit.message, 0) != null) return error.InvalidArgument;
            try argv.appendSlice(arena, &.{ "commit-tree", commit.tree });
            if (commit.parent) |parent| {
                try validateOid(parent);
                try argv.appendSlice(arena, &.{ "-p", parent });
            }
            // The `@` form: git rejects a bare small number as an ambiguous date.
            const date = try fmt_rt.allocPrint(arena, "@{d} +0000", .{commit.unix_seconds});
            try base.put("GIT_AUTHOR_DATE", date);
            try base.put("GIT_COMMITTER_DATE", date);
            try input.appendSlice(arena, commit.message);
            has_input = true;
        },
        .update_ref => |update| {
            try validateRef(update.ref);
            try validateOid(update.new);
            const old = update.old orelse zeroOid(update.new.len);
            try validateOid(old);
            if (old.len != update.new.len) return error.InvalidArgument;
            try argv.appendSlice(arena, &.{ "update-ref", "--no-deref", update.ref, update.new, old });
        },
        .list_index => try argv.appendSlice(arena, &.{ "ls-files", "-z", "--stage", "-v" }),
        .resolve_ref => |ref| {
            try validateRef(ref);
            // `for-each-ref` prints nothing for a missing ref and still exits 0.
            try argv.appendSlice(arena, &.{ "for-each-ref", "--format=%(objectname)", ref });
        },
        .list_objects => |list| {
            try validateOid(list.tree);
            try argv.appendSlice(arena, &.{ "rev-list", "--objects", "--no-object-names", "--stdin" });
            // A negative commit is never walked when the positive tip is a
            // tree, so its tree is named instead. Each one is a `^` line:
            // `--stdin` takes `--not` only since git 2.42, and the store
            // route supports git back to 2.29.
            try fmt_rt.appendPrint(&input, arena, "{s}\n", .{list.tree});
            for (list.except) |commit| {
                try validateOid(commit);
                try fmt_rt.appendPrint(&input, arena, "^{s}^{{tree}}\n", .{commit});
            }
            has_input = true;
        },
        .pack_objects => |objects| {
            if (objects.len == 0) return error.InvalidArgument;
            // No `--local`, so objects the alternates hold are copied too.
            // `--window=0` skips the delta search: deltas whose base is in
            // the pack are still reused, the rest are written whole.
            try argv.appendSlice(arena, &.{ "pack-objects", "-q", "--window=0", try std.Io.Dir.path.join(arena, &.{ store.git_dir, "objects", "pack", "pack" }) });
            for (objects) |oid| {
                try validateOid(oid);
                try fmt_rt.appendPrint(&input, arena, "{s}\n", .{oid});
            }
            has_input = true;
        },
        .list_refs => try argv.appendSlice(arena, &.{ "for-each-ref", "--format=%(refname) %(objectname) %(committerdate:unix)", capture_ref_prefix }),
        .delete_ref => |delete| {
            try validateRef(delete.ref);
            try validateOid(delete.old);
            try argv.appendSlice(arena, &.{ "update-ref", "--no-deref", "-d", delete.ref, delete.old });
        },
        // No `-l`; `-n` skips the server info a bare store never serves, and
        // no bitmap is written. The prune follows below.
        .gc_locked => try argv.appendSlice(arena, &.{ "repack", "-a", "-d", "-q", "-n", "--no-write-bitmap-index" }),
        // `-k` packs unreachable objects too, loose ones included.
        .repack => try argv.appendSlice(arena, &.{ "repack", "-a", "-d", "-k", "-q", "-n", "--no-write-bitmap-index" }),
    }
    // Config can define hooks for this store alone, such as through a global
    // `includeIf "gitdir:"`, so they are listed in the store's own context,
    // unless `scopeStore` already listed them there for this store.
    var store_ready = ready;
    if (!ready.scopedTo(store)) store_ready.hook_names = switch (try storeHookNames(arena, ready, store, base, limits)) {
        .names => |names| names,
        .failed => |failure| return .{ .failed = failure },
    };
    var full_argv: std.ArrayList([]const u8) = .empty;
    try appendStorePrelude(arena, &full_argv, store_ready, store.conversions);
    try full_argv.appendSlice(arena, argv.items);
    const outcome = try runBoundedWithStderr(arena, full_argv.items, store.work_tree, base, if (has_input) input.items else null, store.scratch_dir, limits);
    // `update-index` reports a path it refuses (an HFS or NTFS spelling of
    // `.git`, for example) and still exits 0. A capture missing an admitted
    // path must not look complete.
    if (reads_paths and outcome.result == .ok and std.mem.find(u8, outcome.stderr, "Ignoring path") != null) {
        debug_trace.logf("core", "capture git rejected a path command={s} stderr={s}", .{
            @tagName(command),
            outcome.stderr[0..@min(outcome.stderr.len, 512)],
        });
        return .{ .failed = .path_rejected };
    }
    // `repack -a -d` keeps unreachable loose objects; the prune deletes them,
    // and the temporary files of a pack a killed git left, up to its expiry.
    const prune_expire: ?[]const u8 = switch (command) {
        // git prunes an object whose modification second is at or before
        // the expiry, so the second before the locks keeps every later one.
        .gc_locked => |gc| try fmt_rt.allocPrint(arena, "--expire=@{d}", .{gc.locked_unix - 1}),
        else => null,
    };
    if (prune_expire != null and outcome.result == .ok) {
        argv.clearRetainingCapacity();
        try appendStorePrelude(arena, &argv, ready, store.conversions);
        try argv.appendSlice(arena, &.{ "prune", prune_expire.? });
        return (try runBoundedWithStderr(arena, argv.items, store.work_tree, base, null, store.scratch_dir, limits)).result;
    }
    return outcome.result;
}

/// Lists the whole user's repository containing `cwd` with the same prelude
/// as the agent's read-only git, as the fallback when the native indexer
/// refuses a format. Paths are relative to the worktree root. `ready` must
/// come from `prepare` for this `cwd`. git neither enters nor lists
/// `skip_folder`, a worktree-relative folder, when one is given.
pub fn listRepository(arena: Allocator, ready: Ready, cwd: []const u8, listing: Listing, skip_folder: ?[]const u8, limits: Limits) Allocator.Error!Outcome {
    var base = try environment(arena);
    return listRepositoryWith(arena, ready, cwd, listing, skip_folder, limits, &base);
}

fn listRepositoryWith(
    arena: Allocator,
    ready: Ready,
    cwd: []const u8,
    listing: Listing,
    skip_folder: ?[]const u8,
    limits: Limits,
    base: *std.process.Environ.Map,
) Allocator.Error!Outcome {
    try blockLazyFetch(base);
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &argv, ready);
    try argv.appendSlice(arena, switch (listing) {
        .tracked => &.{ "ls-files", "-z", "--full-name", "--stage", "-v", "--", ":/" },
        .untracked => &.{ "ls-files", "-z", "--full-name", "--others", "--exclude-standard", "--", ":/" },
    });
    if (skip_folder) |folder| try argv.append(arena, try fmt_rt.allocPrint(arena, ":(top,literal,exclude){s}", .{folder}));
    return runBounded(arena, argv.items, cwd, base, null, null, limits);
}

/// What a capture needs to know about the user's repository, read through
/// the agent's read-only prelude: git reads config as data and runs nothing.
pub const RepositoryFacts = struct {
    /// Absolute paths as git resolves them from the directory it ran in.
    work_tree: []const u8,
    git_dir: []const u8,
    common_dir: []const u8,
    /// HEAD's commit, or null in an unborn repository.
    head: ?[]const u8,
    object_format: ObjectFormat,
    sparse_index: bool,
    split_index: bool,
    /// The repository's own conversion settings, so the store records the
    /// same tree; null where the repository leaves the setting unset.
    conversions: Conversions,
    /// Path comparisons git makes without case, or on precomposed Unicode.
    ignore_case: bool = false,
    precompose_unicode: bool = false,
};

/// Why `repositoryFacts` could not read the repository.
const FactsFailure = enum {
    /// git could not start.
    spawn_failed,
    /// A git run passed its deadline.
    timeout,
    /// The caller's task was cancelled during a git run.
    cancelled,
    /// `rev-parse` could not report the repository's paths and format.
    paths_unreadable,
    /// git answered, but not in the shape fx asked for.
    unexpected_output,
    /// HEAD names a broken ref or something other than a commit.
    head_unreadable,
    /// `config --list` failed.
    config_unreadable,
};

const FactsResult = union(enum) {
    ok: RepositoryFacts,
    failed: FactsFailure,
};

/// Reads `RepositoryFacts` for the repository at `cwd`, or why git could not.
/// `ready` must come from `prepare` for this `cwd`.
pub fn repositoryFacts(arena: Allocator, ready: Ready, cwd: []const u8, limits: Limits) Allocator.Error!FactsResult {
    var base = try environment(arena);
    return repositoryFactsWith(arena, ready, cwd, limits, &base);
}

/// The most path bytes one `pathsInTree` run puts on git's command line, well
/// under every system's argument limit (macOS allows 1 MiB for arguments and
/// environment together).
const max_tree_query_bytes: usize = 64 * 1024;

/// Which of `paths` the tree of commit `head` holds, read with `ls-tree`
/// through the read-only route, in batches that keep each command line under
/// `max_tree_query_bytes`; null when git could not answer. Paths match
/// literally, never as patterns. Memory belongs to `arena`.
pub fn pathsInTree(arena: Allocator, ready: Ready, cwd: []const u8, head: []const u8, paths: []const []const u8, limits: Limits) Allocator.Error!?[]const []const u8 {
    if (paths.len == 0) return &.{};
    var base = try environment(arena);
    try blockLazyFetch(&base);
    var found: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < paths.len) {
        var argv: std.ArrayList([]const u8) = .empty;
        try appendCapturePrelude(arena, &argv, ready);
        try argv.appendSlice(arena, &.{ "--literal-pathspecs", "ls-tree", "-r", "-z", "--name-only", "--full-tree", head, "--" });
        var bytes: usize = 0;
        while (start < paths.len) {
            const path = paths[start];
            const next = bytes + path.len + 1;
            if (bytes > 0 and next > max_tree_query_bytes) break;
            try argv.append(arena, path);
            bytes = next;
            start += 1;
        }
        const listing = switch (try runBounded(arena, argv.items, cwd, &base, null, null, limits)) {
            .ok => |stdout| stdout,
            .failed => return null,
        };
        var names = std.mem.splitScalar(u8, listing, 0);
        while (names.next()) |name| if (name.len > 0) try found.append(arena, name);
    }
    return found.items;
}

/// The failure kinds every git run shares; `otherwise` names the step that
/// failed for the rest.
fn factsFailure(failure: Failure, otherwise: FactsFailure) FactsResult {
    return .{ .failed = switch (failure) {
        .spawn_failed => .spawn_failed,
        .timeout => .timeout,
        .cancelled => .cancelled,
        .input_failed, .read_failed, .output_too_large, .exited_nonzero, .terminated, .path_rejected, .hooks_refused => otherwise,
    } };
}

fn repositoryFactsWith(arena: Allocator, ready: Ready, cwd: []const u8, limits: Limits, base: *std.process.Environ.Map) Allocator.Error!FactsResult {
    try blockLazyFetch(base);
    const unexpected: FactsResult = .{ .failed = .unexpected_output };
    // One line per option, in order. `--git-common-dir` may be relative to
    // `cwd`; the other two are absolute.
    var paths_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &paths_argv, ready);
    try paths_argv.append(arena, "rev-parse");
    try paths_argv.appendSlice(arena, &.{ "--show-object-format", "--show-toplevel", "--absolute-git-dir", "--git-common-dir" });
    const paths_output = switch (try runBounded(arena, paths_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return factsFailure(failure, .paths_unreadable),
    };
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, paths_output, "\n"), '\n');
    const format_output = lines.next() orelse return unexpected;
    const work_tree = lines.next() orelse return unexpected;
    const git_dir = lines.next() orelse return unexpected;
    const common_raw = lines.next() orelse return unexpected;
    if (lines.next() != null or !std.Io.Dir.path.isAbsolute(work_tree) or !std.Io.Dir.path.isAbsolute(git_dir)) return unexpected;
    const common_dir = if (std.Io.Dir.path.isAbsolute(common_raw)) common_raw else try std.Io.Dir.path.resolve(arena, &.{ cwd, common_raw });
    const object_format: ObjectFormat = if (std.mem.eql(u8, format_output, "sha1"))
        .sha1
    else if (std.mem.eql(u8, format_output, "sha256"))
        .sha256
    else
        return unexpected;

    // `--verify -q` exits 1 with no output in an unborn repository, but also
    // when HEAD names a broken ref or an object that is not a commit, so a
    // failure counts as unborn only after `headIsUnborn` confirms it.
    var head_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &head_argv, ready);
    try head_argv.append(arena, "rev-parse");
    try head_argv.appendSlice(arena, &.{ "--verify", "-q", "HEAD^{commit}" });
    const head: ?[]const u8 = switch (try runBounded(arena, head_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
        .failed => |failure| if (failure != .exited_nonzero)
            return factsFailure(failure, .head_unreadable)
        else switch (try headIsUnborn(arena, ready, cwd, limits, base)) {
            .unborn => null,
            .born_or_broken => return .{ .failed = .head_unreadable },
            .failed => |check_failure| return factsFailure(check_failure, .head_unreadable),
        },
    };
    if (head) |oid| validateOid(oid) catch return unexpected;

    var config_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &config_argv, ready);
    try config_argv.appendSlice(arena, &.{ "config", "-z", "--list" });
    const config = switch (try runBounded(arena, config_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| stdout,
        .failed => |failure| return factsFailure(failure, .config_unreadable),
    };
    var facts: RepositoryFacts = .{
        .work_tree = work_tree,
        .git_dir = git_dir,
        .common_dir = common_dir,
        .head = head,
        .object_format = object_format,
        .sparse_index = false,
        .split_index = false,
        .conversions = .{},
    };
    // Later values win, as in git. `--list` reports keys in lowercase.
    var entries = std.mem.splitScalar(u8, config, 0);
    while (entries.next()) |entry| {
        const newline = std.mem.findScalar(u8, entry, '\n');
        const key = if (newline) |at| entry[0..at] else entry;
        // A key with no `=` has no value line; git reads it as true.
        const value: ?[]const u8 = if (newline) |at| entry[at + 1 ..] else null;
        if (std.mem.eql(u8, key, "index.sparse")) {
            facts.sparse_index = indexer.parseConfigBool(value) orelse facts.sparse_index;
        } else if (std.mem.eql(u8, key, "core.splitindex")) {
            facts.split_index = indexer.parseConfigBool(value) orelse facts.split_index;
        } else if (std.mem.eql(u8, key, "core.ignorecase")) {
            facts.ignore_case = indexer.parseConfigBool(value) orelse facts.ignore_case;
        } else if (std.mem.eql(u8, key, "core.precomposeunicode")) {
            facts.precompose_unicode = indexer.parseConfigBool(value) orelse facts.precompose_unicode;
        } else if (std.mem.eql(u8, key, "core.filemode")) {
            facts.conversions.file_mode = indexer.parseConfigBool(value) orelse facts.conversions.file_mode;
        } else if (std.mem.eql(u8, key, "core.symlinks")) {
            facts.conversions.symlinks = indexer.parseConfigBool(value) orelse facts.conversions.symlinks;
        } else if (std.mem.eql(u8, key, "core.autocrlf")) {
            if (value != null and std.ascii.eqlIgnoreCase(value.?, "input")) {
                facts.conversions.autocrlf = .input;
            } else if (indexer.parseConfigBool(value)) |enabled| {
                facts.conversions.autocrlf = if (enabled) .true else .false;
            }
        } else if (std.mem.eql(u8, key, "core.eol")) {
            const eol = value orelse continue;
            if (std.ascii.eqlIgnoreCase(eol, "lf")) facts.conversions.eol = .lf else if (std.ascii.eqlIgnoreCase(eol, "crlf")) facts.conversions.eol = .crlf else if (std.ascii.eqlIgnoreCase(eol, "native")) facts.conversions.eol = .native;
        }
    }
    return .{ .ok = facts };
}

/// Whether HEAD is a symbolic ref to a branch that does not exist yet, the
/// only state a capture records as unborn. A detached HEAD, a HEAD that names
/// something other than a branch, and a branch that exists but does not
/// resolve to a commit are all unreadable. `symbolic-ref` itself fails when
/// the branch file is corrupt, so the `rev-parse` below fails only for a
/// missing branch.
///
/// Only a git run that exits nonzero answers the question. Any other run
/// failure, such as a timeout or cancellation, is `failed`, so the caller
/// reports why git could not answer rather than an unreadable HEAD.
fn headIsUnborn(arena: Allocator, ready: Ready, cwd: []const u8, limits: Limits, base: *std.process.Environ.Map) Allocator.Error!HeadCheck {
    var symbolic_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &symbolic_argv, ready);
    try symbolic_argv.appendSlice(arena, &.{ "symbolic-ref", "-q", "HEAD" });
    const ref = switch (try runBounded(arena, symbolic_argv.items, cwd, base, null, null, limits)) {
        .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
        .failed => |failure| return if (failure == .exited_nonzero) .born_or_broken else .{ .failed = failure },
    };
    // The ref starts with `refs/`, so git cannot read it as an option.
    if (!std.mem.startsWith(u8, ref, "refs/heads/") or ref.len == "refs/heads/".len) return .born_or_broken;
    if (std.mem.findAny(u8, ref, "\n\r\x00") != null) return .born_or_broken;
    var verify_argv: std.ArrayList([]const u8) = .empty;
    try appendCapturePrelude(arena, &verify_argv, ready);
    try verify_argv.append(arena, "rev-parse");
    try verify_argv.appendSlice(arena, &.{ "--verify", "-q", ref });
    return switch (try runBounded(arena, verify_argv.items, cwd, base, null, null, limits)) {
        .ok => .born_or_broken,
        .failed => |failure| if (failure == .exited_nonzero) .unborn else .{ .failed = failure },
    };
}

const HeadCheck = union(enum) {
    unborn,
    born_or_broken,
    failed: Failure,
};

const store_prelude_args_src = [_][]const u8{
    "--no-pager",
    "--no-optional-locks",
    "--no-replace-objects",
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    // Store commands never fetch: git before 2.45 ignores GIT_NO_LAZY_FETCH,
    // and protocol.allow=never makes any fetch fail before it starts a
    // transport.
    "-c",
    "protocol.allow=never",
    "-c",
    "core.logAllRefUpdates=false",
    "-c",
    "core.splitIndex=false",
    "-c",
    "core.untrackedCache=false",
    "-c",
    "index.sparse=false",
    "-c",
    "gc.auto=0",
    "-c",
    "maintenance.auto=false",
    "-c",
    "commit.gpgSign=false",
    "-c",
    "log.showSignature=false",
};
const store_prelude_args = packed_words.pack(store_prelude_args_src);

fn appendStorePrelude(arena: Allocator, argv: *std.ArrayList([]const u8), ready: StoreReady, conversions: Conversions) Allocator.Error!void {
    try argv.append(arena, ready.executable);
    try appendPackedArgs(arena, argv, &store_prelude_args);
    try appendHooksOff(arena, argv, ready.hook_names);
    if (conversions.file_mode) |value| try argv.appendSlice(arena, &.{ "-c", if (value) "core.fileMode=true" else "core.fileMode=false" });
    if (conversions.symlinks) |value| try argv.appendSlice(arena, &.{ "-c", if (value) "core.symlinks=true" else "core.symlinks=false" });
    if (conversions.autocrlf) |value| try argv.appendSlice(arena, &.{ "-c", switch (value) {
        .true => "core.autocrlf=true",
        .false => "core.autocrlf=false",
        .input => "core.autocrlf=input",
    } });
    if (conversions.eol) |value| try argv.appendSlice(arena, &.{ "-c", switch (value) {
        .lf => "core.eol=lf",
        .crlf => "core.eol=crlf",
        .native => "core.eol=native",
    } });
}

/// Whether `text` is an object ID of `format`: lowercase hex of its length.
pub fn isOid(text: []const u8, format: ObjectFormat) bool {
    const len: usize = switch (format) {
        .sha1 => 40,
        .sha256 => 64,
    };
    if (text.len != len) return false;
    for (text) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn validateOid(oid: []const u8) error{InvalidArgument}!void {
    if (!isOid(oid, .sha1) and !isOid(oid, .sha256)) return error.InvalidArgument;
}

/// `refs/fx/sessions/<session>/<worktree>`, each segment
/// `[A-Za-z0-9_-]{1,128}`. Exactly two segments: a one-segment ref would block
/// every worktree ref of that session, which git stores below it.
fn validateRef(ref: []const u8) error{InvalidArgument}!void {
    if (!std.mem.startsWith(u8, ref, capture_ref_prefix)) return error.InvalidArgument;
    var segments = std.mem.splitScalar(u8, ref[capture_ref_prefix.len..], '/');
    var count: usize = 0;
    while (segments.next()) |name| : (count += 1) {
        if (count == 2 or name.len == 0 or name.len > 128) return error.InvalidArgument;
        for (name) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
            else => return error.InvalidArgument,
        };
    }
    if (count != 2) return error.InvalidArgument;
}

fn zeroOid(len: usize) []const u8 {
    const zeros = "0000000000000000000000000000000000000000000000000000000000000000";
    return zeros[0..len];
}

fn runBounded(
    arena: Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    input: ?[]const u8,
    scratch_dir: ?[]const u8,
    limits: Limits,
) Allocator.Error!Outcome {
    return (try runBoundedWithStderr(arena, argv, cwd, env, input, scratch_dir, limits)).result;
}

const BoundedRun = struct {
    result: Outcome,
    /// Exit status when the child exited normally; null on early failure or signal.
    exit_code: ?u8 = null,
    /// Buffered standard output, owned by the arena; empty on early failure.
    stdout: []const u8 = "",
    /// Buffered standard error, owned by the arena; empty on early failure.
    stderr: []const u8 = "",
};

/// Runs `argv` in its own process group with a deadline, bounded output and
/// optional input. On every early return the whole group gets SIGTERM, so a
/// slow filter git started dies with it and git removes its index lock.
fn runBoundedWithStderr(
    arena: Allocator,
    argv: []const []const u8,
    cwd: []const u8,
    env: *const std.process.Environ.Map,
    input: ?[]const u8,
    scratch_dir: ?[]const u8,
    limits: Limits,
) Allocator.Error!BoundedRun {
    const io = io_mod.getIo();
    // A capture that already spent its shared budget, or was cancelled,
    // starts nothing.
    if (limits.deadline) |at| {
        if (at.compare(.lte, .now(io, at.clock))) return .{ .result = .{ .failed = .timeout } };
    }
    if (cancelRequested(limits.cancel)) return .{ .result = .{ .failed = .cancelled } };
    var input_file: ?std.Io.File = null;
    var input_path: ?[]const u8 = null;
    defer {
        if (input_file) |file| file.close(io);
        if (input_path) |path| std.Io.Dir.deleteFileAbsolute(io, path) catch |err| keepCancel(io, err);
    }
    if (input) |bytes| {
        const dir = scratch_dir orelse return .{ .result = .{ .failed = .input_failed } };
        const name = try arena.print("safe-git-input-{d}-{d}", .{ io_mod.nanoTimestamp(), input_counter.fetchAdd(1, .monotonic) });
        const path = try std.Io.Dir.path.join(arena, &.{ dir, name });
        writeInput(io, path, bytes) catch |err| return inputFailed(io, err);
        input_path = path;
        input_file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| return inputFailed(io, err);
        // Once open, the name is no longer needed; drop it so a crash leaves
        // no file naming the captured paths.
        if (comptime has_process_groups) {
            std.Io.Dir.deleteFileAbsolute(io, path) catch |err| keepCancel(io, err);
            input_path = null;
        }
    }

    var options: std.process.SpawnOptions = .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = if (input_file) |file| .{ .file = file } else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    };
    if (comptime has_process_groups) options.pgid = 0;
    const spawned = process_group.spawn(io, options, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .result = .{ .failed = .spawn_failed } },
    };
    var child = spawned.child;
    var finished = false;
    defer {
        if (!finished) terminateGroup(&child);
        // Before the kill below reaps a child left running; one the wait
        // reaped was released there.
        process_group.release(spawned.slot);
        child.kill(io);
    }

    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(arena, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    const deadline: std.Io.Clock.Timestamp = limits.deadline orelse
        .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(limits.timeout_ms) });
    // With a cancel flag, each wait ends by `cancel_poll_ms` to look at it.
    while (true) {
        if (cancelRequested(limits.cancel)) return .{ .result = .{ .failed = .cancelled } };
        const wait_until: std.Io.Clock.Timestamp = if (limits.cancel == null) deadline else blk: {
            const poll = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = deadline.clock, .raw = .fromMilliseconds(cancel_poll_ms) });
            break :blk if (poll.compare(.lt, deadline)) poll else deadline;
        };
        reader.fill(64, .{ .deadline = wait_until }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {
                if (deadline.compare(.lte, .now(io, deadline.clock))) return .{ .result = .{ .failed = .timeout } };
                continue;
            },
            error.Canceled => {
                io.recancel();
                return .{ .result = .{ .failed = .cancelled } };
            },
            else => return .{ .result = .{ .failed = .read_failed } },
        };
        if (reader.reader(0).buffered().len > limits.max_stdout) return .{ .result = .{ .failed = .output_too_large } };
        if (reader.reader(1).buffered().len > max_capture_stderr) return .{ .result = .{ .failed = .output_too_large } };
    }
    reader.checkAnyError() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            io.recancel();
            return .{ .result = .{ .failed = .cancelled } };
        },
        else => return .{ .result = .{ .failed = .read_failed } },
    };
    const term = child.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            return .{ .result = .{ .failed = .cancelled } };
        },
        else => return .{ .result = .{ .failed = .read_failed } },
    };
    process_group.release(spawned.slot);
    finished = true;
    const stdout = try reader.toOwnedSlice(0);
    const stderr = try reader.toOwnedSlice(1);
    switch (term) {
        .exited => |code| if (code == 0) return .{ .result = .{ .ok = stdout }, .exit_code = 0, .stdout = stdout, .stderr = stderr },
        else => {},
    }
    debug_trace.logf("core", "capture git failed command={s} term={t} stderr={s}", .{
        if (argv.len > 0) argv[argv.len - 1] else "",
        term,
        stderr[0..@min(stderr.len, 512)],
    });
    return .{
        .result = .{ .failed = if (term == .exited) .exited_nonzero else .terminated },
        .exit_code = switch (term) {
            .exited => |code| code,
            else => null,
        },
        .stdout = stdout,
        .stderr = stderr,
    };
}

/// `input_failed`, or `cancelled` when a cancel request ended the write.
fn inputFailed(io: std.Io, err: anyerror) BoundedRun {
    if (err != error.Canceled) return .{ .result = .{ .failed = .input_failed } };
    io.recancel();
    return .{ .result = .{ .failed = .cancelled } };
}

fn writeInput(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io);
    errdefer std.Io.Dir.deleteFileAbsolute(io, path) catch |err| keepCancel(io, err);
    try file.writeStreamingAll(io, bytes);
}

/// Sends SIGTERM to the child's process group, which includes any filter git
/// started, then SIGCONT: the group runs in the background of fx's terminal,
/// so a member stopped by reading it would otherwise never act on SIGTERM and
/// `child.kill` would wait for it forever.
fn terminateGroup(child: *std.process.Child) void {
    // A block, not an early return: the signal names do not exist on hosts
    // without process groups, such as WASI, and Zig checks code after a
    // comptime return.
    if (comptime has_process_groups) {
        const pid = child.id orelse return;
        for ([_]std.posix.SIG{ .TERM, .CONT }) |signal| {
            std.posix.kill(-pid, signal) catch |err| switch (err) {
                error.ProcessNotFound => return,
                else => debug_trace.logf("core", "capture git group signal failed sig={t} err={t}", .{ signal, err }),
            };
        }
    }
}

test "git version check requires 2.25 and reads vendor suffixes" {
    const cases = [_]struct { output: []const u8, expected: VersionCheck }{
        .{ .output = "git version 2.50.1 (Apple Git-155)\n", .expected = .supported },
        .{ .output = "git version 2.36.0\n", .expected = .supported },
        .{ .output = "git version 2.34.1\n", .expected = .supported },
        .{ .output = "git version 2.25.0\n", .expected = .supported },
        .{ .output = "git version 2.39.3.windows.1\n", .expected = .supported },
        .{ .output = "git version 3.0.0\n", .expected = .supported },
        .{ .output = "git version 2.24.4\n", .expected = .too_old },
        .{ .output = "git version 1.9.5\n", .expected = .too_old },
        .{ .output = "hub version 2.14\n", .expected = .unknown },
        .{ .output = "git version x.y\n", .expected = .unknown },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, classifyVersionAtLeast(case.output, minimum_minor));
    // `--show-scope` needs 2.26; the capture route needs 2.29.
    try std.testing.expectEqual(VersionCheck.too_old, classifyVersionAtLeast("git version 2.25.1\n", scope_flag_minimum_minor));
    try std.testing.expectEqual(VersionCheck.supported, classifyVersionAtLeast("git version 2.26.0\n", scope_flag_minimum_minor));
    try std.testing.expectEqual(VersionCheck.too_old, classifyVersionAtLeast("git version 2.28.0\n", store_minimum_minor));
    try std.testing.expectEqual(VersionCheck.supported, classifyVersionAtLeast("git version 2.29.0\n", store_minimum_minor));
}

test "safe git argv turns off repository programs for every subcommand" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ready: Ready = .{ .executable = "/usr/bin/git", .filter_names = &.{ "lfs", "evil.x" } };
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(arena, &argv, ready, .diff);
    const expected = [_][]const u8{
        "/usr/bin/git",             "--no-pager",                   "--no-optional-locks",
        "-c",                       "core.fsmonitor=false",         "-c",
        "core.hooksPath=/dev/null", "-c",                           "log.showSignature=false",
        "-c",                       "format.pretty=medium",         "-c",
        "gpg.program=false",        "-c",                           "gpg.openpgp.program=false",
        "-c",                       "gpg.ssh.program=false",        "-c",
        "gpg.x509.program=false",   "-c",                           "filter.lfs.clean=",
        "-c",                       "filter.lfs.smudge=",           "-c",
        "filter.lfs.process=",      "-c",                           "filter.lfs.required=false",
        "-c",                       "filter.evil.x.clean=",         "-c",
        "filter.evil.x.smudge=",    "-c",                           "filter.evil.x.process=",
        "-c",                       "filter.evil.x.required=false", "diff",
        "--no-ext-diff",            "--no-textconv",                "--ignore-submodules=all",
    };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, have| try std.testing.expectEqualStrings(want, have);
}

test "safe git environment keeps only fixed values and user config locations" {
    var env = try environment(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqualStrings("/usr/bin:/bin", env.get("PATH").?);
    try std.testing.expectEqualStrings("0", env.get("GIT_OPTIONAL_LOCKS").?);
    try std.testing.expectEqualStrings("0", env.get("GIT_TERMINAL_PROMPT").?);
    try std.testing.expectEqualStrings("cat", env.get("GIT_PAGER").?);
    try std.testing.expectEqualStrings("1", env.get("GIT_NO_LAZY_FETCH").?);
    try std.testing.expectEqualStrings("", env.get("GIT_ALLOW_PROTOCOL").?);
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_EXEC_PATH" }) |key| {
        try std.testing.expect(env.get(key) == null);
    }
}

test "a git check that times out ends safe git's preparation with no decision" {
    const TimedOut = struct {
        var calls: usize = 0;
        fn run(_: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
            calls += 1;
            return error.TimeoutExpired;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    if (trustedExecutable() == null) return error.SkipZigTest;

    const io = io_mod.getIo();
    version_lock.lockUncancelable(io);
    const saved = cached_version;
    cached_version = null;
    version_lock.unlock(io);
    defer {
        version_lock.lockUncancelable(io);
        cached_version = saved;
        version_lock.unlock(io);
    }

    TimedOut.calls = 0;
    try std.testing.expectError(error.TimeoutExpired, prepareWith(arena, cwd, .{ .run = TimedOut.run }));
    try std.testing.expectEqual(@as(usize, 1), TimedOut.calls);
    // The version check that timed out is not remembered as unknown.
    try std.testing.expect(cached_version == null);
}

/// A real repository with a sentinel program that appends to a log whenever
/// git runs it. Setup and control runs use plain git; helper runs use the
/// helper's environment. Both are isolated from the developer's git config.
/// There is no pager route here: git never pages when its output is not a
/// terminal, and fx always pipes it, so `--no-pager` and `GIT_PAGER=cat` are
/// covered by the argv and environment tests above.
const SentinelRepo = struct {
    arena: Allocator,
    git: []const u8,
    root: []const u8,
    repo: []const u8,
    home: []const u8,
    log: []const u8,
    sentinel: []const u8,

    const Mode = union(enum) {
        plain,
        /// The helper's environment, optionally reading this system config.
        safe: ?[]const u8,
    };

    fn init(arena: Allocator, dir: std.Io.Dir) !SentinelRepo {
        const git = trustedExecutable() orelse return error.SkipZigTest;
        const init_limits: Limits = .{ .timeout_ms = default_prepare_timeout_ms };
        if (try versionCheck(arena, git, boundedChecks(&init_limits)) != .supported) return error.SkipZigTest;
        const root = try io_mod.dirRealpathAlloc(arena, dir, ".");
        const self: SentinelRepo = .{
            .arena = arena,
            .git = git,
            .root = root,
            .repo = try std.Io.Dir.path.join(arena, &.{ root, "repo" }),
            .home = try std.Io.Dir.path.join(arena, &.{ root, "home" }),
            .log = try std.Io.Dir.path.join(arena, &.{ root, "sentinel.log" }),
            .sentinel = try std.Io.Dir.path.join(arena, &.{ root, "sentinel.sh" }),
        };
        try dir.createDirPath(std.testing.io, "home");
        try dir.createDirPath(std.testing.io, "repo");
        try self.writeExecutable(self.sentinel);
        try self.plain(self.repo, &.{ "init", "-q", "--template=", "-b", "main" });
        try self.write("repo/a.txt", "one\n");
        try self.plain(self.repo, &.{ "add", "a.txt" });
        try self.commit(self.repo);
        return self;
    }

    fn path(self: SentinelRepo, sub_path: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(self.arena, &.{ self.root, sub_path });
    }

    fn writeExecutable(self: SentinelRepo, absolute: []const u8) !void {
        const script = try self.arena.print("#!/bin/sh\necho ran >> '{s}'\ncat\n", .{self.log});
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    }

    fn write(self: SentinelRepo, sub_path: []const u8, data: []const u8) !void {
        const absolute = try self.path(sub_path);
        if (std.Io.Dir.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = data });
    }

    fn commit(self: SentinelRepo, cwd: []const u8) !void {
        try self.plain(cwd, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-q", "-m", "fixture" });
    }

    fn childEnvironment(self: SentinelRepo, mode: Mode) !std.process.Environ.Map {
        var env = switch (mode) {
            .plain => blk: {
                var plain_env = std.process.Environ.Map.init(self.arena);
                try plain_env.put("PATH", "/usr/bin:/bin");
                try plain_env.put("LC_ALL", "C");
                break :blk plain_env;
            },
            .safe => try environment(self.arena),
        };
        try env.put("HOME", self.home);
        try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(self.arena, &.{ self.home, ".config" }));
        try env.put("GIT_CONFIG_GLOBAL", try std.Io.Dir.path.join(self.arena, &.{ self.home, ".gitconfig" }));
        const system: ?[]const u8 = switch (mode) {
            .plain => null,
            .safe => |value| value,
        };
        if (system) |config_path| {
            try env.put("GIT_CONFIG_SYSTEM", config_path);
            try env.put("GIT_CONFIG_NOSYSTEM", "0");
        } else try env.put("GIT_CONFIG_NOSYSTEM", "1");
        return env;
    }

    fn run(self: SentinelRepo, cwd: []const u8, argv: []const []const u8, mode: Mode) !std.process.RunResult {
        var env = try self.childEnvironment(mode);
        return std.process.run(self.arena, std.testing.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &env,
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        });
    }

    fn plainArgv(self: SentinelRepo, args: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(self.arena, self.git);
        try argv.appendSlice(self.arena, args);
        return argv.items;
    }

    fn plainOutput(self: SentinelRepo, cwd: []const u8, args: []const []const u8) ![]const u8 {
        const result = try self.run(cwd, try self.plainArgv(args), .plain);
        switch (result.term) {
            .exited => |code| if (code == 0) return std.mem.trimEnd(u8, result.stdout, "\n"),
            else => {},
        }
        std.debug.print("fixture git {s} failed: {s}\n", .{ args[0], result.stderr });
        return error.FixtureGitFailed;
    }

    fn plain(self: SentinelRepo, cwd: []const u8, args: []const []const u8) !void {
        _ = try self.plainOutput(cwd, args);
    }

    fn runs(self: SentinelRepo) !usize {
        var file = std.Io.Dir.openFileAbsolute(std.testing.io, self.log, .{}) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        const data = try io_mod.readFileToEnd(self.arena, &file, 1 << 16);
        file.close(std.testing.io);
        try std.Io.Dir.deleteFileAbsolute(std.testing.io, self.log);
        return std.mem.count(u8, data, "ran\n");
    }

    fn ready(self: SentinelRepo, cwd: []const u8) !Ready {
        return switch (try prepare(self.arena, cwd)) {
            .ready => |value| value,
            .refused => |reason| {
                std.debug.print("safe git refused: {s}\n", .{@tagName(reason)});
                return error.TestUnexpectedRefusal;
            },
        };
    }

    fn helperArgv(self: SentinelRepo, cwd: []const u8, subcommand: Subcommand, args: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try appendCommand(self.arena, &argv, try self.ready(cwd), subcommand);
        try argv.appendSlice(self.arena, args);
        return argv.items;
    }

    /// Runs `subcommand` through the helper, then `control` through plain
    /// git. The helper must never run the sentinel; the control must, or the
    /// fixture does not exercise the route. The helper runs first because it
    /// never refreshes the index, which would hide the change from the control.
    fn expectBlocked(self: SentinelRepo, cwd: []const u8, subcommand: Subcommand, args: []const []const u8, control: []const []const u8) !void {
        _ = try self.run(cwd, try self.helperArgv(cwd, subcommand, args), .{ .safe = null });
        try std.testing.expectEqual(@as(usize, 0), try self.runs());
        _ = try self.run(cwd, try self.plainArgv(control), .plain);
        try std.testing.expect(try self.runs() > 0);
    }
};

test "safe git never fetches a missing object, so a partial clone's remote starts no program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    // A second commit, so a history diff of the clone needs the first commit's blob, which the clone lacks.
    try repo.write("repo/a.txt", "two\n");
    try repo.plain(repo.repo, &.{ "add", "a.txt" });
    try repo.commit(repo.repo);
    try repo.plain(repo.repo, &.{ "config", "uploadpack.allowFilter", "true" });
    const clone = try repo.path("clone");
    try repo.plain(repo.root, &.{ "clone", "-q", "--filter=blob:none", try repo.arena.print("file://{s}", .{repo.repo}), clone });
    // The remote's transport program records each start and fails, so a fetch never hangs the test.
    const probe = try repo.path("transport.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = probe,
        .data = try repo.arena.print("#!/bin/sh\necho ran >> '{s}'\nexit 1\n", .{repo.log}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try repo.plain(clone, &.{ "config", "remote.origin.uploadpack", probe });
    // A repository setting that would allow the transport again does not either.
    try repo.plain(clone, &.{ "config", "protocol.file.allow", "always" });
    try repo.expectBlocked(clone, .log, &.{"--stat"}, &.{ "log", "--stat" });
}

test "safe git blocks a repository fsmonitor" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.write("repo/a.txt", "one\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
}

test "safe git's own checks on the input loop stay inside their listed wait" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);

    // As a scheduled monitor's `git status` is planned at its launch (N1008).
    input_loop_guard.enter();
    const reports = input_loop_guard.reportCountForTest();
    const stale = input_loop_guard.staleReportCountForTest();
    const prepared = prepare(arena_state.allocator(), repo.repo);
    const reports_after = input_loop_guard.reportCountForTest();
    const stale_after = input_loop_guard.staleReportCountForTest();
    input_loop_guard.leave();
    try std.testing.expect((try prepared) == .ready);
    try std.testing.expectEqual(reports, reports_after);
    try std.testing.expectEqual(stale, stale_after);
}

test "safe git blocks repository hooks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const hooks = try repo.path("hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    try repo.writeExecutable(try repo.path("hooks/post-index-change"));
    try repo.plain(repo.repo, &.{ "config", "core.hooksPath", hooks });
    try repo.write("repo/a.txt", "one\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
}

test "safe git blocks a repository external diff and textconv" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "diff.external", repo.sentinel });
    try repo.write("repo/a.txt", "two\n");
    try repo.expectBlocked(repo.repo, .diff, &.{"--stat"}, &.{"diff"});

    try repo.plain(repo.repo, &.{ "config", "--unset", "diff.external" });
    try repo.write("repo/.git/info/attributes", "a.txt diff=tc\n");
    try repo.plain(repo.repo, &.{ "config", "diff.tc.textconv", repo.sentinel });
    try repo.expectBlocked(repo.repo, .diff, &.{"--stat"}, &.{"diff"});
}

test "safe git blocks repository clean, process and smudge filters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/.git/info/attributes", "a.txt filter=evil\n");

    try repo.plain(repo.repo, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.write("repo/a.txt", "two\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
    try repo.write("repo/a.txt", "three\n");
    try repo.expectBlocked(repo.repo, .diff, &.{"--stat"}, &.{ "diff", "--stat" });
    try repo.plain(repo.repo, &.{ "config", "--unset", "filter.evil.clean" });

    try repo.plain(repo.repo, &.{ "config", "filter.evil.process", repo.sentinel });
    // Same size as the committed "one\n": with a different size, git status
    // can report the change from the index stat alone and skip the filter.
    try repo.write("repo/a.txt", "ten\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
    try repo.plain(repo.repo, &.{ "config", "--unset", "filter.evil.process" });

    // No read-only command checks files out, so smudge is shown through the
    // shared prelude on `checkout`, where git would run it.
    try repo.plain(repo.repo, &.{ "config", "filter.evil.smudge", repo.sentinel });
    const file = try repo.path("repo/a.txt");
    var argv: std.ArrayList([]const u8) = .empty;
    try appendPrelude(repo.arena, &argv, try repo.ready(repo.repo));
    try argv.appendSlice(repo.arena, &.{ "checkout", "--", "a.txt" });
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, file);
    _ = try repo.run(repo.repo, argv.items, .{ .safe = null });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, file);
    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "checkout", "--", "a.txt" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

/// Points `main` at a commit that carries a signature header, so a log that checks signatures starts the signature
/// program.
fn commitSignedHead(repo: SentinelRepo) !void {
    const object = try repo.arena.print(
        \\tree {s}
        \\parent {s}
        \\author fixture <fixture@example.invalid> 1 +0000
        \\committer fixture <fixture@example.invalid> 1 +0000
        \\gpgsig -----BEGIN PGP SIGNATURE-----
        \\ 
        \\ AAAA
        \\ -----END PGP SIGNATURE-----
        \\
        \\signed
        \\
    , .{ try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD^{tree}" }), try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" }) });
    const object_path = try repo.path("signed-commit");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = object_path, .data = object });
    const signed = try repo.plainOutput(repo.repo, &.{ "hash-object", "-t", "commit", "-w", object_path });
    try repo.plain(repo.repo, &.{ "update-ref", "refs/heads/main", signed });
}

test "safe git blocks a repository signature program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try commitSignedHead(repo);
    try repo.plain(repo.repo, &.{ "config", "log.showSignature", "true" });
    try repo.plain(repo.repo, &.{ "config", "gpg.program", repo.sentinel });
    try repo.expectBlocked(repo.repo, .log, &.{ "--oneline", "-1" }, &.{ "log", "-1" });
}

test "safe git log keeps git's own format, so a repository format starts no signature program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try commitSignedHead(repo);
    try repo.plain(repo.repo, &.{ "config", "format.pretty", "%h %G?" });
    for ([_][]const u8{ "gpg.program", "gpg.openpgp.program", "gpg.ssh.program", "gpg.x509.program" }) |key| {
        try repo.plain(repo.repo, &.{ "config", key, repo.sentinel });
    }
    // The forms the planner admits without --oneline, as the agent writes them.
    try repo.expectBlocked(repo.repo, .log, &.{"-1"}, &.{ "log", "-1" });
    try repo.expectBlocked(repo.repo, .log, &.{ "--stat", "-1" }, &.{ "log", "--stat", "-1" });
}

test "safe git does not enter submodules, whose config it never read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const sub = try repo.path("repo/sub");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub);
    try repo.plain(sub, &.{ "init", "-q", "--template=", "-b", "main" });
    try repo.write("repo/sub/b.txt", "one\n");
    try repo.plain(sub, &.{ "add", "b.txt" });
    try repo.commit(sub);
    try repo.plain(repo.repo, &.{ "add", "sub" });
    try repo.commit(repo.repo);
    try repo.write("repo/sub/.git/info/attributes", "b.txt filter=evil\n");
    try repo.plain(sub, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.write("repo/sub/b.txt", "two\n");
    try repo.expectBlocked(repo.repo, .status, &.{"--short"}, &.{ "status", "--short" });
}

test "safe git keeps trusted system config filters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const system = try repo.path("system.gitconfig");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = system,
        .data = try repo.arena.print("[filter \"trusted\"]\n\tclean = {s}\n", .{repo.sentinel}),
    });
    try repo.write("repo/.git/info/attributes", "a.txt filter=trusted\n");
    try repo.write("repo/a.txt", "two\n");
    _ = try repo.run(repo.repo, try repo.helperArgv(repo.repo, .status, &.{"--short"}), .{ .safe = system });
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git follows git's repository choice and refuses what it cannot blank" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);

    // git skips an inner `.git` without `refs` and uses the outer repository.
    // fx makes the same choice, so the outer repository's filter is blanked.
    try repo.write("repo/.git/info/attributes", "a.txt filter=evil\n");
    try repo.plain(repo.repo, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.write("repo/inner/.git/HEAD", "ref: refs/heads/main\n");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try repo.path("repo/inner/.git/objects"));
    const inner = try repo.path("repo/inner");
    try repo.write("repo/a.txt", "two\n");
    try repo.expectBlocked(inner, .status, &.{"--short"}, &.{ "status", "--short" });

    // A git directory used as the workspace, with a separate work tree. git
    // uses it; fx's discovery does not, so safe git refuses.
    const gitdir = try repo.path("gitdir");
    try repo.plain(repo.root, &.{ "init", "-q", "--bare", "--template=", gitdir });
    try repo.plain(gitdir, &.{ "config", "core.bare", "false" });
    try repo.plain(gitdir, &.{ "config", "core.worktree", repo.repo });
    try std.testing.expectEqual(Refusal.repository_mismatch, (try prepare(repo.arena, gitdir)).refused);

    // An inner repository whose `HEAD` is a symlink into `refs/`. git uses
    // it; fx's discovery rejects it and reads the outer repository, so the two
    // disagree and safe git refuses instead of running with the wrong config.
    const linked = try repo.path("repo/linked");
    try repo.plain(repo.repo, &.{ "init", "-q", "--template=", linked });
    const linked_head = try repo.path("repo/linked/.git/HEAD");
    try std.Io.Dir.cwd().deleteFile(std.testing.io, linked_head);
    try std.Io.Dir.cwd().symLink(std.testing.io, "refs/heads/main", linked_head, .{ .is_directory = false });
    try std.testing.expectEqual(Refusal.repository_mismatch, (try prepare(repo.arena, linked)).refused);

    try repo.plain(repo.repo, &.{ "config", "filter.a=b.clean", repo.sentinel });
    try std.testing.expectEqual(Refusal.unsupported_filter_name, (try prepare(repo.arena, repo.repo)).refused);
}

/// A capture store beside a `SentinelRepo`, with alternates into its objects.
const StoreFixture = struct {
    /// The capture route's PATH; a test may put a fixture folder first.
    path: []const u8 = capture_path,
    repo: SentinelRepo,
    ready: StoreReady,
    store: Store,

    fn init(repo: SentinelRepo) !StoreFixture {
        return initFormat(repo, .sha1, "repo");
    }

    fn initFormat(repo: SentinelRepo, format: ObjectFormat, work_tree: []const u8) !StoreFixture {
        var env = try repo.childEnvironment(.{ .safe = null });
        const ready = switch (try prepareStoreWith(repo.arena, .{}, &env)) {
            .ready => |value| value,
            .refused => return error.SkipZigTest,
        };
        const store: Store = .{
            .git_dir = try repo.path("store.git"),
            .index_file = try repo.path("capture-index"),
            .work_tree = try repo.path(work_tree),
            .scratch_dir = try repo.path("scratch"),
        };
        try std.Io.Dir.cwd().createDirPath(std.testing.io, store.scratch_dir);
        _ = try expectOk(try initStoreWith(repo.arena, ready, store.git_dir, format, .{}, &env));
        try repo.write("store.git/objects/info/alternates", try repo.arena.print("{s}\n", .{try repo.path(try repo.arena.print("{s}/.git/objects", .{work_tree}))}));
        return .{ .repo = repo, .ready = ready, .store = store };
    }

    fn run(self: StoreFixture, command: StoreCommand, mode: SentinelRepo.Mode, limits: Limits) !Outcome {
        var env = try self.repo.childEnvironment(mode);
        return runStoreWith(self.repo.arena, self.ready, self.store, command, limits, &env, self.path);
    }

    fn ok(self: StoreFixture, command: StoreCommand) ![]const u8 {
        return expectOk(try self.run(command, .{ .safe = null }, .{}));
    }

    fn storeOutput(self: StoreFixture, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.repo.arena, &.{ "--git-dir", self.store.git_dir });
        try argv.appendSlice(self.repo.arena, args);
        return self.repo.plainOutput(self.repo.root, argv.items);
    }
};

fn expectOk(outcome: Outcome) ![]const u8 {
    return switch (outcome) {
        .ok => |stdout| std.mem.trimEnd(u8, stdout, "\n"),
        .failed => |failure| {
            std.debug.print("capture git failed: {s}\n", .{@tagName(failure)});
            return error.TestUnexpectedFailure;
        },
    };
}

fn expectFailure(expected: Failure, outcome: Outcome) !void {
    switch (outcome) {
        .ok => return error.TestExpectedFailure,
        .failed => |failure| try std.testing.expectEqual(expected, failure),
    }
}

fn readFixtureFile(repo: SentinelRepo, sub_path: []const u8) ![]const u8 {
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, try repo.path(sub_path), .{});
    defer file.close(std.testing.io);
    return io_mod.readFileToEnd(repo.arena, &file, 1 << 24);
}

test "safe git store argv turns off programs, reflogs, signing and index extensions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    try appendStorePrelude(arena, &argv, .{ .executable = "/usr/bin/git", .hook_names = &.{"evil"} }, .{ .file_mode = false, .autocrlf = .input });
    try std.testing.expectEqualStrings("/usr/bin/git", argv.items[0]);
    for ([_][]const u8{
        "core.fsmonitor=false",
        "core.hooksPath=/dev/null",
        "protocol.allow=never",
        "hook.evil.enabled=false",
        "core.logAllRefUpdates=false",
        "core.splitIndex=false",
        "core.untrackedCache=false",
        "index.sparse=false",
        "gc.auto=0",
        "maintenance.auto=false",
        "commit.gpgSign=false",
        "core.fileMode=false",
        "core.autocrlf=input",
    }) |setting| {
        const at = for (argv.items, 0..) |arg, i| {
            if (std.mem.eql(u8, arg, setting)) break i;
        } else {
            std.debug.print("missing {s}\n", .{setting});
            return error.TestMissingSetting;
        };
        try std.testing.expectEqualStrings("-c", argv.items[at - 1]);
    }
}

test "safe git store rejects malformed objects, refs, paths and relative stores" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ready: StoreReady = .{ .executable = "/usr/bin/git" };
    const store: Store = .{ .git_dir = "/x/store.git", .index_file = "/x/index", .work_tree = "/x/repo", .scratch_dir = "/x/scratch" };
    const oid = "0123456789abcdef0123456789abcdef01234567";
    const invalid = [_]StoreCommand{
        .{ .read_tree = "0123456789ABCDEF0123456789ABCDEF01234567" },
        .{ .read_tree = "0123" },
        .{ .add_remove = &.{"/etc/passwd"} },
        .{ .add_remove = &.{""} },
        .{ .add_remove = &.{"a//b"} },
        .{ .add_remove = &.{"./a"} },
        .{ .add_remove = &.{"a/../../b"} },
        .{ .add_remove = &.{".git/config"} },
        .{ .index_info = &.{.{ .mode = .file, .oid = oid, .path = "a/.GIT/x" }} },
        .{ .clear_flag = .{ .flag = .skip_worktree, .paths = &.{"a\x00b"} } },
        .{ .index_info = &.{.{ .mode = .file, .oid = "nothex", .path = "a" }} },
        .{ .commit_tree = .{ .tree = oid, .parent = null, .message = "", .unix_seconds = 1 } },
        .{ .commit_tree = .{ .tree = oid, .parent = "bad", .message = "m", .unix_seconds = 1 } },
        .{ .update_ref = .{ .ref = "refs/heads/main", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a.lock/w", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/one-segment", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/../../heads/main", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a/b/c", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a//b", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/a/", .new = oid, .old = null } },
        .{ .update_ref = .{ .ref = "refs/fx/sessions/s/w", .new = oid, .old = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" } },
        .{ .list_objects = .{ .tree = "HEAD", .except = &.{} } },
        .{ .list_objects = .{ .tree = oid, .except = &.{"--all"} } },
        .{ .pack_objects = &.{} },
        .{ .pack_objects = &.{ oid, "--revs" } },
    };
    for (invalid) |command| {
        var env = try environment(arena);
        try std.testing.expectError(error.InvalidArgument, runStoreWith(arena, ready, store, command, .{}, &env, capture_path));
    }
    var relative = store;
    relative.git_dir = "store.git";
    var env = try environment(arena);
    try std.testing.expectError(error.InvalidArgument, runStoreWith(arena, ready, relative, .write_tree, .{}, &env, capture_path));
    try std.testing.expectError(error.InvalidArgument, initStoreWith(arena, ready, "store.git", .sha1, .{}, &env));
}

test "safe git capture store records the worktree without running repository programs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const hooks = try repo.path("hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    try repo.writeExecutable(try repo.path("hooks/post-index-change"));
    try repo.plain(repo.repo, &.{ "config", "core.hooksPath", hooks });
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "filter.evil.clean", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "filter.evil.process", repo.sentinel });
    try repo.write("repo/.git/info/attributes", "* filter=evil\n");
    try repo.write("repo/.gitattributes", "a.txt filter=evil\n");
    // Same size as the committed "one\n", so only content can show the change.
    try repo.write("repo/a.txt", "ten\n");
    try repo.write("repo/sp ace", "space\n");
    try repo.write("repo/new\nline", "newline\n");
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const user_index = try readFixtureFile(repo, "repo/.git/index");

    const fixture = try StoreFixture.init(repo);
    _ = try repo.runs();
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{ "a.txt", ".gitattributes", "sp ace", "new\nline" } });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 1 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });

    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.testing.expectEqualSlices(u8, user_index, try readFixtureFile(repo, "repo/.git/index"));
    // Every input file is gone once its command ends.
    var scratch = try std.Io.Dir.openDirAbsolute(std.testing.io, fixture.store.scratch_dir, .{ .iterate = true });
    defer scratch.close(std.testing.io);
    var scratch_entries = scratch.iterate();
    try std.testing.expect(try scratch_entries.next(std.testing.io) == null);

    // The user's own git, with the planted programs blanked, records the same tree.
    const blank = [_][]const u8{ "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "filter.evil.clean=", "-c", "filter.evil.process=" };
    try repo.plain(repo.repo, &(blank ++ [_][]const u8{ "add", "-A" }));
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &(blank ++ [_][]const u8{"write-tree"})), tree);

    // Control: plain git in the same repository runs the planted programs.
    try repo.write("repo/a.txt", "six\n");
    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "status", "--short" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git capture store ignores hostile global identity, reflog, hook, fsmonitor and signing settings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    var fixture = try StoreFixture.init(repo);
    const hooks = try repo.path("global-hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    try repo.writeExecutable(try repo.path("global-hooks/post-index-change"));
    try repo.write("home/.gitconfig", try repo.arena.print(
        "[core]\n\tlogAllRefUpdates = always\n\thooksPath = {s}\n\tfsmonitor = {s}\n[commit]\n\tgpgSign = true\n[gpg]\n\tprogram = {s}\n[user]\n\tuseConfigOnly = true\n[hook \"evil\"]\n\tcommand = {s}\n\tevent = post-index-change\n\tevent = reference-transaction\n",
        .{ hooks, repo.sentinel, repo.sentinel, repo.sentinel },
    ));
    var env = try repo.childEnvironment(.{ .safe = null });
    fixture.ready = switch (try prepareStoreWith(repo.arena, .{}, &env)) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    try std.testing.expectEqual(@as(usize, 1), fixture.ready.hook_names.len);
    try std.testing.expectEqualStrings("evil", fixture.ready.hook_names[0]);
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 7 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openDirAbsolute(std.testing.io, try repo.path("store.git/logs"), .{}));
    const object = try fixture.storeOutput(&.{ "cat-file", "-p", commit });
    try std.testing.expect(std.mem.find(u8, object, "author fx capture <capture@fx.invalid> 7 +0000") != null);
    try std.testing.expect(std.mem.find(u8, object, "gpgsig") == null);
}

test "safe git store preparation refuses a config hook it cannot turn off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    // `-c` splits a setting at its first `=`, so this hook name cannot be
    // turned off in a store command.
    try repo.write("home/.gitconfig", "[hook \"a=b\"]\n\tcommand = /bin/true\n\tevent = post-index-change\n");
    var env = try repo.childEnvironment(.{ .safe = null });
    const prepared = try prepareStoreWith(repo.arena, .{}, &env);
    try std.testing.expectEqual(Refusal.unsupported_hook_name, prepared.refused);
}

test "safe git turns off a hook config defines with an empty name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseHookNames(arena, "hook.command\x00hook..command\x00hook.x.command\x00core.bare\x00");
    try std.testing.expectEqual(@as(usize, 2), parsed.names.len);
    try std.testing.expectEqualStrings("", parsed.names[0]);
    try std.testing.expectEqualStrings("x", parsed.names[1]);
    var argv: std.ArrayList([]const u8) = .empty;
    try appendHooksOff(arena, &argv, parsed.names);
    const expected = [_][]const u8{ "-c", "hook..enabled=false", "-c", "hook.x.enabled=false" };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, have| try std.testing.expectEqualStrings(want, have);

    // The same through the agent route: a `[hook]` section names a hook whose
    // name is empty, which git runs but `core.hooksPath` never turns off.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const existing = try readFixtureFile(repo, "repo/.git/config");
    try repo.write("repo/.git/config", try repo.arena.print("{s}[hook]\n\tcommand = {s}\n\tevent = post-index-change\n", .{ existing, repo.sentinel }));
    var env = try repo.childEnvironment(.{ .safe = null });
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const ready = try repo.ready(repo.repo);
    var saw_empty = false;
    for (ready.hook_names) |name| {
        if (std.mem.eql(u8, name, "")) saw_empty = true;
    }
    try std.testing.expect(saw_empty);
    var diff_argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(repo.arena, &diff_argv, ready, .diff);
    var saw_empty_off = false;
    for (diff_argv.items) |arg| {
        if (std.mem.eql(u8, arg, "hook..enabled=false")) saw_empty_off = true;
    }
    try std.testing.expect(saw_empty_off);
}

test "safe git turns off hooks that repository and global config define for the agent's git" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "hook.evil.command", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "hook.evil.event", "post-index-change" });
    try repo.write("home/.gitconfig", try repo.arena.print("[hook \"Global.Name\"]\n\tcommand = {s}\n\tevent = post-index-change\n", .{repo.sentinel}));
    var env = try repo.childEnvironment(.{ .safe = null });
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const ready = try repo.ready(repo.repo);
    try std.testing.expectEqual(@as(usize, 2), ready.hook_names.len);
    var saw_evil = false;
    var saw_global = false;
    for (ready.hook_names) |name| {
        if (std.mem.eql(u8, name, "evil")) saw_evil = true;
        if (std.mem.eql(u8, name, "Global.Name")) saw_global = true;
    }
    try std.testing.expect(saw_evil);
    try std.testing.expect(saw_global);
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(repo.arena, &argv, ready, .diff);
    var saw_evil_off = false;
    var saw_global_off = false;
    for (argv.items) |arg| {
        if (std.mem.eql(u8, arg, "hook.evil.enabled=false")) saw_evil_off = true;
        if (std.mem.eql(u8, arg, "hook.Global.Name.enabled=false")) saw_global_off = true;
    }
    try std.testing.expect(saw_evil_off);
    try std.testing.expect(saw_global_off);
}

test "safe git agent preparation refuses a hook name it cannot turn off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    // `-c` splits a setting at its first `=`, so this hook name cannot be
    // turned off in an agent command.
    const existing = try readFixtureFile(repo, "repo/.git/config");
    try repo.write("repo/.git/config", try repo.arena.print("{s}[hook \"a=b\"]\n\tcommand = /bin/true\n", .{existing}));
    var env = try repo.childEnvironment(.{ .safe = null });
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    const prepared = try prepare(repo.arena, repo.repo);
    try std.testing.expectEqual(Refusal.unsupported_hook_name, prepared.refused);
}

test "safe git store commands turn off a hook a global include adds only for the store" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    try repo.write("hooks.inc", try repo.arena.print("[hook \"inc\"]\n\tcommand = {s}\n\tevent = post-index-change\n\tevent = reference-transaction\n", .{repo.sentinel}));
    try repo.write("home/.gitconfig", try repo.arena.print("[includeIf \"gitdir:{s}\"]\n\tpath = {s}\n", .{ fixture.store.git_dir, try repo.path("hooks.inc") }));

    // Listing at `/` cannot see a hook scoped to the store's git dir.
    var env = try repo.childEnvironment(.{ .safe = null });
    const at_root = switch (try prepareStoreWith(repo.arena, .{}, &env)) {
        .ready => |value| value,
        .refused => return error.TestUnexpectedRefusal,
    };
    for (at_root.hook_names) |name| try std.testing.expect(!std.mem.eql(u8, name, "inc"));

    // The store's own context sees it.
    var base = try repo.childEnvironment(.{ .safe = null });
    try base.put("GIT_DIR", fixture.store.git_dir);
    try base.put("GIT_INDEX_FILE", fixture.store.index_file);
    try base.put("GIT_WORK_TREE", fixture.store.work_tree);
    const store_hooks = try storeHookNames(repo.arena, fixture.ready, fixture.store, &base, .{});
    const names = switch (store_hooks) {
        .names => |value| value,
        .failed => return error.TestUnexpectedFailure,
    };
    var saw_inc = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "inc")) saw_inc = true;
    }
    try std.testing.expect(saw_inc);

    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 7 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
}

test "safe git store commands for a scoped store list its hooks once, and another store's again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    var fixture = try StoreFixture.init(repo);
    try repo.write("hooks.inc", try repo.arena.print("[hook \"inc\"]\n\tcommand = {s}\n\tevent = post-index-change\n\tevent = reference-transaction\n", .{repo.sentinel}));
    try repo.write("home/.gitconfig", try repo.arena.print("[includeIf \"gitdir:{s}\"]\n\tpath = {s}\n", .{ fixture.store.git_dir, try repo.path("hooks.inc") }));
    // A wrapper around the trusted git that logs every run, so the test can
    // count hook listings.
    const calls = try repo.path("git-calls.log");
    const wrapper = try repo.path("git-wrapper.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = wrapper,
        .data = try repo.arena.print("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '{s}'\nexec '{s}' \"$@\"\n", .{ calls, fixture.ready.executable }),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    fixture.ready.executable = wrapper;
    const listings = struct {
        fn count(path: []const u8, arena: Allocator) !usize {
            const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
                error.FileNotFound => return 0,
                else => return err,
            };
            return std.mem.count(u8, text, "config -z --name-only --list");
        }
    };

    var env = try repo.childEnvironment(.{ .safe = null });
    fixture.ready = switch (try scopeStoreWith(repo.arena, fixture.ready, fixture.store, .{}, &env, fixture.path)) {
        .ready => |value| value,
        .failed => return error.TestUnexpectedFailure,
    };
    // The one listing ran in the store's own context, so it found the hook
    // the include adds only for the store.
    var saw_inc = false;
    for (fixture.ready.hook_names) |name| {
        if (std.mem.eql(u8, name, "inc")) saw_inc = true;
    }
    try std.testing.expect(saw_inc);
    try std.testing.expectEqual(@as(usize, 1), try listings.count(calls, repo.arena));

    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 7 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    // The commands listed nothing more, and the hook never ran.
    try std.testing.expectEqual(@as(usize, 1), try listings.count(calls, repo.arena));
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // A command for another store, here another capture index, lists that
    // store's hooks itself.
    var other = fixture;
    other.store.index_file = try repo.path("other-index");
    _ = try other.ok(.{ .read_tree = head });
    try std.testing.expectEqual(@as(usize, 2), try listings.count(calls, repo.arena));
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
}

test "safe git scoped store handle matches only the store with the same git dir, index and worktree" {
    const store: Store = .{
        .git_dir = "/s/store.git",
        .index_file = "/s/index",
        .work_tree = "/w",
        .scratch_dir = "/s/scratch",
    };
    const scoped: StoreReady = .{
        .executable = "/usr/bin/git",
        .scope = .{ .git_dir = "/s/store.git", .index_file = "/s/index", .work_tree = "/w" },
    };
    try std.testing.expect(scoped.scopedTo(store));

    var other_git_dir = store;
    other_git_dir.git_dir = "/t/store.git";
    try std.testing.expect(!scoped.scopedTo(other_git_dir));

    var other_index = store;
    other_index.index_file = "/t/index";
    try std.testing.expect(!scoped.scopedTo(other_index));

    var other_work_tree = store;
    other_work_tree.work_tree = "/t";
    try std.testing.expect(!scoped.scopedTo(other_work_tree));

    const unscoped: StoreReady = .{ .executable = "/usr/bin/git" };
    try std.testing.expect(!unscoped.scopedTo(store));
}

test "safe git capture store stops a slow trusted filter at its deadline" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const slow = try repo.path("slow.sh");
    const marker = try repo.path("filter-finished");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = slow,
        .data = try repo.arena.print("#!/bin/sh\nsleep 2\ntouch '{s}'\ncat\n", .{marker}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const system = try repo.path("system.gitconfig");
    try repo.write("system.gitconfig", try repo.arena.print("[filter \"slow\"]\n\tclean = {s}\n", .{slow}));
    try repo.write("repo/.gitattributes", "a.txt filter=slow\n");
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .read_tree = head });
    const started = io_mod.milliTimestamp();
    try expectFailure(.timeout, try fixture.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = system }, .{ .timeout_ms = 300 }));
    try std.testing.expect(io_mod.milliTimestamp() - started < 2000);
    // git removed its lock on SIGTERM, and the filter died with its group: it
    // never reaches the line after its sleep.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, try repo.path("capture-index.lock"), .{}));
    io_mod.sleep(2500 * std.time.ns_per_ms);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, marker, .{}));
    // The next capture runs normally once the slow filter is gone.
    try repo.write("repo/.gitattributes", "");
    _ = try fixture.ok(.{ .add_remove = &.{ "a.txt", ".gitattributes" } });
}

test "safe git capture store ends a running git when its cancel flag is set" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const slow = try repo.path("slow.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = slow,
        .data = "#!/bin/sh\nsleep 3\ncat\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const system = try repo.path("system.gitconfig");
    try repo.write("system.gitconfig", try repo.arena.print("[filter \"slow\"]\n\tclean = {s}\n", .{slow}));
    try repo.write("repo/.gitattributes", "a.txt filter=slow\n");
    try repo.write("repo/a.txt", "ten\n");
    _ = try fixture.ok(.{ .read_tree = head });

    // A flag set before the run starts nothing.
    var cancel: std.atomic.Value(bool) = .init(true);
    try expectFailure(.cancelled, try fixture.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = system }, .{ .timeout_ms = 10_000, .cancel = &cancel }));

    // A flag set while git waits on the filter ends it long before its
    // deadline, with no `std.Io` cancel involved.
    cancel.store(false, .release);
    const Setter = struct {
        fn run(flag: *std.atomic.Value(bool)) void {
            io_mod.sleep(200 * std.time.ns_per_ms);
            flag.store(true, .release);
        }
    };
    const setter = try std.Thread.spawn(.{}, Setter.run, .{&cancel});
    defer setter.join();
    const started = io_mod.milliTimestamp();
    const outcome = try fixture.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = system }, .{ .timeout_ms = 10_000, .cancel = &cancel });
    try expectFailure(.cancelled, outcome);
    try std.testing.expect(io_mod.milliTimestamp() - started < 2000);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, try repo.path("capture-index.lock"), .{}));
}

test "safe git capture refs are compare-and-swap and keep their parent chain" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/b.txt", "b\n");
    _ = try fixture.ok(.{ .add_remove = &.{"b.txt"} });
    const tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    const ref = "refs/fx/sessions/s1/w";
    _ = try fixture.ok(.{ .update_ref = .{ .ref = ref, .new = first, .old = null } });
    try expectFailure(.exited_nonzero, try fixture.run(.{ .update_ref = .{ .ref = ref, .new = first, .old = null } }, .{ .safe = null }, .{}));
    try expectFailure(.exited_nonzero, try fixture.run(.{ .update_ref = .{ .ref = ref, .new = second, .old = second } }, .{ .safe = null }, .{}));
    _ = try fixture.ok(.{ .update_ref = .{ .ref = ref, .new = second, .old = first } });
    try std.testing.expectEqualStrings(second, try fixture.storeOutput(&.{ "rev-parse", ref }));
    try std.testing.expectEqualStrings("b", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:b.txt", .{first}) }));
}

test "safe git capture store copies the objects a tree borrows from its alternates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    // Staged in the user's repository: the store reaches it only through its
    // alternates.
    try repo.write("repo/staged.txt", "staged\n");
    try repo.plain(repo.repo, &.{ "add", "staged.txt" });
    const fixture = try StoreFixture.init(repo);
    try fixture.repo.write("capture-index", try readFixtureFile(repo, "repo/.git/index"));
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 1 } });
    _ = try repo.runs();

    const listing = try fixture.ok(.{ .list_objects = .{ .tree = tree, .except = &.{} } });
    var objects: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        try std.testing.expect(isOid(line, .sha1));
        try objects.append(repo.arena, line);
    }
    try std.testing.expectEqualStrings(tree, objects.items[0]);
    try std.testing.expect(objects.items.len >= 3);
    // A tree that a commit in `except` already holds lists nothing.
    try std.testing.expectEqualStrings("", try fixture.ok(.{ .list_objects = .{ .tree = tree, .except = &.{commit} } }));

    _ = try fixture.ok(.{ .pack_objects = objects.items });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    // Without its alternates the store still holds every object.
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, try repo.path("store.git/objects/info/alternates"));
    for (objects.items) |oid| _ = try fixture.storeOutput(&.{ "cat-file", "-e", oid });
    try std.testing.expectEqualStrings("staged", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:staged.txt", .{tree}) }));
}

test "safe git capture store deletes a ref only while it still names the expected commit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    const tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    const ref = "refs/fx/sessions/s1/w";
    _ = try fixture.ok(.{ .update_ref = .{ .ref = ref, .new = second, .old = null } });
    // A capture moved the ref past `first`, so deleting at `first` fails and
    // the ref survives.
    try expectFailure(.exited_nonzero, try fixture.run(.{ .delete_ref = .{ .ref = ref, .old = first } }, .{ .safe = null }, .{}));
    try std.testing.expectEqualStrings(second, try fixture.ok(.{ .resolve_ref = ref }));
    _ = try fixture.ok(.{ .delete_ref = .{ .ref = ref, .old = second } });
    try std.testing.expectEqualStrings("", try fixture.ok(.{ .resolve_ref = ref }));
    try std.testing.expectError(error.InvalidArgument, fixture.run(.{ .delete_ref = .{ .ref = "refs/heads/main", .old = second } }, .{ .safe = null }, .{}));
    try std.testing.expectError(error.InvalidArgument, fixture.run(.{ .delete_ref = .{ .ref = ref, .old = "HEAD" } }, .{ .safe = null }, .{}));
}

test "safe git capture store gc keeps every ref's chain and prunes the rest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/b.txt", "b\n");
    _ = try fixture.ok(.{ .add_remove = &.{"b.txt"} });
    const kept_tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = second, .old = null } });
    // An object no ref reaches: a blob only this commit's tree names.
    try repo.write("repo/c.txt", "orphan\n");
    _ = try fixture.ok(.{ .add_remove = &.{"c.txt"} });
    const orphan_tree = try fixture.ok(.write_tree);
    const orphan = try fixture.ok(.{ .commit_tree = .{ .tree = orphan_tree, .parent = null, .message = "orphan\n", .unix_seconds = 3 } });
    const locked_unix = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const long_ago: std.Io.Timestamp = .{ .nanoseconds = @as(i96, locked_unix - 3600) * std.time.ns_per_s };
    const orphan_path = try repo.arena.print("{s}/objects/{s}/{s}", .{ fixture.store.git_dir, orphan[0..2], orphan[2..] });
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, orphan_path, .{ .access_timestamp = .{ .new = long_ago }, .modify_timestamp = .{ .new = long_ago } });
    _ = try repo.runs();

    _ = try fixture.ok(.{ .gc_locked = .{ .locked_unix = locked_unix } });
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    // The ref's whole chain survives, down to the first commit's content.
    try std.testing.expectEqualStrings(second, try fixture.storeOutput(&.{ "rev-parse", "refs/fx/sessions/s1/w" }));
    try std.testing.expectEqualStrings(first, try fixture.storeOutput(&.{ "rev-parse", try repo.arena.print("{s}^", .{second}) }));
    try std.testing.expectEqualStrings("b", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:b.txt", .{first}) }));
    // The unreachable commit is gone at once, not after git's grace period.
    const probe = try repo.run(repo.root, try repo.plainArgv(&.{ "--git-dir", fixture.store.git_dir, "cat-file", "-e", orphan }), .plain);
    try std.testing.expect(probe.term == .exited and probe.term.exited != 0);
}

test "safe git capture store gc_locked prunes what predates the locks and keeps what a capture wrote after" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    _ = try fixture.ok(.{ .read_tree = head });
    const tree = try fixture.ok(.write_tree);
    const kept = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "kept\n", .unix_seconds = 1 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = kept, .old = null } });
    // Two commits no ref names: one written long before the locks, one a
    // capture wrote after them and has not named yet.
    const locked_unix = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const old = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "old\n", .unix_seconds = 2 } });
    const fresh = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "fresh\n", .unix_seconds = 3 } });
    const long_ago: std.Io.Timestamp = .{ .nanoseconds = @as(i96, locked_unix - 3600) * std.time.ns_per_s };
    const old_path = try repo.arena.print("{s}/objects/{s}/{s}", .{ fixture.store.git_dir, old[0..2], old[2..] });
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, old_path, .{ .access_timestamp = .{ .new = long_ago }, .modify_timestamp = .{ .new = long_ago } });

    _ = try fixture.ok(.{ .gc_locked = .{ .locked_unix = locked_unix } });
    _ = try fixture.storeOutput(&.{ "cat-file", "-e", kept });
    _ = try fixture.storeOutput(&.{ "cat-file", "-e", fresh });
    const probe = try repo.run(repo.root, try repo.plainArgv(&.{ "--git-dir", fixture.store.git_dir, "cat-file", "-e", old }), .plain);
    try std.testing.expect(probe.term == .exited and probe.term.exited != 0);
}

test "safe git capture store repack packs what refs reach, keeps every other object and runs no planted program" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    // Programs a repack could start: hooks, an fsmonitor, auto gc and
    // maintenance, and a pack-objects hook.
    const hooks = try repo.path("global-hooks");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, hooks);
    for ([_][]const u8{ "pre-auto-gc", "post-index-change", "reference-transaction" }) |hook| {
        try repo.writeExecutable(try std.Io.Dir.path.join(repo.arena, &.{ hooks, hook }));
    }
    try repo.write("home/.gitconfig", try repo.arena.print(
        "[core]\n\thooksPath = {s}\n\tfsmonitor = {s}\n[gc]\n\tauto = 1\n\tautoDetach = false\n[maintenance]\n\tauto = true\n[uploadpack]\n\tpackObjectsHook = {s}\n",
        .{ hooks, repo.sentinel, repo.sentinel },
    ));
    _ = try fixture.ok(.{ .read_tree = head });
    try repo.write("repo/b.txt", "b\n");
    _ = try fixture.ok(.{ .add_remove = &.{"b.txt"} });
    const kept_tree = try fixture.ok(.write_tree);
    const first = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = null, .message = "one\n", .unix_seconds = 1 } });
    const second = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = first, .message = "two\n", .unix_seconds = 2 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = second, .old = null } });
    // A commit no ref reaches, as a capture writes before it moves its ref.
    const orphan = try fixture.ok(.{ .commit_tree = .{ .tree = kept_tree, .parent = second, .message = "orphan\n", .unix_seconds = 3 } });
    const loose = struct {
        fn path(fixture_value: StoreFixture, oid: []const u8) ![]const u8 {
            return fixture_value.repo.arena.print("{s}/objects/{s}/{s}", .{ fixture_value.store.git_dir, oid[0..2], oid[2..] });
        }
    }.path;
    std.Io.Dir.accessAbsolute(std.testing.io, try loose(fixture, second), .{}) catch return error.TestUnexpectedResult;
    _ = try repo.runs();

    _ = try fixture.ok(.repack);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    // The ref's chain is now in a pack, and its loose copies are gone.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, try loose(fixture, second), .{}));
    try std.testing.expect(std.mem.find(u8, try fixture.storeOutput(&.{ "count-objects", "-v" }), "in-pack: 0\n") == null);
    try std.testing.expectEqualStrings(second, try fixture.storeOutput(&.{ "rev-parse", "refs/fx/sessions/s1/w" }));
    try std.testing.expectEqualStrings(first, try fixture.storeOutput(&.{ "rev-parse", try repo.arena.print("{s}^", .{second}) }));
    try std.testing.expectEqualStrings("b", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:b.txt", .{first}) }));
    // Nothing was pruned: the unreachable commit stays, packed with the rest.
    _ = try fixture.storeOutput(&.{ "cat-file", "-e", orphan });
    // The store holds the ref's chain itself, without its alternates.
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, try repo.path("store.git/objects/info/alternates"));
    _ = try fixture.storeOutput(&.{ "fsck", "--connectivity-only", "--no-dangling", "--no-progress" });
}

test "safe git capture index clears inherited flags and takes recorded entries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const old_blob = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD:a.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--assume-unchanged", "a.txt" });
    try repo.write("repo/a.txt", "two\n");
    // Same size as "one\n": a time far from the index entry's makes git read
    // the file again even when both writes fall in one second, as the
    // index copy here does not keep the user's index time.
    const far: std.Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s } };
    try std.Io.Dir.cwd().setTimestamps(std.testing.io, try repo.path("repo/a.txt"), .{ .access_timestamp = far, .modify_timestamp = far });
    const fixture = try StoreFixture.init(repo);
    // The capture starts from a copy of the user's index, flags included.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = fixture.store.index_file, .data = try readFixtureFile(repo, "repo/.git/index") });

    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const stale = try fixture.ok(.write_tree);
    try std.testing.expectEqualStrings("one", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:a.txt", .{stale}) }));

    _ = try fixture.ok(.{ .clear_flag = .{ .flag = .assume_unchanged, .paths = &.{"a.txt"} } });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    _ = try fixture.ok(.{ .index_info = &.{.{ .mode = .file, .oid = old_blob, .path = "out/sparse.txt" }} });
    const tree = try fixture.ok(.write_tree);
    try std.testing.expectEqualStrings("two", try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:a.txt", .{tree}) }));
    try std.testing.expectEqualStrings(old_blob, try fixture.storeOutput(&.{ "rev-parse", try repo.arena.print("{s}:out/sparse.txt", .{tree}) }));
    // The user's own index still has the flag.
    try std.testing.expect(std.mem.startsWith(u8, try repo.plainOutput(repo.repo, &.{ "ls-files", "-v", "a.txt" }), "h "));

    // skip-worktree needs its own command: git applies only the first of the
    // two clearing options to each path.
    try repo.plain(repo.repo, &.{ "update-index", "--no-assume-unchanged", "a.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--skip-worktree", "a.txt" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = fixture.store.index_file, .data = try readFixtureFile(repo, "repo/.git/index") });
    try std.testing.expect(std.mem.startsWith(u8, try fixture.ok(.list_index), "S "));
    _ = try fixture.ok(.{ .clear_flag = .{ .flag = .skip_worktree, .paths = &.{"a.txt"} } });
    try std.testing.expect(std.mem.startsWith(u8, try fixture.ok(.list_index), "H "));

    // A path on disk survives `add_remove` but not `force_remove`.
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    try std.testing.expect(std.mem.find(u8, try fixture.ok(.list_index), "\ta.txt") != null);
    _ = try fixture.ok(.{ .force_remove = &.{"a.txt"} });
    try std.testing.expect(std.mem.find(u8, try fixture.ok(.list_index), "\ta.txt") == null);
}

test "safe git lists a repository without running its programs, within an output bound" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/b.txt", "b\n");
    try repo.plain(repo.repo, &.{ "add", "b.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--assume-unchanged", "a.txt" });
    try repo.plain(repo.repo, &.{ "update-index", "--skip-worktree", "b.txt" });
    try repo.write("repo/.gitignore", "ignored\n");
    try repo.write("repo/ignored", "x\n");
    try repo.write("repo/new file", "n\n");
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.write("repo/a.txt", "ten\n");
    const ready = try repo.ready(repo.repo);
    _ = try repo.runs();

    var env = try repo.childEnvironment(.{ .safe = null });
    const tracked = try expectOk(try listRepositoryWith(repo.arena, ready, repo.repo, .tracked, null, .{}, &env));
    try std.testing.expect(std.mem.find(u8, tracked, "h 100644 ") != null);
    try std.testing.expect(std.mem.find(u8, tracked, "S 100644 ") != null);
    env = try repo.childEnvironment(.{ .safe = null });
    const untracked = try expectOk(try listRepositoryWith(repo.arena, ready, repo.repo, .untracked, null, .{}, &env));
    var names: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, untracked, 0);
    while (entries.next()) |name| if (name.len > 0) try names.append(repo.arena, name);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings(".gitignore", names.items[0]);
    try std.testing.expectEqualStrings("new file", names.items[1]);
    env = try repo.childEnvironment(.{ .safe = null });
    try expectFailure(.output_too_large, try listRepositoryWith(repo.arena, ready, repo.repo, .tracked, null, .{ .max_stdout = 8 }, &env));
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // From a subdirectory the listing still covers the whole worktree, with
    // paths relative to its root.
    try repo.write("repo/sub/deep.txt", "d\n");
    const sub = try repo.path("repo/sub");
    env = try repo.childEnvironment(.{ .safe = null });
    const from_sub = try expectOk(try listRepositoryWith(repo.arena, try repo.ready(sub), sub, .untracked, null, .{}, &env));
    try std.testing.expect(std.mem.find(u8, from_sub, "sub/deep.txt\x00") != null);
    try std.testing.expect(std.mem.find(u8, from_sub, "new file\x00") != null);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // Control: plain git runs the repository's fsmonitor.
    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "status", "--short" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

test "safe git capture store fails instead of dropping a path git refuses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    // `git~1` is the NTFS short name of `.git`; git refuses it on every
    // platform (core.protectNTFS) but exits 0.
    try repo.write("repo/git~1/a", "x\n");
    try std.testing.expect(repo_path.isValid("git~1/a"));
    _ = try fixture.ok(.{ .read_tree = head });
    try expectFailure(.path_rejected, try fixture.run(.{ .add_remove = &.{ "a.txt", "git~1/a" } }, .{ .safe = null }, .{}));
}

test "safe git capture store follows the repository object format" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const wide = try repo.path("wide");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, wide);
    try repo.plain(wide, &.{ "init", "-q", "--template=", "--object-format=sha256", "-b", "main" });
    try repo.write("wide/a.txt", "one\n");
    try repo.plain(wide, &.{ "add", "a.txt" });
    try repo.commit(wide);
    const head = try repo.plainOutput(wide, &.{ "rev-parse", "HEAD" });
    try std.testing.expectEqual(@as(usize, 64), head.len);

    const fixture = try StoreFixture.initFormat(repo, .sha256, "wide");
    try repo.write("wide/a.txt", "two\n");
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    try repo.plain(wide, &.{ "add", "-A" });
    try std.testing.expectEqualStrings(try repo.plainOutput(wide, &.{"write-tree"}), tree);
}

test "safe git capture store records the user's file mode setting, not git's default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    try repo.plain(repo.repo, &.{ "config", "core.fileMode", "false" });
    // Permissions apply only when a file is created, so recreate it.
    const file = try repo.path("repo/a.txt");
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, file);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "one\n", .flags = .{ .permissions = .fromMode(0o755) } });
    var fixture = try StoreFixture.init(repo);

    // Without the setting the store records the executable bit the user's git ignores.
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const unconverted = try fixture.ok(.write_tree);
    try std.testing.expect(std.mem.startsWith(u8, try fixture.storeOutput(&.{ "ls-tree", unconverted, "a.txt" }), "100755"));

    fixture.store.conversions = .{ .file_mode = false };
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{"a.txt"} });
    const tree = try fixture.ok(.write_tree);
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &.{"write-tree"}), tree);
}

test "safe git capture store uses a trusted global LFS filter and fails when a required one is missing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    const fake_lfs = try repo.path("fake-lfs.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = fake_lfs,
        .data = "#!/bin/sh\ncat > /dev/null\nprintf 'version https://git-lfs.github.com/spec/v1\\noid sha256:0\\nsize 4\\n'\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try repo.write("repo/.gitattributes", "big.bin filter=lfs\n");
    try repo.write("repo/big.bin", "data");
    try repo.write("home/.gitconfig", try repo.arena.print("[filter \"lfs\"]\n\tclean = {s}\n\trequired = true\n", .{fake_lfs}));
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{ ".gitattributes", "big.bin" } });
    const tree = try fixture.ok(.write_tree);
    try std.testing.expect(std.mem.startsWith(u8, try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:big.bin", .{tree}) }), "version https://git-lfs"));
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &.{"write-tree"}), tree);

    // A required filter that resolves nowhere on the capture PATH fails the
    // capture visibly instead of storing unfiltered content.
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = fx-missing-lfs clean -- %f\n\trequired = true\n");
    try repo.write("repo/big.bin", "more");
    try expectFailure(.exited_nonzero, try fixture.run(.{ .add_remove = &.{"big.bin"} }, .{ .safe = null }, .{}));
}

test "safe git capture store starts nothing once a shared deadline has passed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const fixture = try StoreFixture.init(repo);
    const io = std.testing.io;
    const past: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    // An executable that cannot start tells a spawn attempt (`spawn_failed`)
    // apart from a run that never started (`timeout`).
    var unstartable = fixture;
    unstartable.ready = .{ .executable = try repo.path("no-such-git") };
    try expectFailure(.timeout, try unstartable.run(.{ .add_remove = &.{"a.txt"} }, .{ .safe = null }, .{ .deadline = past }));
    var scratch = try std.Io.Dir.openDirAbsolute(io, fixture.store.scratch_dir, .{ .iterate = true });
    defer scratch.close(io);
    var entries = scratch.iterate();
    try std.testing.expect(try entries.next(io) == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io, try repo.path("capture-index"), .{}));
}

test "safe git capture PATH covers the directories trusted for git itself" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var dirs = std.mem.splitScalar(u8, capture_path, ':');
    var count: usize = 0;
    while (dirs.next()) |dir| : (count += 1) try std.testing.expect(std.Io.Dir.path.isAbsolute(dir));
    try std.testing.expectEqual(@as(usize, 6), count);
    for ([_][]const u8{ "/usr/bin/git", "/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git", "/opt/local/bin/git", "/run/current-system/sw/bin/git" }) |git| {
        const dir = std.Io.Dir.path.dirname(git).?;
        var found = false;
        var it = std.mem.splitScalar(u8, capture_path, ':');
        while (it.next()) |entry| found = found or std.mem.eql(u8, entry, dir);
        try std.testing.expect(found);
    }
}

test "safe git capture store runs a real git-lfs installed where git is trusted" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const lfs_installed = for ([_][]const u8{ "/usr/bin/git-lfs", "/bin/git-lfs", "/opt/homebrew/bin/git-lfs", "/usr/local/bin/git-lfs" }) |candidate| {
        _ = std.Io.Dir.cwd().statFile(std.testing.io, candidate, .{}) catch continue;
        break true;
    } else false;
    if (!lfs_installed) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    // The filter is named by bare command, as `git lfs install` writes it.
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\tsmudge = git-lfs smudge -- %f\n\tprocess = git-lfs filter-process\n\trequired = true\n");
    try repo.write("repo/.gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n");
    try repo.write("repo/big.bin", "large content\n");
    // A cold git-lfs start can pass the default 2 s on a loaded machine.
    _ = try expectOk(try fixture.run(.{ .read_tree = head }, .{ .safe = null }, .{ .timeout_ms = 10_000 }));
    _ = try expectOk(try fixture.run(.{ .add_remove = &.{ ".gitattributes", "big.bin" } }, .{ .safe = null }, .{ .timeout_ms = 10_000 }));
    const tree = try expectOk(try fixture.run(.write_tree, .{ .safe = null }, .{ .timeout_ms = 10_000 }));
    const blob = try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:big.bin", .{tree}) });
    try std.testing.expect(std.mem.startsWith(u8, blob, "version https://git-lfs.github.com/spec/v1"));
}

test "safe git reads repository facts as data, without running its programs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.plain(repo.repo, &.{ "config", "core.fsmonitor", repo.sentinel });
    try repo.plain(repo.repo, &.{ "config", "core.autocrlf", "input" });
    try repo.plain(repo.repo, &.{ "config", "core.fileMode", "false" });
    try repo.plain(repo.repo, &.{ "config", "core.splitIndex", "yes" });
    try repo.write("repo/a.txt", "ten\n");
    const ready = try repo.ready(repo.repo);
    _ = try repo.runs();
    var env = try repo.childEnvironment(.{ .safe = null });
    const facts = try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env));
    try std.testing.expectEqualStrings(try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" }), facts.head.?);
    try std.testing.expectEqualStrings(repo.repo, facts.work_tree);
    try std.testing.expectEqualStrings(try repo.path("repo/.git"), facts.git_dir);
    try std.testing.expectEqualStrings(try repo.path("repo/.git"), facts.common_dir);
    try std.testing.expectEqual(ObjectFormat.sha1, facts.object_format);
    try std.testing.expect(facts.split_index);
    try std.testing.expect(!facts.sparse_index);
    try std.testing.expectEqual(false, facts.conversions.file_mode.?);
    try std.testing.expect(facts.conversions.autocrlf.? == .input);
    try std.testing.expect(facts.conversions.eol == null);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // An unborn repository has no HEAD but still reports its format.
    const unborn = try repo.path("unborn");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, unborn);
    try repo.plain(unborn, &.{ "init", "-q", "--template=", "-b", "main" });
    env = try repo.childEnvironment(.{ .safe = null });
    const empty = try expectFacts(try repositoryFactsWith(repo.arena, try repo.ready(unborn), unborn, .{}, &env));
    try std.testing.expect(empty.head == null);
}

test "safe git lists which paths a commit's tree holds, matching them literally" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    // `a*` holds a wildcard, so a pattern match would also find `ab`.
    try repo.write("repo/a*", "star\n");
    try repo.write("repo/ab", "ab\n");
    try repo.write("repo/d/.env", "SECRET=1\n");
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try repo.commit(repo.repo);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const ready = try repo.ready(repo.repo);
    const found = (try pathsInTree(repo.arena, ready, repo.repo, head, &.{ "a*", "d/.env", "missing" }, .{})).?;
    try std.testing.expectEqual(@as(usize, 2), found.len);
    for ([_][]const u8{ "a*", "d/.env" }) |path| {
        var listed = false;
        for (found) |name| listed = listed or std.mem.eql(u8, name, path);
        try std.testing.expect(listed);
    }
    for (found) |name| try std.testing.expect(!std.mem.eql(u8, name, "ab"));
    const none = (try pathsInTree(repo.arena, ready, repo.repo, head, &.{}, .{})).?;
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "safe git lists a commit's paths across batches when the names exceed one command line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    try repo.write("repo/a*", "star\n");
    try repo.write("repo/d/.env", "SECRET=1\n");
    try repo.plain(repo.repo, &.{ "add", "-A" });
    try repo.commit(repo.repo);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const ready = try repo.ready(repo.repo);
    // 3000 missing paths, each 40 'x' characters after `missing/<i>/`,
    // together exceed one 64 KiB command line, so the listing batches.
    var paths: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        try paths.append(repo.arena, try repo.arena.print("missing/{d}/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.pem", .{i}));
    }
    try paths.append(repo.arena, "a*");
    try paths.append(repo.arena, "d/.env");
    const found = (try pathsInTree(repo.arena, ready, repo.repo, head, paths.items, .{})).?;
    try std.testing.expectEqual(@as(usize, 2), found.len);
    for ([_][]const u8{ "a*", "d/.env" }) |path| {
        var listed = false;
        for (found) |name| listed = listed or std.mem.eql(u8, name, path);
        try std.testing.expect(listed);
    }
}

test "safe git repository facts never start a lazy fetch from a repository's promisor remote" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    // A partially cloned repository names its own fetch program. The script
    // exits 1, so a fetch that starts fails instead of hanging.
    const fetch_program = try repo.path("fetch.sh");
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = fetch_program,
        .data = try repo.arena.print("#!/bin/sh\necho ran >> '{s}'\nexit 1\n", .{repo.log}),
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try repo.plain(repo.repo, &.{ "config", "core.repositoryformatversion", "1" });
    try repo.plain(repo.repo, &.{ "config", "extensions.partialClone", "origin" });
    try repo.plain(repo.repo, &.{ "config", "remote.origin.url", try repo.arena.print("file://{s}", .{try repo.path("missing.git")}) });
    try repo.plain(repo.repo, &.{ "config", "remote.origin.promisor", "true" });
    try repo.plain(repo.repo, &.{ "config", "remote.origin.uploadpack", fetch_program });
    // HEAD names a commit the repository lacks, which is the state a promisor
    // remote exists to repair.
    try repo.write("repo/.git/refs/heads/main", "1111111111111111111111111111111111111111\n");
    _ = try repo.runs();
    var env = try repo.childEnvironment(.{ .safe = null });
    const result = try repositoryFactsWith(repo.arena, try repo.ready(repo.repo), repo.repo, .{}, &env);
    try std.testing.expect(result == .failed);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // Control: plain git in the same repository does start the fetch.
    _ = try repo.run(repo.repo, try repo.plainArgv(&.{ "rev-parse", "--verify", "-q", "HEAD^{commit}" }), .plain);
    try std.testing.expect(try repo.runs() > 0);
}

fn expectFacts(result: FactsResult) !RepositoryFacts {
    return switch (result) {
        .ok => |facts| facts,
        .failed => |failure| {
            std.debug.print("repository facts failed: {s}\n", .{@tagName(failure)});
            return error.TestUnexpectedFailure;
        },
    };
}

test "safe git repository facts read booleans as git does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    // git reads any non-zero integer as true.
    const cases = [_]struct { value: []const u8, expected: bool }{
        .{ .value = "10", .expected = true },
        .{ .value = "-1", .expected = true },
        .{ .value = "On", .expected = true },
        .{ .value = "0", .expected = false },
        .{ .value = "", .expected = false },
    };
    for (cases) |case| {
        try repo.plain(repo.repo, &.{ "config", "core.splitIndex", case.value });
        try std.testing.expectEqualStrings(if (case.expected) "true" else "false", try repo.plainOutput(repo.repo, &.{ "config", "--type=bool", "core.splitIndex" }));
        var env = try repo.childEnvironment(.{ .safe = null });
        const facts = try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env));
        try std.testing.expectEqual(case.expected, facts.split_index);
    }
    // A key with no `=` is true.
    try repo.write("repo/.git/config", "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\tsplitIndex\n");
    var env = try repo.childEnvironment(.{ .safe = null });
    try std.testing.expect((try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env))).split_index);
}

test "safe git repository facts report why git could not read the repository" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    var env = try repo.childEnvironment(.{ .safe = null });
    const past: std.Io.Clock.Timestamp = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    try std.testing.expectEqual(FactsFailure.timeout, (try repositoryFactsWith(repo.arena, ready, repo.repo, .{ .deadline = past }, &env)).failed);
    var missing = ready;
    missing.executable = try repo.path("no-such-git");
    try std.testing.expectEqual(FactsFailure.spawn_failed, (try repositoryFactsWith(repo.arena, missing, repo.repo, .{}, &env)).failed);
}

test "safe git repository facts fail when HEAD is broken instead of reporting unborn" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    const commit = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const tree = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD^{tree}" });
    const blob = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD:a.txt" });
    try std.testing.expectEqualStrings("refs/heads/main", try repo.plainOutput(repo.repo, &.{ "symbolic-ref", "HEAD" }));

    const Case = struct { file: []const u8, data: []const u8 };
    const cases = [_]Case{
        // The branch exists but names an object the repository lacks.
        .{ .file = "repo/.git/refs/heads/main", .data = "1111111111111111111111111111111111111111\n" },
        // The branch file is corrupt.
        .{ .file = "repo/.git/refs/heads/main", .data = "garbage\n" },
        // The branch exists but names a tree.
        .{ .file = "repo/.git/refs/heads/main", .data = try repo.arena.print("{s}\n", .{tree}) },
        // HEAD is detached at a tree, then at a blob.
        .{ .file = "repo/.git/HEAD", .data = try repo.arena.print("{s}\n", .{tree}) },
        .{ .file = "repo/.git/HEAD", .data = try repo.arena.print("{s}\n", .{blob}) },
    };
    for (cases) |case| {
        try repo.write("repo/.git/HEAD", "ref: refs/heads/main\n");
        try repo.write("repo/.git/refs/heads/main", try repo.arena.print("{s}\n", .{commit}));
        try repo.write(case.file, case.data);
        var env = try repo.childEnvironment(.{ .safe = null });
        try std.testing.expectEqual(FactsFailure.head_unreadable, (try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env)).failed);
    }

    // A symbolic HEAD to a branch that does not exist is unborn, even with
    // other branches present.
    try repo.write("repo/.git/refs/heads/main", try repo.arena.print("{s}\n", .{commit}));
    try repo.write("repo/.git/HEAD", "ref: refs/heads/next\n");
    var env = try repo.childEnvironment(.{ .safe = null });
    const unborn = try expectFacts(try repositoryFactsWith(repo.arena, ready, repo.repo, .{}, &env));
    try std.testing.expect(unborn.head == null);
}

test "safe git repository facts report a timeout during the unborn check, not an unreadable HEAD" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const ready = try repo.ready(repo.repo);
    // HEAD is unborn, so `rev-parse --verify HEAD^{commit}` exits nonzero and
    // the unborn check runs.
    try repo.write("repo/.git/HEAD", "ref: refs/heads/next\n");
    // Each stand-in runs the real git, but stalls on one of the unborn
    // check's two runs: `symbolic-ref`, then the branch's `rev-parse`.
    const stalls = [_][]const u8{ "symbolic-ref", "refs/heads/next" };
    for (stalls, 0..) |stall_on, index| {
        const stalling = try repo.path(try repo.arena.print("stalling-git-{d}.sh", .{index}));
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{
            .sub_path = stalling,
            .data = try repo.arena.print(
                "#!/bin/sh\nfor arg in \"$@\"; do\n  if [ \"$arg\" = '{s}' ]; then exec /bin/sleep 5; fi\ndone\nexec '{s}' \"$@\"\n",
                .{ stall_on, ready.executable },
            ),
            .flags = .{ .permissions = .fromMode(0o755) },
        });
        var stalled = ready;
        stalled.executable = stalling;
        var env = try repo.childEnvironment(.{ .safe = null });
        const started = io_mod.milliTimestamp();
        try std.testing.expectEqual(FactsFailure.timeout, (try repositoryFactsWith(repo.arena, stalled, repo.repo, .{ .timeout_ms = 500 }, &env)).failed);
        try std.testing.expect(io_mod.milliTimestamp() - started < 4000);
    }
}

test "safe git capture store resolves refs and lists its own index" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    const fixture = try StoreFixture.init(repo);
    try std.testing.expectEqualStrings("", try fixture.ok(.{ .resolve_ref = "refs/fx/sessions/s1/w" }));
    _ = try fixture.ok(.{ .read_tree = head });
    const listed = try fixture.ok(.list_index);
    try std.testing.expect(std.mem.startsWith(u8, listed, "H 100644 "));
    try std.testing.expect(std.mem.endsWith(u8, listed, "\ta.txt\x00") or std.mem.endsWith(u8, listed, "\ta.txt"));
    const tree = try fixture.ok(.write_tree);
    const commit = try fixture.ok(.{ .commit_tree = .{ .tree = tree, .parent = null, .message = "capture\n", .unix_seconds = 1 } });
    _ = try fixture.ok(.{ .update_ref = .{ .ref = "refs/fx/sessions/s1/w", .new = commit, .old = null } });
    try std.testing.expectEqualStrings(commit, try fixture.ok(.{ .resolve_ref = "refs/fx/sessions/s1/w" }));
}

test "safe git capture store finds a filter named by bare command on the route's PATH" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const head = try repo.plainOutput(repo.repo, &.{ "rev-parse", "HEAD" });
    // A stand-in for a git-lfs that a package manager put on the trusted
    // PATH, named by bare command as `git lfs install` writes it.
    const bin = try repo.path("trusted-bin");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, bin);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = try std.Io.Dir.path.join(repo.arena, &.{ bin, "git-lfs" }),
        .data = "#!/bin/sh\ncat > /dev/null\nprintf 'version https://git-lfs.github.com/spec/v1\\noid sha256:1\\nsize 4\\n'\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    var fixture = try StoreFixture.init(repo);
    fixture.path = try repo.arena.print("{s}:{s}", .{ bin, capture_path });
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n\trequired = true\n");
    try repo.write("repo/.gitattributes", "*.bin filter=lfs\n");
    try repo.write("repo/big.bin", "data");
    _ = try fixture.ok(.{ .read_tree = head });
    _ = try fixture.ok(.{ .add_remove = &.{ ".gitattributes", "big.bin" } });
    const tree = try fixture.ok(.write_tree);
    const blob = try fixture.storeOutput(&.{ "cat-file", "-p", try repo.arena.print("{s}:big.bin", .{tree}) });
    try std.testing.expect(std.mem.startsWith(u8, blob, "version https://git-lfs.github.com/spec/v1\noid sha256:1"));
}

test "safe git preparation within a passed deadline refuses instead of running on" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena_state.allocator(), tmp.dir);
    const io = std.testing.io;
    try std.testing.expect(try prepare(repo.arena, repo.repo) == .ready);
    const past: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    try std.testing.expectEqual(Refusal.timed_out, (try prepareWithin(repo.arena, repo.repo, .{ .deadline = past })).refused);
    // The version check, too, when its answer is not cached yet.
    {
        version_lock.lockUncancelable(io);
        defer version_lock.unlock(io);
        cached_version = null;
    }
    try std.testing.expectEqual(Refusal.timed_out, (try prepareWithin(repo.arena, repo.repo, .{ .deadline = past })).refused);
    // A version check cut off at the deadline leaves no answer to reuse.
    try std.testing.expect(cached_version == null);
}

test "safe git index listings refuse records that are not git's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const oid = "0123456789abcdef0123456789abcdef01234567";
    for ([_][]const u8{
        "H 100644 " ++ oid ++ " 0 extra\ta\x00",
        "H 100644 " ++ oid ++ "\ta\x00",
        "HH 100644 " ++ oid ++ " 0\ta\x00",
        "H 100600 " ++ oid ++ " 0\ta\x00",
        "H 100644 " ++ oid ++ " 0\t\x00",
        "H 100644 " ++ oid ++ " 0 a\x00",
    }) |listing| try std.testing.expectError(error.Malformed, parseStageListing(arena, listing));
    const entries = try parseStageListing(arena, "s 100755 " ++ oid ++ " 0\tbin/run\x00M 160000 " ++ oid ++ " 1\tsub\x00M 160000 " ++ oid ++ " 2\tsub\x00");
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(entries[0].mode == .executable and entries[0].skip_worktree and entries[0].assume_unchanged);
    try std.testing.expect(entries[1].mode == .gitlink and !entries[1].skip_worktree);
}

fn expectStringSet(actual: []const []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected) |want| {
        for (actual) |have| {
            if (std.mem.eql(u8, have, want)) break;
        } else return error.TestExpectedEqual;
    }
}

fn checkCollectConfigOom(
    alloc: Allocator,
    dirs: RepoDirs,
    scoped_listing: []const u8,
    local_listing: []const u8,
) !void {
    const Mock = struct {
        scoped: []const u8,
        local: []const u8,
        use_scope: bool,
        calls: usize = 0,
        fn run(ctx: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            defer self.calls += 1;
            if (self.use_scope) return .{ .exited = .{ .code = 0, .stdout = self.scoped } };
            return .{ .exited = .{ .code = 0, .stdout = if (self.calls == 0) "hook.pre.command\x00" else self.local } };
        }
    };
    for ([_]bool{ true, false }) |use_scope| {
        var mock: Mock = .{ .scoped = scoped_listing, .local = local_listing, .use_scope = use_scope };
        const checks: CheckRunner = .{ .context = &mock, .run = Mock.run };
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const res = try collectConfigNames(arena_state.allocator(), "/usr/bin/git", dirs.worktree_root.?, dirs, use_scope, checks);
        try std.testing.expect(res == .ok);
    }
}

test "git config null byte prepares direct safe git across scoped and 2.25 paths" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena, tmp.dir);
    try std.testing.expect(!try repoConfigHasNullByte(arena, repo.repo));

    // Name extraction and override safety helpers.
    try std.testing.expect(hasUnsafeOverrideByte("a=b"));
    try std.testing.expect(hasUnsafeOverrideByte("z\x00"));
    try std.testing.expect(!hasUnsafeOverrideByte(""));
    try std.testing.expect(!hasUnsafeOverrideByte("clean"));
    try std.testing.expectEqual(@as(usize, 1), (try parseHookNames(arena, "hook..command\x00")).names.len);
    try std.testing.expectEqual(HookNames.unsupported, try parseHookNames(arena, "hook.a=b.command\x00"));
    try std.testing.expectEqualStrings("", extractFilterName("filter..clean").name);
    try std.testing.expectEqualStrings("MyDriver", extractFilterName("filter.MyDriver.Clean").name);
    try std.testing.expectEqual(ExtractedName.none, extractFilterName("filter.clean"));
    try std.testing.expectEqual(ExtractedName.unsupported, extractFilterName("filter.a=b.clean"));
    try std.testing.expectEqual(ExtractedName.unsupported, extractFilterName("filter.z\x00.clean"));
    try std.testing.expectEqualStrings("", extractHookName("hook.command").name);
    try std.testing.expectEqualStrings("", extractHookName("hook..Command").name);

    // Runner that isolates HOME/GIT_CONFIG_GLOBAL to `repo.home` and records every argv.
    const RecordingRunner = struct {
        repo: *const SentinelRepo,
        git_bin: []const u8,
        fake_version: ?[]const u8 = null,
        calls: std.ArrayList([]const []const u8) = .empty,

        fn run(ctx: ?*const anyopaque, alloc: Allocator, argv: []const []const u8, cwd: []const u8, output_limit: usize) CheckError!CheckOutput {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            const copy = try self.repo.arena.dupe([]const u8, argv);
            try self.calls.append(self.repo.arena, copy);
            if (self.fake_version) |ver| {
                if (argv.len == 2 and std.mem.eql(u8, argv[1], "--version")) return .{ .exited = .{ .code = 0, .stdout = ver } };
            }
            var real_argv = try alloc.dupe([]const u8, argv);
            real_argv[0] = self.git_bin;
            var env = try self.repo.childEnvironment(.{ .safe = null });
            const res = std.process.run(alloc, std.testing.io, .{
                .argv = real_argv,
                .cwd = .{ .path = cwd },
                .environ_map = &env,
                .stdout_limit = .limited(output_limit),
                .stderr_limit = .limited(output_limit),
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed,
            };
            return switch (res.term) {
                .exited => |code| .{ .exited = .{ .code = code, .stdout = res.stdout } },
                else => .failed,
            };
        }

        fn sawArg(self: *const @This(), needle: []const u8) bool {
            for (self.calls.items) |argv| {
                for (argv) |arg| {
                    if (std.mem.eql(u8, arg, needle)) return true;
                }
            }
            return false;
        }

        fn checkRunner(self: *@This()) CheckRunner {
            return .{ .context = self, .run = run };
        }
    };

    // Global symlinked `.gitconfig` with a trusted `lfs` filter must remain untouched and allowed.
    try repo.write("dotfiles/gitconfig", "[filter \"lfs\"]\n\tclean = cat\n\trequired = true\n");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("dotfiles/gitconfig"), try repo.path("home/.gitconfig"), .{});

    const git_dir = try repo.path("repo/.git");
    const dirs: RepoDirs = .{ .worktree_root = repo.repo, .git_dir = git_dir, .common_dir = git_dir };

    // Comment null byte + normal filter + `required = true`,
    // quoted header null bytes, backslash-escaped null byte, empty filter name, embedded null byte,
    // and subdirectory relative origin.
    try repo.write("repo/.git/info/attributes", "a.txt filter=x\n");
    try repo.write("repo/.git/inc.cfg", "[filter \"x.clean\x00\"]\n\ta = /bin/true\n[filter \"y.clean\\\x00\"]\n\ta = /bin/true\n[filter \".clean\x00\"]\n\ta = /bin/true\n");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/.git/config",
        .data = try arena.print("# note\x00\n[filter \"x\"]\n\tclean = {s}\n\trequired = true\n[filter \"z\x00\"]\n\tclean = /bin/true\n[include]\n\tpath = inc.cfg\n", .{repo.sentinel}),
    });
    try std.testing.expect(try repoConfigHasNullByte(arena, repo.repo));
    const sub = try repo.path("repo/sub/dir");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub);

    for ([_]bool{ true, false }) |use_scope| {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, sub, dirs, use_scope, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{ "x", "y", "" });
        try std.testing.expect(rec.sawArg("core.fsmonitor=false"));
        if (!use_scope) {
            try std.testing.expect(!rec.sawArg("--worktree"));
            try std.testing.expect(!rec.sawArg("--get"));
        }
    }

    // `git status` with `required = true` succeeds with exit 0 and zero sentinel hits.
    var prep_rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
    const ready = (try prepareWith(arena, repo.repo, prep_rec.checkRunner())).ready;
    try expectStringSet(ready.filter_names, &.{ "x", "y", "" });
    try repo.write("repo/a.txt", "two\n");
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(arena, &argv, ready, .status);
    try argv.append(arena, "--short");
    const status_res = try repo.run(repo.repo, argv.items, .{ .safe = null });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, status_res.term);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // `filter.a=b.clean` still refuses with `.unsupported_filter_name` (even via null-byte header).
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = "[filter \"a=b.clean\x00\"]\n\ta = /bin/true\n" });
    for ([_]bool{ true, false }) |use_scope| {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        try std.testing.expectEqual(Refusal.unsupported_filter_name, (try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, rec.checkRunner())).refused);
    }

    // Symlinked local include file + null byte refuses with `.repo_config_unavailable`.
    try repo.write("outside.inc", "[core]\n\tbare = false\n");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside.inc"), try repo.path("repo/.git/linked.inc"), .{});
    for ([_][]const u8{
        "# note\x00\n[include]\n\tpath = linked.inc\n",
        "[include \"path\x00\"]\n\ta = linked.inc\n",
    }) |cfg| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = cfg });
        for ([_]bool{ true, false }) |use_scope| {
            var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
            try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, rec.checkRunner())).refused);
        }
    }

    // Symlinked directory inside `.git/` (both direct and via `symd/../config`) is refused.
    try repo.write("extdir/e.cfg", "[core]\n\tbare = false\n");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("extdir"), try repo.path("repo/.git/symd"), .{ .is_directory = true });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = "# note\x00\n[include]\n\tpath = symd/e.cfg\n" });
    for ([_]bool{ true, false }) |use_scope| {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, rec.checkRunner())).refused);
    }

    // Regular file include outside `.git` via `..` works; `symd/../` traversal is rejected.
    var origins = try OriginChecker.init(arena, dirs);
    try std.testing.expect((try origins.verify(arena, "file:.git/../../repo/.git/symd/e.cfg")) == null);
    try repo.write("top.cfg", "[core]\n\tbare = false\n");
    try std.testing.expect((try origins.verify(arena, "file:.git/../../top.cfg")) != null);
    try std.testing.expect((try origins.verify(arena, "stdin:")) == null);
    try std.testing.expect((try origins.verify(arena, "file:.git/config/")) == null);
    try std.testing.expect((try origins.verify(arena, "file:.git/config/.")) == null);
    try std.testing.expect((try origins.verify(arena, "file:.git/..")) == null);

    // F1: `..` climbing out of `.git` into a repo-root symlink dir, even when `../..`
    // would lexically collapse onto a decoy or outside regular file, is refused.
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try repo.path("extdir/sub"));
    try repo.write("target.inc", "[core]\n\tbare = false\n");
    try repo.write("repo/target.inc", "[core]\n\tbare = false\n");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("extdir"), try repo.path("repo/symdir"), .{ .is_directory = true });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = "# note\x00\n[include]\n\tpath = ../symdir/sub/../../target.inc\n" });
    for ([_]bool{ true, false }) |use_scope| {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, rec.checkRunner())).refused);
    }
    try std.testing.expect((try origins.verify(arena, "file:.git/../symdir/sub/../../target.inc")) == null);

    // F1 variant: symlinked final file outside the repository is refused.
    const outside_sym = try repo.path("outside-sym.inc");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside.inc"), outside_sym, .{});
    try std.testing.expect((try origins.verify(arena, try arena.print("file:{s}", .{outside_sym}))) == null);

    // F2: symlink-aliased root prefix (like `/tmp` -> `/private/tmp`) cannot skip `NOFOLLOW`
    // for `.git/symd/e.cfg`, while a clean regular file via that same alias prefix succeeds.
    const alias_root = try repo.path("alias-root");
    try std.Io.Dir.cwd().symLink(std.testing.io, repo.repo, alias_root, .{ .is_directory = true });
    const aliased_sym_cfg = try std.Io.Dir.path.join(arena, &.{ alias_root, ".git/symd/e.cfg" });
    const aliased_clean_cfg = try std.Io.Dir.path.join(arena, &.{ alias_root, ".git/config" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/.git/config",
        .data = try arena.print("# note\x00\n[include]\n\tpath = {s}\n", .{aliased_sym_cfg}),
    });
    for ([_]bool{ true, false }) |use_scope| {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, rec.checkRunner())).refused);
    }
    try std.testing.expectEqual(@as(?bool, true), try origins.verify(arena, try arena.print("file:{s}", .{aliased_clean_cfg})));
    // Relative `file:.git/config` under a symlinked parent dir succeeds, and
    // an absolute path through a symlinked ancestor directory catches `.git/symd`.
    const alias_parent = try repo.path("alias-parent");
    try std.Io.Dir.cwd().symLink(std.testing.io, repo.root, alias_parent, .{ .is_directory = true });
    try std.testing.expect((try origins.verify(arena, try arena.print("file:{s}/repo/.git/symd/e.cfg", .{alias_parent}))) == null);
    try std.testing.expectEqual(@as(?bool, true), try origins.verify(arena, try arena.print("file:{s}/repo/.git/config", .{alias_parent})));
    const alias_dirs: RepoDirs = .{
        .worktree_root = alias_root,
        .git_dir = try std.Io.Dir.path.join(arena, &.{ alias_root, ".git" }),
        .common_dir = try std.Io.Dir.path.join(arena, &.{ alias_root, ".git" }),
    };
    var alias_origins = try OriginChecker.init(arena, alias_dirs);
    try std.testing.expectEqual(@as(?bool, true), try alias_origins.verify(arena, "file:.git/config"));
    try std.testing.expect((try alias_origins.verify(arena, "file:.git/symd/e.cfg")) == null);

    // Malformed / truncated / unknown-scope NUL-separated listings and missing git_dir fail closed.
    const StaticRunner = struct {
        out: []const u8,
        fn run(ctx: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
            return .{ .exited = .{ .code = 0, .stdout = @as(*const @This(), @ptrCast(@alignCast(ctx.?))).out } };
        }
    };
    for ([_][]const u8{
        "local\x00file:.git/config",
        "local\x00file:.git/config\x00",
        "local\x00file:.git/config\x00a",
        "future\x00file:.git/config\x00core.bare\x00",
    }) |bad| {
        const sr: StaticRunner = .{ .out = bad };
        try std.testing.expectEqual(Refusal.hook_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, true, .{ .context = &sr, .run = StaticRunner.run })).refused);
    }
    const local_no_repo: StaticRunner = .{ .out = "local\x00file:.git/config\x00core.bare\x00" };
    try std.testing.expectEqual(Refusal.repository_mismatch, (try collectConfigNames(arena, repo.git, repo.repo, .{}, true, .{ .context = &local_no_repo, .run = StaticRunner.run })).refused);
    var dummy_filters: std.ArrayList([]const u8) = .empty;
    var dummy_include = false;
    for ([_][]const u8{ "file:.git/config", "file:.git/config\x00", "file:.git/config\x00a" }) |bad| {
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try parseOriginKeyListing(arena, bad, &origins, &dummy_filters, &dummy_include)).refused);
    }

    // 2.25 path: linked worktree with `extensions.worktreeConfig` OFF, `false`, `true` (missing),
    // `true` (present with null-byte filter), `true` (symlink), included-only, and garbage.
    const clean_cfg = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = clean_cfg });
    const wt = try repo.path("linked");
    try repo.plain(repo.repo, &.{ "worktree", "add", "-q", "-b", "wtb", wt });
    const wt_git_dir = try repo.path("repo/.git/worktrees/linked");
    const wt_dirs: RepoDirs = .{ .worktree_root = wt, .git_dir = wt_git_dir, .common_dir = git_dir };

    // OFF
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{});
        try std.testing.expect(!rec.sawArg("--worktree"));
        try std.testing.expect(!rec.sawArg("--get"));
    }
    // `false`
    try repo.plain(repo.repo, &.{ "config", "extensions.worktreeConfig", "false" });
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{});
        try std.testing.expect(rec.sawArg("--get"));
        try std.testing.expect(!rec.sawArg("--worktree"));
    }
    // `true`, missing `config.worktree`
    try repo.plain(repo.repo, &.{ "config", "extensions.worktreeConfig", "true" });
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{});
        try std.testing.expect(!rec.sawArg("--worktree"));
    }
    // `true`, present `config.worktree` with null-byte filter
    try repo.write("repo/.git/worktrees/linked/config.worktree", "[filter \"wt.clean\x00\"]\n\ta = /bin/true\n");
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{"wt"});
        try std.testing.expect(rec.sawArg("--worktree"));
    }
    // `true`, symlinked `config.worktree`
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try repo.path("repo/.git/worktrees/linked/config.worktree"));
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside.inc"), try repo.path("repo/.git/worktrees/linked/config.worktree"), .{});
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner())).refused);
    }
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try repo.path("repo/.git/worktrees/linked/config.worktree"));
    // `extensions.worktreeConfig = true` only inside an include is ignored on 2.25.
    try repo.write("repo/.git/ext.inc", "[extensions]\n\tworktreeConfig = true\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = clean_cfg ++ "[include]\n\tpath = ext.inc\n" });
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{});
        try std.testing.expect(!rec.sawArg("--get"));
        try std.testing.expect(!rec.sawArg("--worktree"));
    }
    // Invalid boolean value fails closed (either during `--list` repo setup or `--bool --get`).
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = clean_cfg ++ "[extensions]\n\tworktreeConfig = garbage\n" });
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const refused = (try collectConfigNames(arena, repo.git, wt, wt_dirs, false, rec.checkRunner())).refused;
        try std.testing.expect(refused == .repo_config_unavailable or refused == .hook_config_unavailable);
    }
    // Non-boolean or failing `--bool --get` on 2.25 fails closed as `.repo_config_unavailable`.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = clean_cfg });
    for ([_]?[]const u8{ null, "maybe\n" }) |get_reply| {
        const BoolMock = struct {
            reply: ?[]const u8,
            fn run(ctx: ?*const anyopaque, _: Allocator, call_argv: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
                const self: *const @This() = @ptrCast(@alignCast(ctx.?));
                for (call_argv) |arg| {
                    if (std.mem.eql(u8, arg, "--get")) {
                        return if (self.reply) |reply| .{ .exited = .{ .code = 0, .stdout = reply } } else .failed;
                    }
                    if (std.mem.eql(u8, arg, "--list")) {
                        for (call_argv) |a2| if (std.mem.eql(u8, a2, "--local")) return .{ .exited = .{ .code = 0, .stdout = "file:.git/config\x00extensions.worktreeconfig\x00" } };
                        return .{ .exited = .{ .code = 0, .stdout = "extensions.worktreeconfig\x00" } };
                    }
                }
                return .failed;
            }
        };
        const bm: BoolMock = .{ .reply = get_reply };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, false, .{ .context = &bm, .run = BoolMock.run })).refused);
    }
    // Version-gated dispatch via `prepareWith` switches to the 2.25 path for `2.25.1`.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = clean_cfg ++ "[filter \"v.clean\x00\"]\n\ta = /bin/true\n" });
    {
        const io = io_mod.getIo();
        version_lock.lockUncancelable(io);
        const saved = cached_version;
        cached_version = null;
        version_lock.unlock(io);
        defer {
            version_lock.lockUncancelable(io);
            cached_version = saved;
            version_lock.unlock(io);
        }
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git, .fake_version = "git version 2.25.1\n" };
        const prep225 = (try prepareWith(arena, repo.repo, rec.checkRunner())).ready;
        try expectStringSet(prep225.filter_names, &.{"v"});
        try std.testing.expect(!rec.sawArg("--show-scope"));
        try std.testing.expect(rec.sawArg("--local"));
    }

    // Allocation failures propagate cleanly during config collection.
    const scoped_sample = "global\x00file:/nonexistent/global\x00filter.lfs.clean\x00local\x00file:.git/config\x00filter.x.clean\x00local\x00file:.git/config\x00hook.h.command\x00";
    const local_sample = "file:.git/config\x00filter.x.clean\x00file:.git/config\x00filter..smudge\x00";
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkCollectConfigOom,
        .{ dirs, scoped_sample, local_sample },
    );

    // Missing `.git/config` on 2.25 skips `--local` without failing.
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try repo.path("repo/.git/config"));
    {
        var rec: RecordingRunner = .{ .repo = &repo, .git_bin = repo.git };
        const res = try collectConfigNames(arena, repo.git, repo.repo, dirs, false, rec.checkRunner());
        try expectStringSet(res.ok.filter_names, &.{});
        try std.testing.expect(!rec.sawArg("--local"));
    }

    // Mixed symlink and null byte returns false from `repoConfigHasNullByte` and refuses before spawning git.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/config", .data = "[filter \"z\x00\"]\n\tclean = /bin/true\n" });
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside.inc"), try repo.path("repo/.git/config.worktree"), .{});
    const never_run: CheckRunner = .{ .run = struct {
        fn run(_: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
            return error.TimeoutExpired;
        }
    }.run };
    try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWith(arena, repo.repo, never_run)).refused);
    try std.testing.expect(!try repoConfigHasNullByte(arena, repo.repo));
}

test "safe git parses fuzzed index listings and version lines without inventing entries" {
    try std.testing.fuzz({}, fuzzGitOutput, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "H 100644 0123456789abcdef0123456789abcdef01234567 0\ta.txt\x00",
            "h 100755 0123456789abcdef0123456789abcdef01234567 0\tbin/run\x00S 120000 0123456789abcdef0123456789abcdef01234567 0\tlink\x00",
            "M 160000 0123456789abcdef0123456789abcdef01234567 1\tsub\x00M 160000 0123456789abcdef0123456789abcdef01234567 2\tsub\x00",
            "H 100644 x 0\ttab\tin name\x00",
            "git version 2.39.5 (Apple Git-154)\n",
            "H 100644\x00",
            "\x00\x00\t",
        }) ++ @import("fuzz_corpus").safe_git_output.*),
    });
}

test "every saved input of the safe_git_output fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").safe_git_output, safe_git_output_buffer_bytes);
}

/// The most bytes of an input that `fuzzGitOutput` reads. A saved input past it
/// reads as empty.
const safe_git_output_buffer_bytes = 4096;

fn fuzzGitOutput(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [safe_git_output_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    _ = classifyVersionAtLeast(bytes, minimum_minor);
    const entries = parseStageListing(arena, bytes) catch return;
    // What parses writes back as git would, and parses to the same entries.
    var again: std.ArrayList(u8) = .empty;
    for (entries) |entry| {
        try std.testing.expect(entry.path.len > 0 and std.mem.findScalar(u8, entry.path, 0) == null);
        const tag: u8 = if (entry.skip_worktree) 'S' else 'H';
        try again.print(arena, "{c} {s} {s} 0\t{s}\x00", .{ if (entry.assume_unchanged) std.ascii.toLower(tag) else tag, entry.mode.text(), entry.oid, entry.path });
    }
    const reparsed = try parseStageListing(arena, again.items);
    try std.testing.expectEqual(entries.len, reparsed.len);
    for (entries, reparsed) |a, b| {
        try std.testing.expectEqualStrings(a.path, b.path);
        try std.testing.expectEqualStrings(a.oid, b.oid);
        try std.testing.expectEqual(a.mode, b.mode);
        try std.testing.expectEqual(a.assume_unchanged, b.assume_unchanged);
        try std.testing.expectEqual(a.skip_worktree, b.skip_worktree);
    }
}

test "safe_git packed argument and path tables match source lists" {
    const cases = .{
        .{ prelude_args_src, &prelude_args },
        .{ filter_programs_src, &filter_programs },
        .{ inherited_env_keys_src, &inherited_env_keys },
        .{ trusted_executables_src, &trusted_executables },
        .{ store_prelude_args_src, &store_prelude_args },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(u8, @typeInfo(@TypeOf(case[1].*)).array.child);
        var iter: packed_words.Iter = .{ .bytes = case[1] };
        for (case[0]) |expected| try std.testing.expectEqualStrings(expected, iter.next().?);
        try std.testing.expect(iter.next() == null);
    }
}

test "safe git prepare refuses non-regular, nested, cyclic, and tilde includes behind a null byte" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const testing_fifo = @import("../shared/testing_fifo.zig");
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena, tmp.dir);
    const git_dir = try repo.path("repo/.git");
    const dirs: RepoDirs = .{ .worktree_root = repo.repo, .git_dir = git_dir, .common_dir = git_dir };
    const cfg_path = try repo.path("repo/.git/config");
    const base_cfg = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, cfg_path, arena, .limited(64 * 1024));
    const init_limits: Limits = .{ .timeout_ms = default_prepare_timeout_ms };

    const writeCfg = struct {
        fn call(alloc: Allocator, base: []const u8, path: []const u8, suffix: []const u8) !void {
            const merged = try std.mem.concat(alloc, u8, &.{ base, suffix });
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = merged });
        }
    }.call;

    // Key matcher parity with `include_path_regexp`.
    try std.testing.expect(isIncludePathKey("include.path"));
    try std.testing.expect(isIncludePathKey("INCLUDE.PATH"));
    try std.testing.expect(isIncludePathKey("includeif.onbranch:main.path"));
    try std.testing.expect(isIncludePathKey("includeif..path"));
    try std.testing.expect(!isIncludePathKey("includeif.path"));
    try std.testing.expect(!isIncludePathKey("include.foo.path"));
    try std.testing.expect(!isIncludePathKey("core.bare"));

    // `/dev/stdin`, `/dev/fd/0`, and `/dev/null` behind a null byte are refused.
    const origins = try OriginChecker.init(arena, dirs);
    try std.testing.expectEqual(IncludeFileStatus.unsafe, try origins.verifyInclude(arena, "/dev/stdin"));
    try std.testing.expectEqual(IncludeFileStatus.unsafe, try origins.verifyInclude(arena, "/dev/fd/0"));
    try std.testing.expectEqual(IncludeFileStatus.unsafe, try origins.verifyInclude(arena, "/dev/null"));
    try std.testing.expectEqual(IncludeFileStatus.unsafe, try origins.verifyInclude(arena, "relative.inc"));
    for ([_][]const u8{
        "\n# n\x00\n[include]\n\tpath = /dev/stdin\n",
        "\n[include \"path\x00\"]\n\ta = /dev/stdin\n",
        "\n# n\x00\n[include]\n\tpath = /dev/fd/0\n",
        "\n[include \"path\x00\"]\n\ta = /dev/fd/0\n",
        "\n# n\x00\n[include]\n\tpath = /dev/null\n",
    }) |suffix| {
        try writeCfg(arena, base_cfg, cfg_path, suffix);
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);
    }

    // Named pipe (FIFO) behind a null byte is refused immediately (no writer).
    const fifo_path = try repo.path("repo/.git/hang.fifo");
    const fifo_z = try arena.dupeSentinel(u8, fifo_path, 0);
    testing_fifo.makeFifo(fifo_z.ptr) catch return error.SkipZigTest;
    for ([_][]const u8{
        "\n# comment \x00\n[include]\n\tpath = hang.fifo\n",
        "\n[include \"path\x00\"]\n\ta = hang.fifo\n",
    }) |suffix| {
        try writeCfg(arena, base_cfg, cfg_path, suffix);
        const started = io_mod.milliTimestamp();
        const result = try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 });
        try std.testing.expectEqual(Refusal.repo_config_unavailable, result.refused);
        try std.testing.expect(io_mod.milliTimestamp() - started < 1_500);
    }

    // FIFO with an active writer is never opened and refuses immediately.
    const FifoWriter = struct {
        fifo: [*:0]const u8,
        payload: []const u8,
        stop: std.atomic.Value(bool) = .init(false),
        opened: std.atomic.Value(bool) = .init(false),
        exited: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.exited.store(true, .release);
            if (self.stop.load(.acquire)) return;
            const fd = std.c.open(self.fifo, .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
            if (fd < 0) return;
            defer _ = std.c.close(fd);
            if (self.stop.load(.acquire)) return;
            self.opened.store(true, .release);
            _ = std.c.write(fd, self.payload.ptr, self.payload.len);
        }
    };
    {
        try writeCfg(arena, base_cfg, cfg_path, "\n# comment \x00\n[include]\n\tpath = hang.fifo\n");
        const payload = try arena.print("[filter \"x\"]\n\tclean = {s}\n", .{repo.sentinel});
        var writer: FifoWriter = .{ .fifo = fifo_z.ptr, .payload = payload };
        const thread = try std.Thread.spawn(.{}, FifoWriter.run, .{&writer});
        defer {
            writer.stop.store(true, .release);
            while (!writer.exited.load(.acquire)) {
                const rfd = std.c.open(fifo_z.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, @as(c_uint, 0));
                if (rfd >= 0) _ = std.c.close(rfd);
                std.Thread.yield() catch {};
            }
            thread.join();
        }
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);
        try std.testing.expect(!writer.opened.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    }

    // Nested include pointing to `/dev/stdin`, FIFO, live symlink, or broken symlink.
    try repo.write("outside.inc", "[core]\n\tbare = false\n");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside.inc"), try repo.path("repo/.git/sym.inc"), .{});
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("repo/.git/does-not-exist.inc"), try repo.path("repo/.git/broken.inc"), .{});
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try repo.path("repo/.git/sub"));
    const nested_targets = [_][]const u8{ "/dev/stdin", "../hang.fifo", "../sym.inc", "../broken.inc" };
    for (nested_targets) |target| {
        try repo.write("repo/.git/sub/a.inc", try arena.print("[include]\n\tpath = {s}\n", .{target}));
        try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[include]\n\tpath = sub/a.inc\n");
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);
    }
    // Zero byte placed inside the nested include itself.
    for ([_][]const u8{ "/dev/stdin", "../hang.fifo" }) |target| {
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "repo/.git/sub/a.inc",
            .data = try arena.print("# n\x00\n[include]\n\tpath = {s}\n", .{target}),
        });
        try writeCfg(arena, base_cfg, cfg_path, "\n[include]\n\tpath = sub/a.inc\n");
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);
    }

    // Unmatched `includeIf` pointing to a nested `/dev/stdin` or FIFO is refused.
    for ([_][]const u8{ "/dev/stdin", "hang.fifo" }) |target| {
        try repo.write("repo/.git/other.inc", try arena.print("[include]\n\tpath = {s}\n", .{target}));
        try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[includeIf \"onbranch:other\"]\n\tpath = other.inc\n");
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);
    }

    // Missing include is allowed; broken symlink include is refused.
    try writeCfg(arena, base_cfg, cfg_path, "\n[include \"path\x00\"]\n\ta = does-not-exist.inc\n");
    try std.testing.expect((try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })) == .ready);
    try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[include]\n\tpath = broken.inc\n");
    try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);

    // `config.worktree` with a null byte and `/dev/stdin` include is refused even without `worktreeConfig`.
    try writeCfg(arena, base_cfg, cfg_path, "");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/.git/config.worktree",
        .data = "# n\x00\n[include]\n\tpath = /dev/stdin\n",
    });
    try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, try repo.path("repo/.git/config.worktree"));

    // Regular nested include collects the filter and prevents the sentinel from running.
    try repo.write("repo/.git/info/attributes", "a.txt filter=x\n");
    try repo.write("repo/.git/sub/a.inc", "[include]\n\tpath = b.inc\n");
    try repo.write("repo/.git/sub/b.inc", try arena.print("[filter \"x\"]\n\tclean = {s}\n", .{repo.sentinel}));
    try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[include]\n\tpath = sub/a.inc\n");
    const ready = (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).ready;
    try expectStringSet(ready.filter_names, &.{"x"});
    try repo.write("repo/a.txt", "nested-two\n");
    var argv: std.ArrayList([]const u8) = .empty;
    try appendCommand(arena, &argv, ready, .status);
    try argv.append(arena, "--short");
    var env = try repo.childEnvironment(.{ .safe = null });
    const status_res = try std.process.run(arena, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = repo.repo }, .environ_map = &env });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, status_res.term);
    try std.testing.expectEqual(@as(usize, 0), try repo.runs());

    // Self-include cycle terminates cleanly via canonical deduplication (and git refuses the cycle).
    try repo.write("repo/.git/cycle.inc", "[include]\n\tpath = config\n");
    try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[include]\n\tpath = cycle.inc\n");
    const CountingRunner = struct {
        inner: CheckRunner,
        calls: usize = 0,
        fn run(ctx: ?*const anyopaque, alloc: Allocator, call_argv: []const []const u8, cwd: []const u8, limit: usize) CheckError!CheckOutput {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            self.calls += 1;
            return self.inner.run(self.inner.context, alloc, call_argv, cwd, limit);
        }
    };
    {
        var counter: CountingRunner = .{ .inner = boundedChecks(&init_limits) };
        try std.testing.expect(try validateIncludeGraph(arena, repo.git, dirs, repo.home, .{ .context = &counter, .run = CountingRunner.run }));
        try std.testing.expectEqual(@as(usize, 2), counter.calls);
    }
    try std.testing.expect((try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })) == .refused);

    // Depth 10 succeeds; depth 11 is refused with `.repo_config_unavailable`.
    try std.Io.Dir.cwd().createDirPath(std.testing.io, try repo.path("repo/.git/depth"));
    for (1..max_include_depth + 1) |i| {
        const name = try arena.print("repo/.git/depth/d{d}.inc", .{i});
        if (i < max_include_depth) {
            try repo.write(name, try arena.print("[include]\n\tpath = d{d}.inc\n", .{i + 1}));
        } else {
            try repo.write(name, "[core]\n\tbare = false\n");
        }
    }
    try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[include]\n\tpath = depth/d1.inc\n");
    try std.testing.expect(try validateIncludeGraph(arena, repo.git, dirs, repo.home, boundedChecks(&init_limits)));
    try repo.write(try arena.print("repo/.git/depth/d{d}.inc", .{max_include_depth}), try arena.print("[include]\n\tpath = d{d}.inc\n", .{max_include_depth + 1}));
    try repo.write(try arena.print("repo/.git/depth/d{d}.inc", .{max_include_depth + 1}), "[core]\n\tbare = false\n");
    try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);

    // Oversized regular include file (`max_include_file_bytes + 1`) is refused.
    const big_bytes = try arena.alloc(u8, @as(usize, @intCast(max_include_file_bytes)) + 1);
    @memset(big_bytes, ' ');
    try repo.write("repo/.git/big.inc", big_bytes);
    try writeCfg(arena, base_cfg, cfg_path, "\n# n\x00\n[include]\n\tpath = big.inc\n");
    try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWithin(arena, repo.repo, .{ .timeout_ms = 2_000 })).refused);

    // `~/` resolution against FIFO, symlink, missing, regular, and invalid HOME / `~user`.
    const home_fifo = try repo.path("home/h.fifo");
    const home_fifo_z = try arena.dupeSentinel(u8, home_fifo, 0);
    testing_fifo.makeFifo(home_fifo_z.ptr) catch return error.SkipZigTest;
    try repo.write("home/h.inc", "[core]\n\tbare = false\n");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("home/h.inc"), try repo.path("home/h-sym.inc"), .{});
    const tilde_cases = [_]struct { value: []const u8, home: ?[]const u8, ok: bool }{
        .{ .value = "~/h.inc", .home = repo.home, .ok = true },
        .{ .value = "~/missing.inc", .home = repo.home, .ok = true },
        .{ .value = "~/h.fifo", .home = repo.home, .ok = false },
        .{ .value = "~/h-sym.inc", .home = repo.home, .ok = false },
        .{ .value = "~/h.inc", .home = null, .ok = false },
        .{ .value = "~/h.inc", .home = "", .ok = false },
        .{ .value = "~/h.inc", .home = "relative-home", .ok = false },
        .{ .value = "~user/h.inc", .home = repo.home, .ok = false },
        .{ .value = "~", .home = repo.home, .ok = false },
        .{ .value = "~/", .home = repo.home, .ok = false },
    };
    for (tilde_cases) |tc| {
        try writeCfg(arena, base_cfg, cfg_path, try arena.print("\n# n\x00\n[include]\n\tpath = {s}\n", .{tc.value}));
        try std.testing.expectEqual(tc.ok, try validateIncludeGraph(arena, repo.git, dirs, tc.home, boundedChecks(&init_limits)));
    }

    // Exit codes and malformed `--get-regexp -z` replies fail closed.
    try writeCfg(arena, base_cfg, cfg_path, "");
    const ReplyRunner = struct {
        reply: CheckOutput,
        fn run(ctx: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
            return @as(*const @This(), @ptrCast(@alignCast(ctx.?))).reply;
        }
    };
    const reply_cases = [_]struct { reply: CheckOutput, ok: bool }{
        .{ .reply = .{ .exited = .{ .code = 1, .stdout = "" } }, .ok = true },
        .{ .reply = .{ .exited = .{ .code = 1, .stdout = "extra" } }, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 2, .stdout = "" } }, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 128, .stdout = "" } }, .ok = false },
        .{ .reply = .failed, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 0, .stdout = "" } }, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 0, .stdout = "include.path\nmissing.inc" } }, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 0, .stdout = "include.path\x00" } }, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 0, .stdout = "include.path\n\x00" } }, .ok = false },
        .{ .reply = .{ .exited = .{ .code = 0, .stdout = "core.bare\nfalse\x00" } }, .ok = false },
    };
    for (reply_cases) |rc| {
        const rr: ReplyRunner = .{ .reply = rc.reply };
        try std.testing.expectEqual(rc.ok, try validateIncludeGraph(arena, repo.git, dirs, repo.home, .{ .context = &rr, .run = ReplyRunner.run }));
    }

    // `max_include_files` cap (64 distinct files allowed including `config`, 65th refused).
    {
        var many: std.ArrayList(u8) = .empty;
        for (0..max_include_files - 1) |i| {
            try many.print(arena, "include.path\nmiss-{d}.inc\x00", .{i});
        }
        const ok_rr: ReplyRunner = .{ .reply = .{ .exited = .{ .code = 0, .stdout = many.items } } };
        try std.testing.expect(try validateIncludeGraph(arena, repo.git, dirs, repo.home, .{ .context = &ok_rr, .run = ReplyRunner.run }));
        try many.print(arena, "include.path\nmiss-{d}.inc\x00", .{max_include_files});
        const over_rr: ReplyRunner = .{ .reply = .{ .exited = .{ .code = 0, .stdout = many.items } } };
        try std.testing.expect(!try validateIncludeGraph(arena, repo.git, dirs, repo.home, .{ .context = &over_rr, .run = ReplyRunner.run }));
    }

    // Non-NUL repos run 0 extra include probes when there are no includes, and validate when an include exists.
    _ = try versionCheck(arena, repo.git, boundedChecks(&init_limits));
    try writeCfg(arena, base_cfg, cfg_path, "");
    var clean_counter: CountingRunner = .{ .inner = boundedChecks(&init_limits) };
    try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &clean_counter, .run = CountingRunner.run })) == .ready);
    try repo.write("repo/.git/sub/plain.inc", "[core]\n\tbare = false\n");
    try writeCfg(arena, base_cfg, cfg_path, "\n[include]\n\tpath = sub/plain.inc\n");
    var inc_counter: CountingRunner = .{ .inner = boundedChecks(&init_limits) };
    try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &inc_counter, .run = CountingRunner.run })) == .ready);
    try std.testing.expectEqual(clean_counter.calls + 2, inc_counter.calls);

    // Allocation failures propagate cleanly during `validateIncludeGraph`.
    const oomFn = struct {
        fn check(alloc: Allocator, d: RepoDirs, g: []const u8, h: []const u8) !void {
            var calls: usize = 0;
            const Seq = struct {
                calls: *usize,
                fn run(ctx: ?*const anyopaque, _: Allocator, _: []const []const u8, _: []const u8, _: usize) CheckError!CheckOutput {
                    const self: *const @This() = @ptrCast(@alignCast(ctx.?));
                    const idx = self.calls.*;
                    self.calls.* += 1;
                    return if (idx == 0)
                        .{ .exited = .{ .code = 0, .stdout = "include.path\nsub/b.inc\x00include.path\nabsent.inc\x00" } }
                    else
                        .{ .exited = .{ .code = 1, .stdout = "" } };
                }
            };
            const seq: Seq = .{ .calls = &calls };
            var local_arena = std.heap.ArenaAllocator.init(alloc);
            defer local_arena.deinit();
            try std.testing.expect(try validateIncludeGraph(local_arena.allocator(), g, d, h, .{ .context = &seq, .run = Seq.run }));
        }
    }.check;
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, oomFn, .{ dirs, repo.git, repo.home });

    // `prepareWithin` still reports `.timed_out` when a probe hits the deadline.
    const past: std.Io.Clock.Timestamp = .fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    try std.testing.expectEqual(Refusal.timed_out, (try prepareWithin(arena, repo.repo, .{ .deadline = past })).refused);
    try std.testing.expect(default_prepare_timeout_ms > 0);
}

test "safe git global filter active attribute check across scopes and git 2.25" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena, tmp.dir);
    const git_dir = try repo.path("repo/.git");
    const dirs: RepoDirs = .{ .worktree_root = repo.repo, .git_dir = git_dir, .common_dir = git_dir };

    const Runner = struct {
        repo: *const SentinelRepo,
        xdg: ?[]const u8 = null,
        fake_version: ?[]const u8 = null,
        ls_files_reply: ?CheckError!CheckOutput = null,
        diff_index_reply: ?CheckError!CheckOutput = null,
        inside_wt_reply: ?CheckError!CheckOutput = null,
        ls_files_calls: usize = 0,
        diff_index_calls: usize = 0,
        last_ls_files_argv: []const []const u8 = &.{},

        fn hasArg(argv: []const []const u8, needle: []const u8) bool {
            for (argv) |arg| if (std.mem.eql(u8, arg, needle)) return true;
            return false;
        }

        fn run(ctx: ?*const anyopaque, alloc: Allocator, argv: []const []const u8, cwd: []const u8, output_limit: usize) CheckError!CheckOutput {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            if (self.fake_version) |ver| {
                if (argv.len == 2 and std.mem.eql(u8, argv[1], "--version")) return .{ .exited = .{ .code = 0, .stdout = ver } };
            }
            if (hasArg(argv, "diff-index")) {
                self.diff_index_calls += 1;
                if (self.diff_index_reply) |reply| return reply;
            }
            if (hasArg(argv, "--is-inside-work-tree")) {
                if (self.inside_wt_reply) |reply| return reply;
            }
            if (hasArg(argv, "ls-files")) {
                self.ls_files_calls += 1;
                self.last_ls_files_argv = try self.repo.arena.dupe([]const u8, argv);
                if (self.ls_files_reply) |reply| return reply;
            }
            var real_argv = try alloc.dupe([]const u8, argv);
            real_argv[0] = self.repo.git;
            var env = try self.repo.childEnvironment(.{ .safe = null });
            if (self.xdg) |xdg| try env.put("XDG_CONFIG_HOME", xdg);
            try env.put("GIT_CEILING_DIRECTORIES", std.Io.Dir.path.dirname(self.repo.repo).?);
            const res = std.process.run(alloc, std.testing.io, .{
                .argv = real_argv,
                .cwd = .{ .path = cwd },
                .environ_map = &env,
                .stdout_limit = .limited(output_limit),
                .stderr_limit = .limited(output_limit),
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed,
            };
            return switch (res.term) {
                .exited => |code| .{ .exited = .{ .code = code, .stdout = res.stdout } },
                else => .failed,
            };
        }
    };

    const runWithVersion = struct {
        fn call(alloc: Allocator, cwd: []const u8, runner: *Runner) !Prepared {
            const io = io_mod.getIo();
            version_lock.lockUncancelable(io);
            const saved = cached_version;
            if (runner.fake_version != null) cached_version = null;
            version_lock.unlock(io);
            defer if (runner.fake_version != null) {
                version_lock.lockUncancelable(io);
                cached_version = saved;
                version_lock.unlock(io);
            };
            return prepareWith(alloc, cwd, .{ .context = runner, .run = Runner.run });
        }
    }.call;

    const base_cfg = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try repo.path("repo/.git/config"), arena, .limited(64 * 1024));

    // `environment` keeps HOME and XDG_CONFIG_HOME (so `$XDG_CONFIG_HOME/git/attributes`
    // is read by `ls-files`) and strips GIT_ATTR_NOSYSTEM (fail-safe).
    {
        var env_in = std.process.Environ.Map.init(arena);
        try env_in.put("HOME", repo.home);
        try env_in.put("XDG_CONFIG_HOME", try repo.path("xdg"));
        try env_in.put("GIT_ATTR_NOSYSTEM", "1");
        io_mod.setEnvironMap(&env_in);
        defer io_mod.resetEnvironForTest();
        const safe_env = try environment(arena);
        try std.testing.expectEqualStrings(repo.home, safe_env.get("HOME").?);
        try std.testing.expectEqualStrings(try repo.path("xdg"), safe_env.get("XDG_CONFIG_HOME").?);
        try std.testing.expect(safe_env.get("GIT_ATTR_NOSYSTEM") == null);
    }

    // 1. Config-only cases: global filter unused in repo -> false (1 ls-files call); local filter -> true (0 ls-files calls).
    const cases = [_]struct {
        global: []const u8,
        local: []const u8,
        ls_reply: CheckOutput = .{ .exited = .{ .code = 0, .stdout = "" } },
        want_has_filter: bool,
        want_ls_calls: usize,
        want_globals_scoped: []const []const u8,
    }{
        .{ .global = "", .local = "", .want_has_filter = false, .want_ls_calls = 0, .want_globals_scoped = &.{} },
        .{ .global = "[filter \"lfs\"]\n\trequired = true\n", .local = "", .want_has_filter = false, .want_ls_calls = 0, .want_globals_scoped = &.{} },
        .{ .global = "", .local = "[filter \"x\"]\n\tclean = cat\n", .want_has_filter = true, .want_ls_calls = 0, .want_globals_scoped = &.{} },
        .{ .global = "[filter \"lfs\"]\n\tprocess = git-lfs filter-process\n", .local = "[filter \"x\"]\n\tclean = cat\n", .want_has_filter = true, .want_ls_calls = 0, .want_globals_scoped = &.{"lfs"} },
        .{ .global = "[filter \"lfs\"]\n\tclean = cat\n\tsmudge = cat\n\tprocess = git-lfs filter-process\n", .local = "", .want_has_filter = false, .want_ls_calls = 1, .want_globals_scoped = &.{"lfs"} },
        .{ .global = "[filter \"lfs\"]\n\tprocess = git-lfs filter-process\n", .local = "", .ls_reply = .{ .exited = .{ .code = 0, .stdout = "a.bin\x00" } }, .want_has_filter = true, .want_ls_calls = 1, .want_globals_scoped = &.{"lfs"} },
        .{ .global = "[filter \"x\"]\n\tsmudge = cat\n", .local = "", .ls_reply = .{ .exited = .{ .code = 128, .stdout = "" } }, .want_has_filter = true, .want_ls_calls = 1, .want_globals_scoped = &.{"x"} },
        .{ .global = "[filter \"x\"]\n\tsmudge = cat\n", .local = "", .ls_reply = .failed, .want_has_filter = true, .want_ls_calls = 1, .want_globals_scoped = &.{"x"} },
    };
    for (cases) |c| {
        try repo.write("home/.gitconfig", c.global);
        try repo.write("repo/.git/config", try std.mem.concat(arena, u8, &.{ base_cfg, c.local }));
        for ([_]?[]const u8{ null, "git version 2.25.1\n" }) |fake_ver| {
            const use_scope = fake_ver == null;
            var runner: Runner = .{ .repo = &repo, .fake_version = fake_ver, .ls_files_reply = c.ls_reply };
            const checks: CheckRunner = .{ .context = &runner, .run = Runner.run };
            const collected = try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, checks);
            if (use_scope) try expectStringSet(collected.ok.review.global_filters.?, c.want_globals_scoped);
            const ready = (try runWithVersion(arena, repo.repo, &runner)).ready;
            try std.testing.expectEqual(c.want_has_filter, ready.has_filter);
            try std.testing.expectEqual(c.want_ls_calls, runner.ls_files_calls);
        }
    }

    // Verify exact hardened argv for `ls-files`.
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = cat\n\tsmudge = cat\n");
    try repo.write("repo/.git/config", base_cfg);
    {
        var runner: Runner = .{ .repo = &repo, .ls_files_reply = .{ .exited = .{ .code = 0, .stdout = "" } } };
        const ready = (try prepareWith(arena, repo.repo, .{ .context = &runner, .run = Runner.run })).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expectEqualStrings("--no-pager", runner.last_ls_files_argv[1]);
        try std.testing.expectEqualStrings("core.fsmonitor=false", runner.last_ls_files_argv[3]);
        try std.testing.expectEqualStrings("core.hooksPath=/dev/null", runner.last_ls_files_argv[5]);
        try std.testing.expectEqualStrings("ls-files", runner.last_ls_files_argv[6]);
        try std.testing.expectEqualStrings("-z", runner.last_ls_files_argv[7]);
        try std.testing.expectEqualStrings("--", runner.last_ls_files_argv[8]);
        try std.testing.expectEqualStrings(":(top,attr:filter=lfs)", runner.last_ls_files_argv[9]);
        try std.testing.expectEqual(@as(usize, 10), runner.last_ls_files_argv.len);
    }

    // 2. Unsafe global filter names (including `.`, which Git rejects with exit 128) fail safe with 0 `ls-files` calls.
    try repo.write("repo/.git/config", base_cfg);
    for ([_][]const u8{ "", "a=b", "a.b", "a,b", "a*b", "a b", "a)b", "a/b" }) |bad| {
        try repo.write("home/.gitconfig", try arena.print("[filter \"{s}\"]\n\tclean = cat\n", .{bad}));
        for ([_]bool{ true, false }) |use_scope| {
            var runner: Runner = .{ .repo = &repo };
            const collected = try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, .{ .context = &runner, .run = Runner.run });
            try std.testing.expect(collected.ok.review.global_filters == null);
            try std.testing.expectEqual(@as(usize, 0), runner.ls_files_calls);
        }
        var runner: Runner = .{ .repo = &repo };
        const ready = (try prepareWith(arena, repo.repo, .{ .context = &runner, .run = Runner.run })).ready;
        try std.testing.expect(ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), runner.ls_files_calls);
    }

    // 3. Exactly 8 unique global filter names (with duplicates) run 1 `ls-files`; 9th fails safe with 0 calls.
    {
        var eight: std.ArrayList(u8) = .empty;
        for (0..8) |i| try eight.print(arena, "[filter \"f_{d}-x\"]\n\tclean = cat\n\tsmudge = cat\n", .{i});
        try repo.write("home/.gitconfig", eight.items);
        var runner: Runner = .{ .repo = &repo, .ls_files_reply = .{ .exited = .{ .code = 0, .stdout = "" } } };
        const ready8 = (try prepareWith(arena, repo.repo, .{ .context = &runner, .run = Runner.run })).ready;
        try std.testing.expect(!ready8.has_filter);
        try std.testing.expectEqual(@as(usize, 1), runner.ls_files_calls);
        try std.testing.expectEqual(@as(usize, 9 + 8), runner.last_ls_files_argv.len);

        try eight.print(arena, "[filter \"f_8-x\"]\n\tclean = cat\n", .{});
        try repo.write("home/.gitconfig", eight.items);
        var runner9: Runner = .{ .repo = &repo };
        const ready9 = (try prepareWith(arena, repo.repo, .{ .context = &runner9, .run = Runner.run })).ready;
        try std.testing.expect(ready9.has_filter);
        try std.testing.expectEqual(@as(usize, 0), runner9.ls_files_calls);
    }

    // 4. Outside a repository (git_dir == null), global filter yields has_filter = false with 0 `ls-files` calls.
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = cat\n");
    const tmp_root = try io_mod.realpathAlloc(arena, "/tmp");
    const non_repo = try arena.print("{s}/fx-nonrepo-{s}", .{ tmp_root, std.Io.Dir.path.basename(&tmp.sub_path) });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, non_repo);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, non_repo) catch {};
    for ([_]?[]const u8{ null, "git version 2.25.1\n" }) |fake_ver| {
        const use_scope = fake_ver == null;
        var runner: Runner = .{ .repo = &repo, .fake_version = fake_ver };
        const collected = try collectConfigNames(arena, repo.git, non_repo, .{}, use_scope, .{ .context = &runner, .run = Runner.run });
        try expectStringSet(collected.ok.review.global_filters.?, &.{"lfs"});
        const ready = (try runWithVersion(arena, non_repo, &runner)).ready;
        try std.testing.expect(ready.git_dir == null);
        try std.testing.expect(!ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), runner.ls_files_calls);
    }

    // 4b. Outside a repository (git_dir == null), even 9+ global filters yield has_filter = false.
    {
        var nine: std.ArrayList(u8) = .empty;
        for (0..9) |i| try nine.print(arena, "[filter \"g{d}\"]\n\tclean = cat\n", .{i});
        try repo.write("home/.gitconfig", nine.items);
        var runner: Runner = .{ .repo = &repo };
        const ready = (try prepareWith(arena, non_repo, .{ .context = &runner, .run = Runner.run })).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), runner.ls_files_calls);
    }
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = cat\n");

    // 5. Real `git ls-files`: unused -> false; `$XDG_CONFIG_HOME/git/attributes` -> true; subdir -> true; fsmonitor blocked.
    const xdg_dir = try repo.path("xdg");
    try repo.write("repo/a.bin", "payload\n");
    try repo.plain(repo.repo, &.{ "add", "a.bin" });
    try repo.commit(repo.repo);
    try repo.write("repo/.gitattributes", "* text=auto\n");
    try repo.write("repo/.git/config", try arena.print("{s}\n[core]\n\tfsmonitor = {s}\n", .{ base_cfg, repo.sentinel }));
    {
        var runner: Runner = .{ .repo = &repo, .xdg = xdg_dir };
        const ready = (try prepareWith(arena, repo.repo, .{ .context = &runner, .run = Runner.run })).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expectEqual(@as(usize, 1), runner.ls_files_calls);
        try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    }
    try repo.write("xdg/git/attributes", "*.bin filter=lfs\n");
    const sub_dir = try repo.path("repo/sub");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub_dir);
    {
        var runner: Runner = .{ .repo = &repo, .xdg = xdg_dir };
        const ready = (try prepareWith(arena, sub_dir, .{ .context = &runner, .run = Runner.run })).ready;
        try std.testing.expect(ready.has_filter);
        try std.testing.expectEqual(@as(usize, 1), runner.ls_files_calls);
        try std.testing.expectEqual(@as(usize, 0), try repo.runs());
    }

    // 6. Local `.unsupported` filter on 2.25 still refuses `.unsupported_filter_name`.
    try repo.write("repo/.git/config", try arena.print("{s}\n[filter \"a=b\"]\n\tclean = cat\n", .{base_cfg}));
    {
        var runner: Runner = .{ .repo = &repo, .fake_version = "git version 2.25.1\n" };
        try std.testing.expectEqual(Refusal.unsupported_filter_name, (try runWithVersion(arena, repo.repo, &runner)).refused);
        try std.testing.expectEqual(@as(usize, 0), runner.ls_files_calls);
    }

    // 7. Symlinked local config and symlinked include are refused before running `ls-files`.
    try repo.write("outside/ext.cfg", base_cfg);
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside/ext.cfg"), try repo.path("repo/.git/inc.cfg"), .{});
    try repo.write("repo/.git/config", try arena.print("{s}\n[include]\n\tpath = inc.cfg\n", .{base_cfg}));
    {
        var runner: Runner = .{ .repo = &repo };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try prepareWith(arena, repo.repo, .{ .context = &runner, .run = Runner.run })).refused);
        try std.testing.expectEqual(@as(usize, 0), runner.ls_files_calls);
    }
    try tmp.dir.deleteFile(std.testing.io, "repo/.git/config");
    try std.Io.Dir.cwd().symLink(std.testing.io, try repo.path("outside/ext.cfg"), try repo.path("repo/.git/config"), .{});
    for ([_]bool{ true, false }) |use_scope| {
        var runner: Runner = .{ .repo = &repo };
        try std.testing.expectEqual(Refusal.repo_config_unavailable, (try collectConfigNames(arena, repo.git, repo.repo, dirs, use_scope, .{ .context = &runner, .run = Runner.run })).refused);
    }

    // 8. Direct `recordConfigKey` checks for NUL/backslash, flags, and allocation failures.
    const CfgState = struct { filters: ?std.ArrayList([]const u8) = .empty, core_worktree: bool = false, object_format: bool = false };
    for ([_][]const u8{ "filter.a\x00b.clean", "filter.a\\b.clean" }) |raw_key| {
        var st: CfgState = .{};
        try recordConfigKey(arena, raw_key, false, &st);
        try std.testing.expect(st.filters == null);
    }
    const testing_allocator = @import("../shared/testing_allocator.zig");
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(alloc: Allocator) !void {
            var local_arena = std.heap.ArenaAllocator.init(alloc);
            defer local_arena.deinit();
            var st: CfgState = .{};
            try recordConfigKey(local_arena.allocator(), "filter.lfs.clean", false, &st);
            try std.testing.expectEqual(@as(usize, 1), st.filters.?.items.len);
        }
    }.check, .{});
}

test "safe git requiresReview routes submodules, core.worktree, objectformat, and probe timeouts to review" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena, tmp.dir);
    const base_cfg = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try repo.path("repo/.git/config"), arena, .limited(64 * 1024));

    const Mock = struct {
        repo: *const SentinelRepo,
        ls_reply: ?CheckError!CheckOutput = null,
        wt_reply: ?CheckError!CheckOutput = null,
        diff_reply: ?CheckError!CheckOutput = null,
        ls_calls: usize = 0,
        diff_calls: usize = 0,

        fn has(argv: []const []const u8, arg: []const u8) bool {
            for (argv) |a| if (std.mem.eql(u8, a, arg)) return true;
            return false;
        }
        fn run(ctx: ?*const anyopaque, alloc: Allocator, argv: []const []const u8, cwd: []const u8, limit: usize) CheckError!CheckOutput {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            if (has(argv, "diff-index")) {
                self.diff_calls += 1;
                if (self.diff_reply) |r| return r;
            }
            if (has(argv, "--is-inside-work-tree")) {
                if (self.wt_reply) |r| return r;
            }
            if (has(argv, "ls-files")) {
                self.ls_calls += 1;
                if (self.ls_reply) |r| return r;
            }
            var real_argv = try alloc.dupe([]const u8, argv);
            real_argv[0] = self.repo.git;
            var env = try self.repo.childEnvironment(.{ .safe = null });
            const res = std.process.run(alloc, std.testing.io, .{ .argv = real_argv, .cwd = .{ .path = cwd }, .environ_map = &env, .stdout_limit = .limited(limit), .stderr_limit = .limited(limit) }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed,
            };
            return switch (res.term) {
                .exited => |code| .{ .exited = .{ .code = code, .stdout = res.stdout } },
                else => .failed,
            };
        }
    };

    // Missing `.git/index` (empty unborn repo) skips `diff-index` and yields has_filter = false.
    const empty_repo = try repo.path("empty");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, empty_repo);
    try repo.plain(empty_repo, &.{ "init", "-q", "-b", "main" });
    try repo.write("empty/.gitmodules", "[submodule \"x\"]\n\tpath = x\n");
    {
        var m: Mock = .{ .repo = &repo };
        const ready = (try prepareWith(arena, empty_repo, .{ .context = &m, .run = Mock.run })).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), m.diff_calls);
    }

    // `.gitmodules` alone (no mode-160000 gitlink) stays has_filter = false.
    try repo.write("repo/.gitmodules", "[submodule \"x\"]\n\tpath = x\n");
    {
        var m: Mock = .{ .repo = &repo };
        const ready = (try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready;
        try std.testing.expect(!ready.has_filter);
    }

    // `ls-files` timeout and `diff-index` timeout yield `.ready` with `has_filter = true` (not `.refused(.timed_out)`).
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = cat\n");
    {
        var m: Mock = .{ .repo = &repo, .ls_reply = error.TimeoutExpired };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }
    {
        var m: Mock = .{ .repo = &repo, .diff_reply = error.TimeoutExpired };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }

    // `diff-index` scanning: `:160000 ` metadata triggers review; filename containing `:160000 ` does not; unterminated record fails safe.
    {
        var m_hit: Mock = .{ .repo = &repo, .ls_reply = .{ .exited = .{ .code = 0, .stdout = "" } }, .diff_reply = .{ .exited = .{ .code = 0, .stdout = ":160000 000000 0000000 0000000 D\x00lib\x00" } } };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m_hit, .run = Mock.run })).ready.has_filter);

        var m_name: Mock = .{ .repo = &repo, .ls_reply = .{ .exited = .{ .code = 0, .stdout = "" } }, .diff_reply = .{ .exited = .{ .code = 0, .stdout = ":100644 000000 0000000 0000000 D\x00:160000 fake\x00" } } };
        try std.testing.expect(!(try prepareWith(arena, repo.repo, .{ .context = &m_name, .run = Mock.run })).ready.has_filter);

        var m_trunc: Mock = .{ .repo = &repo, .ls_reply = .{ .exited = .{ .code = 0, .stdout = "" } }, .diff_reply = .{ .exited = .{ .code = 0, .stdout = ":100644 000000 0000000 0000000 D" } } };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m_trunc, .run = Mock.run })).ready.has_filter);
    }

    // `core.worktree`: always routes to review without calling `rev-parse` or `ls-files`.
    const wt_sub = try repo.path("repo/sub");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, wt_sub);
    try repo.write("repo/.git/config", try arena.print("{s}\n[core]\n\tworktree = ../sub\n", .{base_cfg}));
    {
        var m_out: Mock = .{ .repo = &repo, .wt_reply = .{ .exited = .{ .code = 0, .stdout = "false\n" } } };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m_out, .run = Mock.run })).ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), m_out.ls_calls);

        var m_to: Mock = .{ .repo = &repo, .wt_reply = error.TimeoutExpired };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m_to, .run = Mock.run })).ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), m_to.ls_calls);

        var m_in: Mock = .{ .repo = &repo, .wt_reply = .{ .exited = .{ .code = 0, .stdout = "true\n" } }, .ls_reply = .{ .exited = .{ .code = 0, .stdout = "" } } };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m_in, .run = Mock.run })).ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), m_in.ls_calls);
    }

    // `extensions.objectformat` (e.g. sha256) routes to review.
    try repo.write("home/.gitconfig", "");
    const sha256_repo = try repo.path("sha256");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sha256_repo);
    try repo.plain(sha256_repo, &.{ "init", "-q", "-b", "main", "--object-format=sha256" });
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, sha256_repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), m.diff_calls);
    }

    // Real mode-160000 gitlink in `.git/index` and staged `git rm lib` both yield has_filter = true.
    try repo.write("repo/.git/config", base_cfg);
    const sub_src = try repo.path("sub_src");
    try std.Io.Dir.cwd().createDirPath(std.testing.io, sub_src);
    try repo.plain(sub_src, &.{ "init", "-q", "-b", "main" });
    try repo.write("sub_src/s.txt", "s\n");
    try repo.plain(sub_src, &.{ "add", "s.txt" });
    try repo.commit(sub_src);
    try repo.plain(repo.repo, &.{ "-c", "protocol.file.allow=always", "submodule", "-q", "add", sub_src, "lib" });
    try repo.commit(repo.repo);
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
        try std.testing.expectEqual(@as(usize, 0), m.diff_calls);
    }
    try repo.plain(repo.repo, &.{ "rm", "-q", "-f", "lib" });
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
        try std.testing.expectEqual(@as(usize, 1), m.diff_calls);
    }
}

test "safe git requiresReview restricts direct reads to plain repositories" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena, tmp.dir);
    const base_cfg = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try repo.path("repo/.git/config"), arena, .limited(64 * 1024));
    const io = std.testing.io;

    const Mock = struct {
        repo: *const SentinelRepo,
        head_reply: ?CheckError!CheckOutput = null,
        wt_calls: usize = 0,
        ls_calls: usize = 0,
        fn has(argv: []const []const u8, arg: []const u8) bool {
            for (argv) |a| if (std.mem.eql(u8, a, arg)) return true;
            return false;
        }
        fn run(ctx: ?*const anyopaque, alloc: Allocator, argv: []const []const u8, cwd: []const u8, limit: usize) CheckError!CheckOutput {
            const self: *@This() = @ptrCast(@alignCast(@constCast(ctx.?)));
            if (has(argv, "--is-inside-work-tree")) self.wt_calls += 1;
            if (has(argv, "ls-files")) self.ls_calls += 1;
            if (has(argv, "--verify")) if (self.head_reply) |r| return r;
            var real_argv = try alloc.dupe([]const u8, argv);
            real_argv[0] = self.repo.git;
            var env = try self.repo.childEnvironment(.{ .safe = null });
            const res = std.process.run(alloc, std.testing.io, .{ .argv = real_argv, .cwd = .{ .path = cwd }, .environ_map = &env, .stdout_limit = .limited(limit), .stderr_limit = .limited(limit) }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed,
            };
            return switch (res.term) {
                .exited => |code| .{ .exited = .{ .code = code, .stdout = res.stdout } },
                else => .failed,
            };
        }
    };

    const outside = try repo.path("outside");
    try std.Io.Dir.cwd().createDirPath(io, outside);
    try std.Io.Dir.cwd().createDirPath(io, try repo.path("repo/sub"));
    try std.Io.Dir.cwd().symLink(io, outside, try repo.path("repo/sym_sub"), .{ .is_directory = true });

    // Any core.worktree (with or without global filters) yields has_filter = true with 0 extra probes.
    for ([_][]const u8{ "", "[filter \"lfs\"]\n\tclean = cat\n" }) |gcfg| {
        try repo.write("home/.gitconfig", gcfg);
        for ([_][]const u8{ "..", "../../outside", "../..", "../sub", "../sym_sub" }) |wt| {
            try repo.write("repo/.git/config", try arena.print("{s}\n[core]\n\tworktree = {s}\n", .{ base_cfg, wt }));
            var m: Mock = .{ .repo = &repo };
            try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
            try std.testing.expectEqual(@as(usize, 0), m.wt_calls);
            try std.testing.expectEqual(@as(usize, 0), m.ls_calls);
        }
    }
    try repo.write("home/.gitconfig", "");
    try repo.write("repo/.git/config", try arena.print("{s}\n[note \"a\x00\"]\n\tk = v\n[core]\n\tworktree = {s}\n", .{ base_cfg, outside }));
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, repo.repo, .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }
    try repo.write("repo/.git/config", base_cfg);

    // cwd inside .git (even with decoy repo/config) or .git/refs routes to review.
    try repo.write("repo/config", "[core]\n\tbare = false\n");
    for ([_][]const u8{ try repo.path("repo/.git"), try repo.path("repo/.git/refs") }) |d| {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, d, .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }
    // Sibling prefix `.git2` stays review-free.
    try std.Io.Dir.cwd().createDirPath(io, try repo.path("repo/.git2"));
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect(!(try prepareWith(arena, try repo.path("repo/.git2"), .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }

    // Missing .git/index: committed without submodule -> false; with submodule -> true; head probe timeout -> true.
    const plain_dir = try repo.path("plain-noidx");
    try std.Io.Dir.cwd().createDirPath(io, plain_dir);
    try repo.plain(plain_dir, &.{ "init", "-q", "-b", "main" });
    try repo.write("plain-noidx/f.txt", "x\n");
    try repo.plain(plain_dir, &.{ "add", "f.txt" });
    try repo.commit(plain_dir);
    try std.Io.Dir.cwd().deleteFile(io, try repo.path("plain-noidx/.git/index"));
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect(!(try prepareWith(arena, plain_dir, .{ .context = &m, .run = Mock.run })).ready.has_filter);
        var m_to: Mock = .{ .repo = &repo, .head_reply = error.TimeoutExpired };
        try std.testing.expect((try prepareWith(arena, plain_dir, .{ .context = &m_to, .run = Mock.run })).ready.has_filter);
    }

    const sub_src = try repo.path("sub-src-mi");
    try std.Io.Dir.cwd().createDirPath(io, sub_src);
    try repo.plain(sub_src, &.{ "init", "-q", "-b", "main" });
    try repo.write("sub-src-mi/s.txt", "s\n");
    try repo.plain(sub_src, &.{ "add", "s.txt" });
    try repo.commit(sub_src);
    const super_dir = try repo.path("super-mi");
    try std.Io.Dir.cwd().createDirPath(io, super_dir);
    try repo.plain(super_dir, &.{ "init", "-q", "-b", "main" });
    try repo.write("super-mi/a.txt", "a\n");
    try repo.plain(super_dir, &.{ "add", "a.txt" });
    try repo.commit(super_dir);
    try repo.plain(super_dir, &.{ "-c", "protocol.file.allow=always", "submodule", "-q", "add", sub_src, "lib" });
    try repo.commit(super_dir);
    try std.Io.Dir.cwd().deleteFile(io, try repo.path("super-mi/.git/index"));
    {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, super_dir, .{ .context = &m, .run = Mock.run })).ready.has_filter);
        try std.testing.expect((try prepareWith(arena, try repo.path("super-mi/lib"), .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }

    // Root .git symlink, gitdir file, commondir outside, objects/refs symlinks, alternates, and hooks symlink stay .ready with has_filter = true.
    const dot_sym = try repo.path("dot-sym");
    try std.Io.Dir.cwd().createDirPath(io, dot_sym);
    try std.Io.Dir.cwd().symLink(io, try repo.path("repo/.git"), try repo.path("dot-sym/.git"), .{ .is_directory = true });

    const gd_file = try repo.path("gd-file");
    try std.Io.Dir.cwd().createDirPath(io, gd_file);
    try repo.write("gd-file/.git", "gitdir: ../repo/.git\n");

    const cd_dir = try repo.path("cd-dir");
    try std.Io.Dir.cwd().createDirPath(io, cd_dir);
    try repo.plain(cd_dir, &.{ "init", "-q", "-b", "main" });
    try repo.write("cd-dir/.git/commondir", "../../repo/.git\n");

    const obj_dir = try repo.path("obj-dir");
    try std.Io.Dir.cwd().createDirPath(io, obj_dir);
    try repo.plain(obj_dir, &.{ "init", "-q", "-b", "main" });
    try std.Io.Dir.cwd().deleteTree(io, try repo.path("obj-dir/.git/objects"));
    try std.Io.Dir.cwd().symLink(io, try repo.path("repo/.git/objects"), try repo.path("obj-dir/.git/objects"), .{ .is_directory = true });

    const ref_dir = try repo.path("ref-dir");
    try std.Io.Dir.cwd().createDirPath(io, ref_dir);
    try repo.plain(ref_dir, &.{ "init", "-q", "-b", "main" });
    try std.Io.Dir.cwd().deleteTree(io, try repo.path("ref-dir/.git/refs"));
    try std.Io.Dir.cwd().symLink(io, try repo.path("repo/.git/refs"), try repo.path("ref-dir/.git/refs"), .{ .is_directory = true });

    const alt_dir = try repo.path("alt-dir");
    try std.Io.Dir.cwd().createDirPath(io, alt_dir);
    try repo.plain(alt_dir, &.{ "init", "-q", "-b", "main" });
    try repo.write("alt-dir/.git/objects/info/ALTERNATES", try arena.print("{s}\n", .{try repo.path("repo/.git/objects")}));

    const hook_dir = try repo.path("hook-dir");
    try std.Io.Dir.cwd().createDirPath(io, hook_dir);
    try repo.plain(hook_dir, &.{ "init", "-q", "-b", "main" });
    try std.Io.Dir.cwd().createDirPath(io, try repo.path("hook-dir/.git/hooks"));
    try repo.write("ext-hook", "#!/bin/sh\n");
    try std.Io.Dir.cwd().symLink(io, try repo.path("ext-hook"), try repo.path("hook-dir/.git/hooks/pre-commit"), .{});

    for ([_][]const u8{ dot_sym, gd_file, cd_dir, obj_dir, ref_dir, alt_dir, hook_dir }) |d| {
        var m: Mock = .{ .repo = &repo };
        try std.testing.expect((try prepareWith(arena, d, .{ .context = &m, .run = Mock.run })).ready.has_filter);
    }
}

test "safe git scanGitDir detects nested symlinks, case-folded alternates, FIFOs, and entry limits" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const io = std.testing.io;

    const clean_dir = try std.Io.Dir.path.join(arena, &.{ root, "clean-git" });
    try std.Io.Dir.cwd().createDirPath(io, try std.Io.Dir.path.join(arena, &.{ clean_dir, "objects", "pack" }));
    try std.Io.Dir.cwd().createDirPath(io, try std.Io.Dir.path.join(arena, &.{ clean_dir, "objects", "info" }));
    try std.Io.Dir.cwd().createDirPath(io, try std.Io.Dir.path.join(arena, &.{ clean_dir, "hooks" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "clean-git/HEAD", .data = "ref: refs/heads/main\n" });
    try std.testing.expect(!try scanGitDir(arena, clean_dir, 16_384));
    try std.testing.expect(try scanGitDir(arena, clean_dir, 2));

    // Symlinked git_dir root itself is flagged (NOFOLLOW).
    const root_link = try std.Io.Dir.path.join(arena, &.{ root, "git-link" });
    try std.Io.Dir.cwd().symLink(io, clean_dir, root_link, .{ .is_directory = true });
    try std.testing.expect(try scanGitDir(arena, root_link, 16_384));

    // hooks/* symlink and symlinked fsmonitor--daemon.ipc are both flagged.
    try tmp.dir.writeFile(io, .{ .sub_path = "ext", .data = "x" });
    const hook_link = try std.Io.Dir.path.join(arena, &.{ clean_dir, "hooks", "pre-commit" });
    try std.Io.Dir.cwd().symLink(io, try std.Io.Dir.path.join(arena, &.{ root, "ext" }), hook_link, .{});
    try std.testing.expect(try scanGitDir(arena, clean_dir, 16_384));
    try std.Io.Dir.cwd().deleteFile(io, hook_link);

    const ipc_link = try std.Io.Dir.path.join(arena, &.{ clean_dir, "fsmonitor--daemon.ipc" });
    try std.Io.Dir.cwd().symLink(io, try std.Io.Dir.path.join(arena, &.{ root, "ext" }), ipc_link, .{});
    try std.testing.expect(try scanGitDir(arena, clean_dir, 16_384));
    try std.Io.Dir.cwd().deleteFile(io, ipc_link);

    // Symlink inside objects/pack is flagged.
    const pack_link = try std.Io.Dir.path.join(arena, &.{ clean_dir, "objects", "pack", "p.pack" });
    try std.Io.Dir.cwd().symLink(io, try std.Io.Dir.path.join(arena, &.{ root, "ext" }), pack_link, .{});
    try std.testing.expect(try scanGitDir(arena, clean_dir, 16_384));
    try std.Io.Dir.cwd().deleteFile(io, pack_link);

    // Case-folded alternates variants (for case-insensitive filesystems) are flagged.
    for ([_][]const u8{ "objects/info/alternates", "objects/info/ALTERNATES", "OBJECTS/info/alternates", "objects/INFO/alternates" }) |rel| {
        const sub = try std.Io.Dir.path.join(arena, &.{ "case-git", rel });
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(sub).?);
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "/tmp/other\n" });
        try std.testing.expect(try scanGitDir(arena, try std.Io.Dir.path.join(arena, &.{ root, "case-git" }), 16_384));
        try tmp.dir.deleteTree(io, "case-git");
    }

    // FIFO (including index and arbitrary names) is flagged.
    const testing_fifo = @import("../shared/testing_fifo.zig");
    for ([_][]const u8{ "hang.fifo", "index" }) |name| {
        const fifo_path = try std.Io.Dir.path.join(arena, &.{ clean_dir, name });
        const fifo_z = try arena.dupeSentinel(u8, fifo_path, 0);
        if (testing_fifo.makeFifo(fifo_z.ptr)) |_| {
            try std.testing.expect(try scanGitDir(arena, clean_dir, 16_384));
            try std.Io.Dir.cwd().deleteFile(io, fifo_path);
        } else |_| {}
    }

    // Real unix domain socket at fsmonitor--daemon.ipc and worktrees/<x>/fsmonitor--daemon.ipc is allowed;
    // nested worktrees/a/b/fsmonitor--daemon.ipc and worktrees/fsmonitor--daemon.ipc are flagged.
    const sock_rel = [_]struct { path: []const u8, allowed: bool }{
        .{ .path = "fsmonitor--daemon.ipc", .allowed = true },
        .{ .path = "worktrees/wt1/fsmonitor--daemon.ipc", .allowed = true },
        .{ .path = "worktrees/fsmonitor--daemon.ipc", .allowed = false },
        .{ .path = "worktrees/a/b/fsmonitor--daemon.ipc", .allowed = false },
    };
    const sock_base = try std.Io.Dir.path.join(arena, &.{ root, "s" });
    try std.Io.Dir.cwd().createDirPath(io, sock_base);
    for (sock_rel, 0..) |c, idx| {
        const full = try std.Io.Dir.path.join(arena, &.{ sock_base, c.path });
        if (std.Io.Dir.path.dirname(full)) |d| try std.Io.Dir.cwd().createDirPath(io, d);
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        var sbuf: [64]u8 = undefined;
        const bound = try std.mem.print(&sbuf, "/tmp/fx-b2-sg-{d}-{x}", .{ idx, std.mem.readInt(u64, &rand_bytes, .little) });
        defer std.Io.Dir.cwd().deleteFile(io, bound) catch {};
        const addr: std.Io.net.UnixAddress = .{ .path = bound };
        if (addr.listen(io, .{})) |srv_val| {
            var s = srv_val;
            s.deinit(io);
            try std.Io.Dir.cwd().rename(bound, std.Io.Dir.cwd(), full, io);
            try std.testing.expectEqual(!c.allowed, try scanGitDir(arena, sock_base, 16_384));
        } else |_| return error.SkipZigTest;
        try std.Io.Dir.cwd().deleteFile(io, full);
    }

    try std.testing.expect(!try scanGitDir(arena, clean_dir, 16_384));
}

test "safe git prefix and fsmonitor socket allowlist fuzz invariants" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var prng = std.Random.DefaultPrng.init(0x6232_6675_7a7a_3031);
    const rng = prng.random();
    const gds = [_][]const u8{ "/r/.git", "/a/b/.git", "/.git" };
    const tails = [_][]const u8{ "", "/", "/refs", "/objects/pack", "2", "2/refs", ".bak" };
    const wt_names = [_][]const u8{ "", "a", "wt1", "feature-x", "a/b", "fsmonitor--daemon.ipc", ".." };
    var hits: usize = 0;
    var misses: usize = 0;
    for (0..240) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const gd = gds[rng.uintLessThan(usize, gds.len)];
        const tail = tails[rng.uintLessThan(usize, tails.len)];
        const cand = trimTrailingSep(try arena.print("{s}{s}", .{ gd, tail }));
        const got = if (std.mem.cutPrefix(u8, cand, gd)) |rest| rest.len == 0 or isPathSep(rest[0]) else false;
        const want = std.mem.eql(u8, cand, gd) or (cand.len > gd.len and std.mem.startsWith(u8, cand, gd) and cand[gd.len] == '/');
        try std.testing.expectEqual(want, got);
        if (got) hits += 1 else misses += 1;

        const name = wt_names[rng.uintLessThan(usize, wt_names.len)];
        const sock = try arena.print("worktrees/{s}/fsmonitor--daemon.ipc", .{name});
        const allow = sock.len > 32 and std.mem.startsWith(u8, sock, "worktrees/") and std.mem.endsWith(u8, sock, "/fsmonitor--daemon.ipc") and std.mem.findScalar(u8, sock[10 .. sock.len - 22], '/') == null;
        try std.testing.expectEqual(name.len > 0 and std.mem.findScalar(u8, name, '/') == null, allow);
    }
    try std.testing.expect(hits > 0 and misses > 0);
}

test "safe git verifies linked worktrees for status-only fast path and rejects tampered back-links" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const repo = try SentinelRepo.init(arena, tmp.dir);
    const io = std.testing.io;
    const Runner = struct {
        repo: *const SentinelRepo,
        fn run(ctx: ?*const anyopaque, alloc: Allocator, argv: []const []const u8, cwd: []const u8, limit: usize) CheckError!CheckOutput {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            var real_argv = try alloc.dupe([]const u8, argv);
            real_argv[0] = self.repo.git;
            var env = try self.repo.childEnvironment(.{ .safe = null });
            const res = std.process.run(alloc, std.testing.io, .{ .argv = real_argv, .cwd = .{ .path = cwd }, .environ_map = &env, .stdout_limit = .limited(limit), .stderr_limit = .limited(limit) }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .failed,
            };
            return switch (res.term) {
                .exited => |code| .{ .exited = .{ .code = code, .stdout = res.stdout } },
                else => .failed,
            };
        }
    };
    const r: Runner = .{ .repo = &repo };
    const checks: CheckRunner = .{ .context = &r, .run = Runner.run };

    // Real linked worktree -> has_filter = false, linked_worktree = true.
    const wt = try repo.path("wt");
    try repo.plain(repo.repo, &.{ "worktree", "add", "-q", "-b", "w1", wt });
    {
        const ready = (try prepareWith(arena, wt, checks)).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expect(ready.linked_worktree);
    }

    // Relative back-link (worktree.useRelativePaths) also verifies.
    try repo.write("repo/.git/worktrees/wt/gitdir", "../../../../wt/.git\n");
    {
        const ready = (try prepareWith(arena, wt, checks)).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expect(ready.linked_worktree);
    }

    // bare + worktrees layout verifies.
    const bare_root = try repo.path("bare-root");
    try std.Io.Dir.cwd().createDirPath(io, bare_root);
    try repo.plain(bare_root, &.{ "clone", "-q", "--bare", repo.repo, try repo.path("bare-root/.bare") });
    try repo.write("bare-root/.git", "gitdir: ./.bare\n");
    try repo.plain(bare_root, &.{ "worktree", "add", "-q", "main", "main" });
    {
        const ready = (try prepareWith(arena, try repo.path("bare-root/main"), checks)).ready;
        try std.testing.expect(!ready.has_filter);
        try std.testing.expect(ready.linked_worktree);
    }

    // Forged back-link, cwd inside .git/worktrees/wt, symlinked/FIFO/missing back-link,
    // ALTERNATES in common, symlink in common/objects/pack, core.worktree, active global filter, submodule.
    const forged = try repo.path("forged");
    try std.Io.Dir.cwd().createDirPath(io, forged);
    try repo.write("forged/.git", "gitdir: ../repo/.git/worktrees/wt\n");
    try std.testing.expect((try prepareWith(arena, forged, checks)).ready.has_filter);
    const in_wt_gd = try prepareWith(arena, try repo.path("repo/.git/worktrees/wt"), checks);
    try std.testing.expect(in_wt_gd == .refused or in_wt_gd.ready.has_filter);

    const testing_fifo = @import("../shared/testing_fifo.zig");
    const back_file = try repo.path("repo/.git/worktrees/wt/gitdir");
    const saved_back = try std.Io.Dir.cwd().readFileAlloc(io, back_file, arena, .limited(4096));
    try std.Io.Dir.cwd().deleteFile(io, back_file);
    try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
    try repo.write("ext-back", saved_back);
    try std.Io.Dir.cwd().symLink(io, try repo.path("ext-back"), back_file, .{});
    try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
    try std.Io.Dir.cwd().deleteFile(io, back_file);
    const back_z = try arena.dupeSentinel(u8, back_file, 0);
    if (testing_fifo.makeFifo(back_z.ptr)) |_| {
        try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
        try std.Io.Dir.cwd().deleteFile(io, back_file);
    } else |_| {}
    try repo.write("repo/.git/worktrees/wt/gitdir", saved_back);

    try std.Io.Dir.cwd().createDirPath(io, try repo.path("repo/.git/objects/info"));
    try repo.write("repo/.git/objects/info/ALTERNATES", "/tmp/x\n");
    try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
    try std.Io.Dir.cwd().deleteFile(io, try repo.path("repo/.git/objects/info/ALTERNATES"));

    try std.Io.Dir.cwd().createDirPath(io, try repo.path("repo/.git/objects/pack"));
    try repo.write("ext-pack", "x");
    try std.Io.Dir.cwd().symLink(io, try repo.path("ext-pack"), try repo.path("repo/.git/objects/pack/a.pack"), .{});
    try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
    try std.Io.Dir.cwd().deleteFile(io, try repo.path("repo/.git/objects/pack/a.pack"));

    try repo.plain(repo.repo, &.{ "config", "extensions.worktreeConfig", "true" });
    try repo.write("repo/.git/worktrees/wt/config.worktree", try arena.print("[core]\n\tworktree = {s}\n", .{repo.root}));
    try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
    try std.Io.Dir.cwd().deleteFile(io, try repo.path("repo/.git/worktrees/wt/config.worktree"));

    // Active global filter routes verified linked worktree to review.
    try repo.write("home/.gitconfig", "[filter \"lfs\"]\n\tclean = cat\n");
    try repo.write("wt/.gitattributes", "*.bin filter=lfs\n");
    try repo.write("wt/a.bin", "1\n");
    try repo.plain(wt, &.{ "add", "a.bin" });
    try std.testing.expect((try prepareWith(arena, wt, checks)).ready.has_filter);
}
