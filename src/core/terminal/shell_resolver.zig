const std = @import("std");
const build_options = @import("build_options");
const cold_blob = @import("../shared/cold_blob.zig");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const contracts = @import("contracts.zig");
const command_environment = @import("../execution/command_environment.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const child_env = @import("../child_env/child_env.zig");
const experiments = @import("../config/experiments.zig");

const Allocator = std.mem.Allocator;

pub const ResolveError = error{
    MissingLoginShell,
    RelativeShellPath,
    UnsupportedShell,
};

const Profile = command_environment.Profile;
const Environment = command_environment.Environment;

pub const ShellKind = enum { bash, zsh };

pub fn shellKind(path: []const u8) ?ShellKind {
    const basename = std.Io.Dir.path.basename(path);
    if (std.mem.eql(u8, basename, "bash")) return .bash;
    if (std.mem.eql(u8, basename, "zsh")) return .zsh;
    return null;
}

/// Candidates for the shell that runs when the login shell is neither Bash nor
/// Zsh, in the order fx tries them. Only fixed system paths belong here: the
/// login shell's directory and `PATH` are never searched (`RULES.md` S2).
/// The last entry covers NixOS hosts without `/bin/bash`.
const bash_fallbacks = [_][]const u8{
    "/bin/bash",
    "/usr/bin/bash",
    "/run/current-system/sw/bin/bash",
};
const zsh_fallbacks = [_][]const u8{
    "/bin/zsh",
    "/usr/bin/zsh",
    "/run/current-system/sw/bin/zsh",
};

const etc_shells_path = "/etc/shells";
const max_etc_shells_bytes: usize = 64 * 1024;

fn isFixedSystemShell(path: []const u8) bool {
    for (bash_fallbacks) |candidate| if (std.mem.eql(u8, candidate, path)) return true;
    for (zsh_fallbacks) |candidate| if (std.mem.eql(u8, candidate, path)) return true;
    return false;
}

/// Reports whether `candidate` appears as a non-comment, absolute `bash` or `zsh`
/// entry in `/etc/shells`-formatted `contents`.
fn shellsFileContains(contents: []const u8, candidate: []const u8) bool {
    if (candidate.len == 0 or std.mem.findScalar(u8, candidate, 0) != null) return false;
    if (!std.Io.Dir.path.isAbsolute(candidate) or shellKind(candidate) == null) return false;
    if (std.mem.find(u8, candidate, "//") != null or
        std.mem.find(u8, candidate, "/./") != null or
        std.mem.find(u8, candidate, "/../") != null) return false;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw_line| {
        const entry = std.mem.trim(u8, raw_line, " \t\r");
        if (entry.len == 0 or entry[0] == '#') continue;
        if (std.mem.eql(u8, entry, candidate)) return true;
    }
    return false;
}

/// Reports whether `path` names a known system `bash` or `zsh` shell: one of
/// the fixed system paths, the account's configured login shell from the user
/// database (`getpwuid_r`), or an exact entry in `/etc/shells`. Fails closed on
/// platforms without `/etc/shells` and on any non-OOM I/O error.
pub fn isKnownSystemShell(alloc: Allocator, path: []const u8) Allocator.Error!bool {
    if (comptime !build_options.builtin_tools or builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return false;
    if (isFixedSystemShell(path)) return true;
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return false;
    if (!std.Io.Dir.path.isAbsolute(path) or shellKind(path) == null) return false;
    var login_buf: [4096]u8 = undefined;
    if (configuredLoginShellInto(&login_buf)) |login| {
        if (std.mem.eql(u8, login, path)) return true;
    }
    // Follow symlinks on `/etc/shells` itself (e.g. NixOS links it into the store)
    // while still requiring a regular file.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), etc_shells_path, .follow) catch return false;
    defer file.close(io_mod.getIo());
    const contents = io_mod.readFileToEnd(alloc, &file, max_etc_shells_bytes) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    };
    defer alloc.free(contents);
    return shellsFileContains(contents, path);
}

fn fallbackCandidates() []const []const u8 {
    return if (builtin.target.os.tag == .macos) &zsh_fallbacks else &bash_fallbacks;
}

/// Reports whether `path` names a file that fx can run as a shell.
const FallbackProbe = *const fn (path: []const u8) bool;

/// Returns the first candidate that `is_executable` accepts. When none does,
/// returns the first candidate, so the failure is the same as before. Windows
/// and WASI never probe the filesystem.
fn fallbackLoginShellFrom(candidates: []const []const u8, is_executable: FallbackProbe) []const u8 {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return candidates[0];
    for (candidates) |candidate| {
        if (is_executable(candidate)) return candidate;
    }
    return candidates[0];
}

/// A usable candidate is a regular file, following symlinks, that the current
/// user may execute. Any stat or access error means it is not usable.
fn isExecutableRegularFile(path: []const u8) bool {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return false;
    const io = io_mod.getIo();
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    std.Io.Dir.accessAbsolute(io, path, .{ .execute = true }) catch return false;
    return true;
}

fn supportedLoginShell(configured_login_shell: ?[]const u8) ResolveError![]const u8 {
    return supportedLoginShellWithProbe(configured_login_shell, fallbackCandidates(), isExecutableRegularFile);
}

fn supportedLoginShellWithProbe(
    configured_login_shell: ?[]const u8,
    candidates: []const []const u8,
    is_executable: FallbackProbe,
) ResolveError![]const u8 {
    const path = configured_login_shell orelse return error.MissingLoginShell;
    if (!std.Io.Dir.path.isAbsolute(path)) return error.RelativeShellPath;
    if (shellKind(path) != null) return path;
    return fallbackLoginShellFrom(candidates, is_executable);
}

pub const Invocation = struct {
    path: []const u8,
    values: [8][]const u8 = @splat(""),
    len: usize = 0,

    pub fn argv(self: *const Invocation) []const []const u8 {
        return self.values[0..self.len];
    }

    fn append(self: *Invocation, value: []const u8) void {
        self.values[self.len] = value;
        self.len += 1;
    }

    pub fn setCommand(self: *Invocation, command: []const u8) void {
        self.append("-c");
        self.append(command);
    }
};

pub fn resolve(
    configured_login_shell: ?[]const u8,
    shell: contracts.ShellSpec,
) ResolveError!Invocation {
    const Selection = struct {
        path: []const u8,
        clean_start: bool,
    };
    const selection: Selection = switch (shell) {
        .user_login => .{
            .path = try supportedLoginShell(configured_login_shell),
            .clean_start = false,
        },
        .executable => |value| .{
            .path = value.path,
            .clean_start = value.clean_start,
        },
    };
    if (!std.Io.Dir.path.isAbsolute(selection.path)) {
        return error.RelativeShellPath;
    }

    const kind = shellKind(selection.path) orelse return error.UnsupportedShell;

    var result = Invocation{ .path = selection.path };
    result.append(selection.path);
    switch (kind) {
        .bash => {
            if (selection.clean_start) {
                result.append("--noprofile");
                result.append("--norc");
            } else {
                result.append("--login");
            }
            result.append("-i");
        },
        .zsh => {
            if (selection.clean_start) {
                result.append("-f");
            } else {
                result.append("-l");
            }
            result.append("-i");
        },
    }
    return result;
}

pub fn configuredLoginShellInto(buffer: []u8) ?[]const u8 {
    if (comptime !builtin.link_libc or builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return null;
    }
    var entry: std.c.passwd = undefined;
    var scratch: [4096]u8 = undefined;
    var found: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(
        std.c.getuid(),
        &entry,
        &scratch,
        scratch.len,
        &found,
    ) != 0) return null;
    const record = found orelse return null;
    const shell_ptr = record.shell orelse return null;
    const shell = std.mem.span(shell_ptr);
    if (shell.len == 0 or shell.len > buffer.len) return null;
    @memcpy(buffer[0..shell.len], shell);
    return buffer[0..shell.len];
}

pub fn environment(
    alloc: Allocator,
    configured_login_shell: ?[]const u8,
    profile: ?Profile,
) (ResolveError || Allocator.Error)!Environment {
    const selected = profile orelse .user;
    const path = try supportedLoginShell(configured_login_shell);
    _ = try resolve(null, switch (selected) {
        .clean => .{ .executable = .{ .path = path, .clean_start = true } },
        .user => .{ .executable = .{ .path = path } },
    });
    return switch (selected) {
        .clean => .{ .clean = try alloc.dupe(u8, path) },
        .user => .{ .user = try alloc.dupe(u8, path) },
    };
}

pub fn environmentForShellSpec(
    alloc: Allocator,
    configured_login_shell: ?[]const u8,
    shell: contracts.ShellSpec,
) (ResolveError || Allocator.Error)!Environment {
    const invocation = try resolve(configured_login_shell, shell);
    return switch (shell) {
        .user_login => .{ .user = try alloc.dupe(u8, invocation.path) },
        .executable => |value| if (value.clean_start)
            .{ .clean = try alloc.dupe(u8, invocation.path) }
        else
            .{ .user = try alloc.dupe(u8, invocation.path) },
    };
}

pub fn profileShell(
    alloc: Allocator,
    configured_login_shell: ?[]const u8,
    profile: Profile,
) (ResolveError || Allocator.Error)!contracts.ShellSpec {
    return switch (profile) {
        .clean => blk: {
            const path = try supportedLoginShell(configured_login_shell);
            _ = try resolve(null, .{ .executable = .{ .path = path, .clean_start = true } });
            break :blk .{ .executable = .{
                .path = try alloc.dupe(u8, path),
                .clean_start = true,
            } };
        },
        .user => blk: {
            const configured = configured_login_shell orelse
                break :blk .user_login;
            const path = try supportedLoginShell(configured);
            if (std.mem.eql(u8, path, configured)) break :blk .user_login;
            break :blk .{ .executable = .{
                .path = try alloc.dupe(u8, path),
            } };
        },
    };
}

const captured_zsh_user_prelude = "\\builtin trap - TERM; ";

/// A startup file can define a function named `builtin`, and zsh and bash run
/// a function before a builtin of the same name, so every `\builtin` line fx
/// adds would run the user's function instead. fx removes such a function
/// before its own lines. The zsh test runs no command when there is no such
/// function, so it can't fail under `errexit`; bash's `unset -f` succeeds
/// either way.
const zsh_unshadow_builtin = "(( ${+functions[builtin]} )) && \\unfunction builtin; ";
const bash_unshadow_builtin = "\\unset -f builtin; ";

/// zsh's `equals` option expands an unquoted word that starts with `=`, such
/// as a `======` separator or the `==` in `[ a == b ]`, to the path of the
/// command it names, and its `nomatch` option aborts a command line when an
/// unquoted glob such as `*.nope` or `https://example.com?a=1` matches no file.
/// Commands are written for POSIX shells, so every zsh launch turns both
/// options off right before the command, after startup files or a snapshot
/// replay have run.
const zsh_command_prelude = zsh_unshadow_builtin ++ "\\builtin unsetopt equals nomatch; ";

const clean_stdin_body =
    "\\builtin unset -v __fx_cmd || \\builtin exit 1; " ++
    "IFS= \\builtin read -r -d '' __fx_cmd || \\builtin :; " ++
    "\\builtin eval -- \"$__fx_cmd\" </dev/null";
const clean_bash_launcher = bash_unshadow_builtin ++ clean_stdin_body;
const clean_zsh_launcher = zsh_command_prelude ++ clean_stdin_body;

const runner_launch_shell = "/bin/sh";

/// The runner launch kind (spec L3): `/bin/sh -c` without `-l`. A non-interactive
/// POSIX shell reads no startup file, and the runner keeps fx's own environment, so
/// there is no clean start, no zsh prelude and no snapshot replay.
pub fn runnerLaunch(command: []const u8) Invocation {
    var invocation = Invocation{ .path = runner_launch_shell };
    invocation.append(runner_launch_shell);
    invocation.setCommand(command);
    return invocation;
}

/// Builds the non-PTY invocation for a captured command. For `.clean`, `command`
/// is ignored so it never appears in argv; callers must pass `cleanScript(command)`
/// on stdin.
pub fn capturedInvocation(
    alloc: Allocator,
    environment_value: Environment,
    command: []const u8,
) (ResolveError || Allocator.Error)!Invocation {
    switch (environment_value) {
        .legacy, .workspace_clean => return error.UnsupportedShell,
        .clean => |path| {
            var invocation = try resolve(null, .{ .executable = .{
                .path = path,
                .clean_start = true,
            } });
            removeInteractiveFlag(&invocation);
            invocation.setCommand(if (shellKind(path) == .zsh) clean_zsh_launcher else clean_bash_launcher);
            return invocation;
        },
        .user => |path| {
            var invocation = try resolve(path, .user_login);
            if (std.mem.eql(u8, std.Io.Dir.path.basename(path), "bash")) {
                removeInteractiveFlag(&invocation);
                invocation.append("-O");
                invocation.append("expand_aliases");
            }
            const effective_command = if (shellKind(path) == .zsh)
                try std.mem.concat(alloc, u8, &.{ zsh_command_prelude, captured_zsh_user_prelude, command })
            else
                command;
            invocation.setCommand(effective_command);
            return invocation;
        },
    }
}

/// Returns `command` unchanged for stdin delivery, or `error.BadPathName` if it contains NUL.
/// Borrows `command`; the caller does not free the returned slice.
pub fn cleanScript(command: []const u8) error{BadPathName}![]const u8 {
    if (std.mem.findScalar(u8, command, 0) != null) return error.BadPathName;
    return command;
}

/// Stderr marker, followed by a nonce, that a snapshot bootstrap writes with
/// exit status 125 when the replay stopped before the command could start.
pub const snapshot_replay_failure_prefix = "fx-shell-snapshot-replay-failed:";

/// Builds the clean-shell argv for a snapshot run. The shell sources the
/// replay and the command from stdin, so no snapshot text or command appears
/// in argv. `failure_marker` reaches stderr, with exit status 125, only when
/// the replay stopped before the command started.
///
/// The replay runs with stderr saved on fd 9 and pointed at /dev/null, so
/// its errors never reach the command's output. The command gets stderr back
/// through its own redirection (`snapshotScript`), and the bootstrap restores
/// it once the replay returns, for exit traps and the failure marker.
pub fn snapshotInvocation(
    alloc: Allocator,
    shell_path: []const u8,
    failure_marker: []const u8,
) (ResolveError || Allocator.Error)!Invocation {
    const kind = shellKind(shell_path) orelse return error.UnsupportedShell;
    var invocation = Invocation{ .path = shell_path };
    invocation.append(shell_path);
    switch (kind) {
        .zsh => invocation.append("-f"),
        .bash => {
            invocation.append("--noprofile");
            invocation.append("--norc");
            invocation.append("-O");
            invocation.append("expand_aliases");
        },
    }
    // bash's `builtin exec` drops its redirections when it returns, and bash
    // 3.2 hangs on a `command exec`, so bash uses plain `exec`. Nothing is
    // replayed before the first one, and the second runs after the command, so
    // removing a replayed function named `exec` there changes nothing it uses.
    const park_stderr: []const u8, const restore_stderr: []const u8 = switch (kind) {
        .zsh => .{ "\\builtin exec 9>&2 2>/dev/null; ", "\\builtin exec 2>&9 9>&-; " },
        .bash => .{ "exec 9>&2 2>/dev/null; ", "\\builtin unset -f exec; exec 2>&9 9>&-; " },
    };
    // bash 3.2, macOS's /bin/bash, sources a pipe only as far as the bytes it
    // holds at that moment, about 64 KB, so a larger replay would lose its
    // end. That bash reads the whole script with a command substitution and
    // evaluates it. bash 4 and later read a pipe to its end.
    const load_replay: []const u8 = switch (kind) {
        .zsh => "\\builtin source /dev/fd/0; ",
        .bash => "if (( BASH_VERSINFO[0] < 4 )); then \\builtin eval -- \"$(< /dev/fd/0)\"; " ++
            "else \\builtin source /dev/fd/0; fi; ",
    };
    var bootstrap: std.ArrayList(u8) = .empty;
    errdefer bootstrap.deinit(alloc);
    try bootstrap.appendSlice(alloc, park_stderr);
    try bootstrap.appendSlice(alloc, load_replay);
    try bootstrap.appendSlice(alloc, "__fx_snapshot_status=$?; ");
    try bootstrap.appendSlice(alloc, restore_stderr);
    try bootstrap.appendSlice(
        alloc,
        "if [[ -z ${__fx_snapshot_restored-} ]]; then \\builtin printf '%s' ",
    );
    try appendShellWord(&bootstrap, alloc, failure_marker);
    // Re-raise the common termination signals so the supervisor reports a
    // signal, as it does when the shell runs the command directly.
    try bootstrap.appendSlice(
        alloc,
        " >&2; \\builtin exit 125; fi; " ++
            "case $__fx_snapshot_status in 129|130|137|143) " ++
            "\\builtin kill -$((__fx_snapshot_status - 128)) $$;; esac; " ++
            "\\builtin exit $__fx_snapshot_status",
    );
    invocation.setCommand(try bootstrap.toOwnedSlice(alloc));
    return invocation;
}

/// Builds the stdin script for a snapshot run: the replay, the restored flag
/// the bootstrap checks, and the command. The command is single-quoted so it
/// is parsed only when `eval` runs, after the replayed aliases exist, and it
/// runs with stdin from /dev/null so it cannot read the rest of the script.
/// Its stderr is the one `snapshotInvocation` saved on fd 9, which it does
/// not inherit. A redirection, unlike an `exec`, cannot be replaced by a
/// replayed function or alias.
pub fn snapshotScript(
    alloc: Allocator,
    kind: ShellKind,
    replay: []const u8,
    command: []const u8,
) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);
    try output.appendSlice(alloc, replay);
    if (replay.len != 0 and replay[replay.len - 1] != '\n') try output.append(alloc, '\n');
    try output.appendSlice(alloc, "__fx_snapshot_restored=1\n");
    if (kind == .zsh) try output.appendSlice(alloc, zsh_command_prelude);
    try output.appendSlice(alloc, "\\builtin eval -- ");
    try appendShellWord(&output, alloc, command);
    try output.appendSlice(alloc, " </dev/null 2>&9 9>&-\n");
    return output.toOwnedSlice(alloc);
}

/// Payload section markers written by `snapshotCaptureScript`. Each marker is
/// followed by `:` and the capture nonce.
pub const snapshot_marker_prefix = "FXSNAP:";

// The replay starts by removing every alias. zsh starts with default aliases
// such as `run-help`, and a startup file that replaces one with a function,
// as Debian's and Ubuntu's global zshrc does, would otherwise make the
// replayed `run-help () {` a parse error that stops the whole replay. The
// captured `alias -L` lines then restore exactly the user's aliases.
//
// Completion functions start with `_`, a setup often has a thousand of them,
// and a command never uses them, so the replay leaves them out. zsh autoloads
// each one from a file of the same name, as compinit does for every
// `#compdef` file, so a `_` function is left out only when
// `functions_source` names no file or a file with the function's name. A `_`
// helper that a startup file defines, such as the one a `pnpm` wrapper
// calls, is replayed. zsh before 5.4 has no `functions_source`, so it leaves
// out every `_` function.
/// Builds the script a login shell runs once to capture its state as a
/// NUL-delimited payload: exported environment, alias and function names, and
/// a replay of functions, aliases, and selected options. Every section marker
/// carries `nonce`, so output printed by the user's startup files cannot be
/// mistaken for the payload. `nonce` must be ASCII hex.
pub fn snapshotCaptureScript(
    alloc: Allocator,
    kind: ShellKind,
    nonce: []const u8,
) Allocator.Error![]u8 {
    for (nonce) |byte| std.debug.assert(std.ascii.isHex(byte));
    const template = cold_blob.shell_capture.slice(switch (kind) {
        .zsh => 0,
        .bash => 1,
    });
    return std.mem.replaceOwned(u8, alloc, template, "@NONCE@", nonce);
}

fn removeInteractiveFlag(invocation: *Invocation) void {
    std.debug.assert(invocation.len > 0);
    std.debug.assert(std.mem.eql(u8, invocation.values[invocation.len - 1], "-i"));
    invocation.len -= 1;
}

/// Exact `PATH` values assigned by Debian and Alpine `/etc/profile`, replacing
/// any inherited `PATH` when a login shell starts.
pub const system_root_default_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
pub const system_user_default_path = "/usr/local/bin:/usr/bin:/bin:/usr/local/games:/usr/games";
/// Cap restored `PATH` below Linux's 128 KiB `MAX_ARG_STRLEN` on 4 KiB pages
/// so merging cannot push `execve` past `E2BIG` (RULES D8).
const max_restored_path_bytes: usize = 64 * 1024;
/// Cap the combined formatted restore snippet so two branches plus single-quote
/// expansion stay below `MAX_ARG_STRLEN` and `LauncherConfig` limits (RULES D8).
const max_path_restore_snippet_bytes: usize = 32 * 1024;
/// Cap combined `prelude + command` bytes for a single `-c` argument, leaving
/// 1 KiB headroom below Linux's 128 KiB `MAX_ARG_STRLEN` for the captured zsh
/// prelude and trailing NUL (RULES D8).
pub const max_path_restore_arg_bytes: usize = 128 * 1024 - 1024;

const user_excluded_paths = [_][]const u8{
    "/usr/local/sbin",
    "/usr/sbin",
    "/sbin",
};

const path_restore_prefix = "\\builtin \\test \"${PATH-}\" \\= ";
const path_restore_mid = " && (PATH=) 2>/dev/null && PATH=";
const path_restore_suffix = " || \\:; ";

const NormalizedPosixPath = struct {
    path: []const u8,
    entered_proc: bool,
};

/// When `captured` matches an unmodified system `/etc/profile` reset default,
/// returns an owned `PATH` preserving `inherited`'s valid POSIX absolute
/// entries in their original order followed by any remaining entries from
/// `captured`. Returns `null` when `captured` was not reset (including unset,
/// empty, trailing-colon, or dotfile-modified `PATH`), when `inherited` adds
/// nothing new, or when the result would exceed `max_restored_path_bytes`.
pub fn restoredPathForReset(
    alloc: Allocator,
    inherited: []const u8,
    captured: []const u8,
) Allocator.Error!?[]u8 {
    if (inherited.len == 0 or inherited.len > max_restored_path_bytes) return null;
    if (std.mem.eql(u8, captured, inherited)) return null;
    const is_user_default = std.mem.eql(u8, captured, system_user_default_path);
    const is_root_default = std.mem.eql(u8, captured, system_root_default_path);
    if (!is_root_default and !is_user_default) return null;

    // One flat buffer keeps normalized keys pinned for `seen`'s lifetime;
    // rejected and duplicate entries overwrite `norm_buf[norm_used..]`.
    const norm_buf = try alloc.alloc(u8, inherited.len);
    defer alloc.free(norm_buf);
    var norm_used: usize = 0;

    var seen: collections.StringArrayMap(void) = .empty;
    defer seen.deinit(alloc);
    var merged: std.ArrayList(u8) = .empty;
    errdefer merged.deinit(alloc);

    var has_extra = false;
    var inh_iter = std.mem.splitScalar(u8, inherited, std.Io.Dir.path.delimiter_posix);
    while (inh_iter.next()) |entry| {
        if (entry.len == 0 or !std.Io.Dir.path.isAbsolutePosix(entry)) continue;
        if (std.mem.findScalar(u8, entry, 0) != null) continue;
        const norm = normalizePosixPath(norm_buf[norm_used..], entry);
        if (norm.entered_proc) continue;
        if (is_user_default and isOneOf(norm.path, &user_excluded_paths)) continue;
        if ((try seen.getOrPut(alloc, norm.path)).found_existing) continue;
        norm_used += norm.path.len;
        if (!pathListContains(captured, norm.path)) has_extra = true;
        if (merged.items.len != 0) try merged.append(alloc, std.Io.Dir.path.delimiter_posix);
        try merged.appendSlice(alloc, entry);
    }
    if (!has_extra) {
        merged.deinit(alloc);
        return null;
    }

    var tail_iter = std.mem.splitScalar(u8, captured, std.Io.Dir.path.delimiter_posix);
    while (tail_iter.next()) |entry| {
        if ((try seen.getOrPut(alloc, entry)).found_existing) continue;
        if (merged.items.len != 0) try merged.append(alloc, std.Io.Dir.path.delimiter_posix);
        try merged.appendSlice(alloc, entry);
        if (merged.items.len > max_restored_path_bytes) {
            merged.deinit(alloc);
            return null;
        }
    }
    return try merged.toOwnedSlice(alloc);
}

/// Formats a quoted bash/zsh shell snippet that restores `inherited` `PATH`
/// entries only if startup files left `PATH` equal to `system_root_default_path`
/// or `system_user_default_path`. Returns `null` when neither branch changes
/// `PATH` or when the combined snippet exceeds `max_path_restore_snippet_bytes`.
pub fn formatPathResetRestore(
    alloc: Allocator,
    inherited: []const u8,
) Allocator.Error!?[]u8 {
    const root_restored = try restoredPathForReset(alloc, inherited, system_root_default_path);
    defer if (root_restored) |value| alloc.free(value);
    const user_restored = try restoredPathForReset(alloc, inherited, system_user_default_path);
    defer if (user_restored) |value| alloc.free(value);
    if (root_restored == null and user_restored == null) return null;

    var total_len: usize = 0;
    if (root_restored) |value| total_len += pathRestoreArmLen(system_root_default_path, value);
    if (user_restored) |value| total_len += pathRestoreArmLen(system_user_default_path, value);
    if (total_len > max_path_restore_snippet_bytes) {
        debug_trace.logf(
            "core",
            "shell path restore skipped reason=snippet_too_large bytes={d} limit={d}",
            .{ total_len, max_path_restore_snippet_bytes },
        );
        return null;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacityPrecise(alloc, total_len);
    // `root_restored` always keeps the `sbin` entries, so it can never equal
    // `system_user_default_path`; the second arm cannot overwrite the first.
    if (root_restored) |value| {
        try appendPathRestoreArm(&out, alloc, system_root_default_path, value);
    }
    if (user_restored) |value| {
        try appendPathRestoreArm(&out, alloc, system_user_default_path, value);
    }
    std.debug.assert(out.items.len == total_len);
    return try out.toOwnedSlice(alloc);
}

fn pathRestoreArmLen(default_path: []const u8, restored: []const u8) usize {
    return path_restore_prefix.len +
        shellWordLen(default_path) +
        path_restore_mid.len +
        shellWordLen(restored) +
        path_restore_suffix.len;
}

fn appendPathRestoreArm(
    out: *std.ArrayList(u8),
    alloc: Allocator,
    default_path: []const u8,
    restored: []const u8,
) Allocator.Error!void {
    try out.appendSlice(alloc, path_restore_prefix);
    try appendShellWord(out, alloc, default_path);
    try out.appendSlice(alloc, path_restore_mid);
    try appendShellWord(out, alloc, restored);
    try out.appendSlice(alloc, path_restore_suffix);
}

fn shellWordLen(word: []const u8) usize {
    var len: usize = 2;
    for (word) |byte| {
        len += if (byte == '\'') 5 else 1;
    }
    return len;
}

/// Lexically normalizes an absolute POSIX `entry` into `dst` (at least
/// `entry.len` bytes): collapses consecutive slashes including leading `//`,
/// skips `.`, resolves `..` clamped at `/`, and sets `entered_proc` whenever
/// pushing `proc` at root (catching `/proc/self/cwd/../../../../bin`, where
/// Linux follows the `cwd` symlink before resolving `..`).
fn normalizePosixPath(dst: []u8, entry: []const u8) NormalizedPosixPath {
    std.debug.assert(entry.len > 0 and entry[0] == '/' and dst.len >= entry.len);
    var len: usize = 0;
    var entered_proc = false;
    var it = std.mem.tokenizeScalar(u8, entry, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (len > 0) len = std.mem.findScalarLast(u8, dst[0..len], '/') orelse 0;
            continue;
        }
        if (len == 0 and std.mem.eql(u8, seg, "proc")) entered_proc = true;
        dst[len] = '/';
        len += 1;
        @memcpy(dst[len .. len + seg.len], seg);
        len += seg.len;
    }
    if (len == 0) {
        dst[0] = '/';
        len = 1;
    }
    return .{ .path = dst[0..len], .entered_proc = entered_proc };
}

fn pathListContains(list: []const u8, needle: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, std.Io.Dir.path.delimiter_posix);
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry, needle)) return true;
    }
    return false;
}

pub fn buildBootstrapWithPathRestore(
    alloc: Allocator,
    kind: ShellKind,
    executable: []const u8,
    control_path: []const u8,
    nonce: []const u8,
    command_path: ?[]const u8,
    identity: child_env.Identity,
    variables: []const contracts.EnvironmentVariable,
    path_restore: ?[]const u8,
) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);

    // Its own first line: a shell echoes each line it reads under `set -v`, so
    // the line that holds the values is read only after verbose and xtrace
    // are off, and no value, such as the `fx mcp call` token, reaches the
    // terminal (`tests/e2e/mcp-stdio.test.ts` "a tty command's fx mcp call
    // token never shows, even when the shell's startup files set -v").
    try output.appendSlice(alloc, "set +x +v\n");
    // The shell's startup files run before this text, so each value here
    // wins over one they set, and a value fx has none for is unset.
    for (child_env.variables(identity, .{ .identity = experiments.on(.child_cooperation) })) |variable| {
        // fx has no value of its own, so the shell's own stands.
        if (variable.keep_inherited) continue;
        if (variable.value) |value| {
            try appendExport(&output, alloc, variable.name, value);
        } else {
            try output.appendSlice(alloc, "unset ");
            try output.appendSlice(alloc, variable.name);
            try output.appendSlice(alloc, "; ");
        }
    }
    if (path_restore) |snippet| try output.appendSlice(alloc, snippet);
    for (variables) |variable| try appendExport(&output, alloc, variable.name, variable.value);
    if (command_path) |path| {
        try output.appendSlice(alloc, "fx_terminal_command=$(< ");
        try appendShellWord(&output, alloc, path);
        try output.appendSlice(alloc, ") || exit 125; ");
    }
    try appendMarker(&output, alloc, executable, control_path, nonce, "shell-ready");
    if (command_path) |_| {
        try output.appendSlice(alloc, " || exit 125; ");
        try appendMarker(
            &output,
            alloc,
            executable,
            control_path,
            nonce,
            "command-started",
        );
        try output.appendSlice(alloc, " || exit 125; ");
        try output.appendSlice(alloc, switch (kind) {
            .zsh => zsh_command_prelude,
            .bash => bash_unshadow_builtin,
        });
        try output.appendSlice(
            alloc,
            "builtin eval -- \"$fx_terminal_command\"; " ++
                "fx_terminal_status=$?; exit \"$fx_terminal_status\"\n",
        );
    } else {
        try output.appendSlice(alloc, " || exit 125\n");
    }
    return output.toOwnedSlice(alloc);
}

fn appendExport(
    output: *std.ArrayList(u8),
    alloc: Allocator,
    name: []const u8,
    value: []const u8,
) Allocator.Error!void {
    try output.appendSlice(alloc, "export ");
    try output.appendSlice(alloc, name);
    try output.append(alloc, '=');
    try appendShellWord(output, alloc, value);
    try output.appendSlice(alloc, "; ");
}

pub fn buildSourceCommand(
    alloc: Allocator,
    bootstrap_path: []const u8,
) Allocator.Error![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);
    try output.appendSlice(alloc, ". ");
    try appendShellWord(&output, alloc, bootstrap_path);
    try output.append(alloc, '\n');
    return output.toOwnedSlice(alloc);
}

fn appendMarker(
    output: *std.ArrayList(u8),
    alloc: Allocator,
    executable: []const u8,
    control_path: []const u8,
    nonce: []const u8,
    event: []const u8,
) Allocator.Error!void {
    try appendShellWord(output, alloc, executable);
    inline for (.{
        "--fx-internal-terminal-control",
        control_path,
        nonce,
        event,
    }) |word| {
        try output.append(alloc, ' ');
        try appendShellWord(output, alloc, word);
    }
}

fn appendShellWord(
    output: *std.ArrayList(u8),
    alloc: Allocator,
    word: []const u8,
) Allocator.Error!void {
    try output.append(alloc, '\'');
    for (word) |byte| {
        if (byte == '\'') {
            try output.appendSlice(alloc, "'\"'\"'");
        } else {
            try output.append(alloc, byte);
        }
    }
    try output.append(alloc, '\'');
}

fn skipWithoutProbing() !void {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
}

fn isOneOf(path: []const u8, candidates: []const []const u8) bool {
    for (candidates) |candidate| {
        if (std.mem.eql(u8, candidate, path)) return true;
    }
    return false;
}

/// Test double for a `FallbackProbe`: `executable` lists the paths it accepts,
/// and `asked` records each path it was asked about, in order. Tests run one
/// at a time, so the state is reset at the start of each test.
const FakeProbe = struct {
    var executable: []const []const u8 = &.{};
    var asked: [8][]const u8 = undefined;
    var asked_count: usize = 0;

    fn reset(executable_paths: []const []const u8) void {
        executable = executable_paths;
        asked_count = 0;
    }

    fn probe(path: []const u8) bool {
        if (asked_count < asked.len) asked[asked_count] = path;
        asked_count += 1;
        return isOneOf(path, executable);
    }

    fn askedPaths() []const []const u8 {
        return asked[0..@min(asked_count, asked.len)];
    }
};

fn expectOnlyFixedCandidates(candidates: []const []const u8, asked_paths: []const []const u8) !void {
    for (asked_paths) |asked_path| {
        try std.testing.expect(isOneOf(asked_path, candidates));
    }
}

fn writeTestFile(dir: std.Io.Dir, io: std.Io, name: []const u8, mode: std.posix.mode_t) !void {
    const file = try dir.createFile(io, name, .{});
    defer file.close(io);
    try file.setPermissions(io, std.Io.File.Permissions.fromMode(mode));
}

test "shell fallback keeps the platform default when it is executable" {
    try skipWithoutProbing();
    const platform_default = fallbackCandidates()[0];
    const executable = [_][]const u8{platform_default};
    FakeProbe.reset(&executable);
    try std.testing.expectEqualStrings(platform_default, fallbackLoginShellFrom(fallbackCandidates(), FakeProbe.probe));
    try std.testing.expectEqual(@as(usize, 1), FakeProbe.asked_count);
    try std.testing.expectEqualStrings(platform_default, FakeProbe.askedPaths()[0]);
}

test "shell fallback picks the next executable when the default is missing" {
    try skipWithoutProbing();
    const executable = [_][]const u8{"/usr/bin/bash"};
    FakeProbe.reset(&executable);
    try std.testing.expectEqualStrings("/usr/bin/bash", fallbackLoginShellFrom(&bash_fallbacks, FakeProbe.probe));
    try std.testing.expectEqual(@as(usize, 2), FakeProbe.asked_count);
    try std.testing.expectEqualStrings("/bin/bash", FakeProbe.askedPaths()[0]);
}

test "shell fallback finds NixOS system bash for store and profile nushell" {
    try skipWithoutProbing();
    const executable = [_][]const u8{"/run/current-system/sw/bin/bash"};
    const logins = [_][]const u8{
        "/run/current-system/sw/bin/nu",
        "/nix/store/abc123-nushell-0.1/bin/nu",
    };
    for (logins) |login| {
        FakeProbe.reset(&executable);
        const picked = try supportedLoginShellWithProbe(login, &bash_fallbacks, FakeProbe.probe);
        try std.testing.expectEqualStrings("/run/current-system/sw/bin/bash", picked);
        try expectOnlyFixedCandidates(&bash_fallbacks, FakeProbe.askedPaths());
    }
}

test "shell fallback skips candidates that are not executable" {
    try skipWithoutProbing();
    const executable = [_][]const u8{"/run/current-system/sw/bin/bash"};
    FakeProbe.reset(&executable);
    try std.testing.expectEqualStrings(
        "/run/current-system/sw/bin/bash",
        fallbackLoginShellFrom(&bash_fallbacks, FakeProbe.probe),
    );
    try std.testing.expectEqual(@as(usize, 3), FakeProbe.asked_count);
}

test "shell fallback returns the default when no candidate is executable" {
    try skipWithoutProbing();
    FakeProbe.reset(&.{});
    try std.testing.expectEqualStrings("/bin/bash", fallbackLoginShellFrom(&bash_fallbacks, FakeProbe.probe));
    try std.testing.expectEqual(bash_fallbacks.len, FakeProbe.asked_count);
}

test "shell fallback never probes for bash, zsh, or relative login shells" {
    try skipWithoutProbing();
    FakeProbe.reset(&.{});
    try std.testing.expectEqualStrings(
        "/bin/bash",
        try supportedLoginShellWithProbe("/bin/bash", &bash_fallbacks, FakeProbe.probe),
    );
    try std.testing.expectEqualStrings(
        "/run/current-system/sw/bin/bash",
        try supportedLoginShellWithProbe("/run/current-system/sw/bin/bash", &bash_fallbacks, FakeProbe.probe),
    );
    try std.testing.expectEqualStrings(
        "/nix/profile/bin/zsh",
        try supportedLoginShellWithProbe("/nix/profile/bin/zsh", &bash_fallbacks, FakeProbe.probe),
    );
    try std.testing.expectError(
        error.RelativeShellPath,
        supportedLoginShellWithProbe("nu", &bash_fallbacks, FakeProbe.probe),
    );
    try std.testing.expectError(
        error.MissingLoginShell,
        supportedLoginShellWithProbe(null, &bash_fallbacks, FakeProbe.probe),
    );
    try std.testing.expectEqual(@as(usize, 0), FakeProbe.asked_count);
}

test "shell fallback orders macOS zsh candidates" {
    try skipWithoutProbing();
    const system_zsh = [_][]const u8{ "/usr/bin/zsh", "/run/current-system/sw/bin/zsh" };
    FakeProbe.reset(&system_zsh);
    try std.testing.expectEqualStrings("/usr/bin/zsh", fallbackLoginShellFrom(&zsh_fallbacks, FakeProbe.probe));

    const nixos_zsh = [_][]const u8{"/run/current-system/sw/bin/zsh"};
    FakeProbe.reset(&nixos_zsh);
    try std.testing.expectEqualStrings(
        "/run/current-system/sw/bin/zsh",
        fallbackLoginShellFrom(&zsh_fallbacks, FakeProbe.probe),
    );

    FakeProbe.reset(&.{});
    try std.testing.expectEqualStrings("/bin/zsh", fallbackLoginShellFrom(&zsh_fallbacks, FakeProbe.probe));
}

test "isExecutableRegularFile accepts only executable regular files" {
    try skipWithoutProbing();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");

    try tmp.dir.createDirPath(io, "dir");
    try writeTestFile(tmp.dir, io, "plain", 0o644);
    try writeTestFile(tmp.dir, io, "exec", 0o755);
    try tmp.dir.symLink(io, "exec", "link", .{});
    try tmp.dir.symLink(io, "missing", "dangling", .{});
    try tmp.dir.symLink(io, "loop_b", "loop_a", .{});
    try tmp.dir.symLink(io, "loop_a", "loop_b", .{});

    const expectations = [_]struct { name: []const u8, usable: bool }{
        .{ .name = "missing", .usable = false },
        .{ .name = "dir", .usable = false },
        .{ .name = "plain", .usable = false },
        .{ .name = "exec", .usable = true },
        .{ .name = "link", .usable = true },
        .{ .name = "dangling", .usable = false },
        .{ .name = "loop_a", .usable = false },
    };
    for (expectations) |expectation| {
        const path = try alloc.print("{s}/{s}", .{ root, expectation.name });
        try std.testing.expectEqual(expectation.usable, isExecutableRegularFile(path));
    }
}

test "resolver builds Bash and zsh interactive argv" {
    const bash = try resolve("/bin/bash", .user_login);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "/bin/bash", "--login", "-i" },
        bash.argv(),
    );

    const zsh = try resolve(
        null,
        .{ .executable = .{ .path = "/bin/zsh" } },
    );
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "/bin/zsh", "-l", "-i" },
        zsh.argv(),
    );
}

test "resolver makes clean startup explicit" {
    const bash = try resolve(
        null,
        .{ .executable = .{ .path = "/usr/local/bin/bash", .clean_start = true } },
    );
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "/usr/local/bin/bash", "--noprofile", "--norc", "-i" },
        bash.argv(),
    );

    const zsh = try resolve(
        null,
        .{ .executable = .{ .path = "/bin/zsh", .clean_start = true } },
    );
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "/bin/zsh", "-f", "-i" },
        zsh.argv(),
    );
}

test "shell environments bind executable path and startup mode" {
    const alloc = std.testing.allocator;
    const clean = try environmentForShellSpec(
        alloc,
        null,
        .{ .executable = .{ .path = "/bin/bash", .clean_start = true } },
    );
    defer switch (clean) {
        .clean => |path| alloc.free(@constCast(path)),
        else => {},
    };
    try std.testing.expectEqualStrings("/bin/bash", clean.clean);

    const user = try environmentForShellSpec(
        alloc,
        null,
        .{ .executable = .{ .path = "/bin/bash" } },
    );
    defer switch (user) {
        .user => |path| alloc.free(@constCast(path)),
        else => {},
    };
    try std.testing.expectEqualStrings("/bin/bash", user.user);
    try std.testing.expect(!clean.eql(user));
}

test "resolver rejects missing relative and unsupported shells" {
    try std.testing.expectError(
        error.MissingLoginShell,
        resolve(null, .user_login),
    );
    try std.testing.expectError(
        error.RelativeShellPath,
        resolve(null, .{ .executable = .{ .path = "zsh" } }),
    );
    try std.testing.expectError(
        error.UnsupportedShell,
        resolve(null, .{ .executable = .{ .path = "/bin/fish" } }),
    );
}

test "login shell resolution falls back without accepting explicit unsupported shells" {
    const expected = fallbackLoginShellFrom(fallbackCandidates(), isExecutableRegularFile);
    const fallback = try resolve("/opt/homebrew/bin/fish", .user_login);
    try std.testing.expectEqualStrings(expected, fallback.path);
    if (builtin.target.os.tag == .macos) {
        try std.testing.expectEqualSlices(
            []const u8,
            &.{ "/bin/zsh", "-l", "-i" },
            fallback.argv(),
        );
    } else {
        try std.testing.expectEqualSlices(
            []const u8,
            &.{ expected, "--login", "-i" },
            fallback.argv(),
        );
    }

    try std.testing.expectError(
        error.UnsupportedShell,
        resolve(null, .{ .executable = .{ .path = "/opt/homebrew/bin/fish" } }),
    );
}

test "captured profiles use exact non-PTY argv" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bash_clean = try capturedInvocation(arena, .{ .clean = "/bin/bash" }, "printf clean");
    const expected_bash_clean = [_][]const u8{
        "/bin/bash",
        "--noprofile",
        "--norc",
        "-c",
        clean_bash_launcher,
    };
    try std.testing.expectEqual(expected_bash_clean.len, bash_clean.argv().len);
    for (&expected_bash_clean, bash_clean.argv()) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
        try std.testing.expect(std.mem.find(u8, actual, "printf clean") == null);
    }
    const bash_user = try capturedInvocation(arena, .{ .user = "/bin/bash" }, "printf user");
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "/bin/bash", "--login", "-O", "expand_aliases", "-c", "printf user" },
        bash_user.argv(),
    );
    const zsh_clean = try capturedInvocation(arena, .{ .clean = "/bin/zsh" }, "printf clean");
    const expected_zsh_clean = [_][]const u8{
        "/bin/zsh",
        "-f",
        "-c",
        clean_zsh_launcher,
    };
    try std.testing.expectEqual(expected_zsh_clean.len, zsh_clean.argv().len);
    for (&expected_zsh_clean, zsh_clean.argv()) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
        try std.testing.expect(std.mem.find(u8, actual, "printf clean") == null);
    }
    const zsh_user = try capturedInvocation(arena, .{ .user = "/bin/zsh" }, "printf user");
    const expected_zsh_user = [_][]const u8{
        "/bin/zsh",
        "-l",
        "-i",
        "-c",
        "(( ${+functions[builtin]} )) && \\unfunction builtin; \\builtin unsetopt equals nomatch; \\builtin trap - TERM; printf user",
    };
    try std.testing.expectEqual(expected_zsh_user.len, zsh_user.argv().len);
    for (&expected_zsh_user, zsh_user.argv()) |expected, actual| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "snapshot script turns off zsh equals and nomatch after the replay" {
    const zsh = try snapshotScript(std.testing.allocator, .zsh, "builtin setopt equals nomatch", "echo ======");
    defer std.testing.allocator.free(zsh);
    try std.testing.expectEqualStrings(
        "builtin setopt equals nomatch\n__fx_snapshot_restored=1\n" ++
            "(( ${+functions[builtin]} )) && \\unfunction builtin; \\builtin unsetopt equals nomatch; \\builtin eval -- 'echo ======' </dev/null 2>&9 9>&-\n",
        zsh,
    );

    const bash = try snapshotScript(std.testing.allocator, .bash, "", "echo ======");
    defer std.testing.allocator.free(bash);
    try std.testing.expectEqualStrings(
        "__fx_snapshot_restored=1\n\\builtin eval -- 'echo ======' </dev/null 2>&9 9>&-\n",
        bash,
    );
}

test "snapshot bootstrap hides replay errors and restores stderr afterwards" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tail = "if [[ -z ${__fx_snapshot_restored-} ]]; then \\builtin printf '%s' 'marker' >&2; " ++
        "\\builtin exit 125; fi; case $__fx_snapshot_status in 129|130|137|143) " ++
        "\\builtin kill -$((__fx_snapshot_status - 128)) $$;; esac; \\builtin exit $__fx_snapshot_status";

    const zsh = try snapshotInvocation(arena, "/bin/zsh", "marker");
    try std.testing.expectEqualStrings(
        "\\builtin exec 9>&2 2>/dev/null; \\builtin source /dev/fd/0; __fx_snapshot_status=$?; " ++
            "\\builtin exec 2>&9 9>&-; " ++ tail,
        zsh.argv()[zsh.argv().len - 1],
    );

    const bash = try snapshotInvocation(arena, "/bin/bash", "marker");
    try std.testing.expectEqualStrings(
        "exec 9>&2 2>/dev/null; if (( BASH_VERSINFO[0] < 4 )); then \\builtin eval -- \"$(< /dev/fd/0)\"; " ++
            "else \\builtin source /dev/fd/0; fi; __fx_snapshot_status=$?; " ++
            "\\builtin unset -f exec; exec 2>&9 9>&-; " ++ tail,
        bash.argv()[bash.argv().len - 1],
    );
}

test "profile normalization defaults captured and persistent execution to user" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expect((try environment(arena, "/bin/bash", null)).eql(.{ .user = "/bin/bash" }));
    try std.testing.expect((try environment(arena, "/bin/zsh", null)).eql(.{ .user = "/bin/zsh" }));
    try std.testing.expect((try environment(arena, "/bin/zsh", .clean)).eql(.{ .clean = "/bin/zsh" }));
    try std.testing.expect((try environment(arena, "/bin/zsh", .user)).eql(.{ .user = "/bin/zsh" }));
    try std.testing.expectEqual(contracts.ShellSpec.user_login, try profileShell(arena, "/bin/zsh", .user));
    try std.testing.expectEqualStrings(
        "/bin/zsh",
        (try profileShell(arena, "/bin/zsh", .clean)).executable.path,
    );
}

test "unsupported login shell profiles fall back for captured and persistent execution" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fallback = fallbackLoginShellFrom(fallbackCandidates(), isExecutableRegularFile);
    const user_environment = try environment(arena, "/opt/homebrew/bin/fish", .user);
    const clean_environment = try environment(arena, "/opt/homebrew/bin/fish", .clean);
    try std.testing.expect(user_environment.eql(.{ .user = fallback }));
    try std.testing.expect(clean_environment.eql(.{ .clean = fallback }));

    const user_invocation = try capturedInvocation(arena, user_environment, "printf user");
    const clean_invocation = try capturedInvocation(arena, clean_environment, "printf clean");
    try std.testing.expectEqualStrings(fallback, user_invocation.path);
    try std.testing.expectEqualStrings(fallback, clean_invocation.path);

    try std.testing.expectEqualStrings(
        fallback,
        (try profileShell(arena, "/opt/homebrew/bin/fish", .user)).executable.path,
    );
    try std.testing.expectEqualStrings(
        fallback,
        (try profileShell(arena, "/opt/homebrew/bin/fish", .clean)).executable.path,
    );
}

test "while child_cooperation is off, a terminal's shell unsets the chat, agent, outer chat, and fx path, and leaves a person's own FX_SOCKET and FX_TOKEN" {
    experiments.forceForTest(.child_cooperation, false);
    defer experiments.forceForTest(.child_cooperation, true);
    const bootstrap = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .bash,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        null,
        .{ .session_id = "chat-1", .agent = "reviewer", .parent_session_id = "outer-chat", .executable = "/opt/fx/bin/fx" },
        &.{},
        null,
    );
    defer std.testing.allocator.free(bootstrap);
    try std.testing.expectEqualStrings(
        "set +x +v\nexport AI_AGENT='fx'; unset FX_SESSION_ID; unset FX_AGENT; unset FX_PARENT_SESSION_ID; unset FX_BIN; unset FX_MCP_CALL_SOCKET; unset FX_MCP_CALL_TOKEN; '/tmp/fx' '--fx-internal-terminal-control' " ++
            "'/tmp/control' 'nonce' 'shell-ready' || exit 125\n",
        bootstrap,
    );
}

test "bootstrap quotes private paths and separates command completion" {
    const commandless = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .zsh,
        "/tmp/fx'bin",
        "/tmp/control",
        "nonce",
        null,
        .{},
        &.{},
        null,
    );
    defer std.testing.allocator.free(commandless);
    try std.testing.expectEqualStrings(
        "set +x +v\nexport AI_AGENT='fx'; unset FX_SESSION_ID; unset FX_AGENT; unset FX_PARENT_SESSION_ID; unset FX_BIN; unset FX_SOCKET; unset FX_TOKEN; unset FX_MCP_CALL_SOCKET; unset FX_MCP_CALL_TOKEN; '/tmp/fx'\"'\"'bin' '--fx-internal-terminal-control' " ++
            "'/tmp/control' 'nonce' 'shell-ready' || exit 125\n",
        commandless,
    );

    const empty_session = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .bash,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        null,
        .{ .session_id = "" },
        &.{},
        null,
    );
    defer std.testing.allocator.free(empty_session);
    try std.testing.expectEqualStrings(
        "set +x +v\nexport AI_AGENT='fx'; unset FX_SESSION_ID; unset FX_AGENT; unset FX_PARENT_SESSION_ID; unset FX_BIN; unset FX_SOCKET; unset FX_TOKEN; unset FX_MCP_CALL_SOCKET; unset FX_MCP_CALL_TOKEN; '/tmp/fx' '--fx-internal-terminal-control' " ++
            "'/tmp/control' 'nonce' 'shell-ready' || exit 125\n",
        empty_session,
    );

    const with_session = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .zsh,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        null,
        .{ .session_id = "chat'1", .agent = "reviewer/helper", .parent_session_id = "outer'chat", .executable = "/opt/fx'bin" },
        &.{},
        null,
    );
    defer std.testing.allocator.free(with_session);
    try std.testing.expectEqualStrings(
        "set +x +v\nexport AI_AGENT='fx'; export FX_SESSION_ID='chat'\"'\"'1'; export FX_AGENT='reviewer/helper'; " ++
            "export FX_PARENT_SESSION_ID='outer'\"'\"'chat'; export FX_BIN='/opt/fx'\"'\"'bin'; unset FX_SOCKET; unset FX_TOKEN; unset FX_MCP_CALL_SOCKET; unset FX_MCP_CALL_TOKEN; '/tmp/fx' '--fx-internal-terminal-control' " ++
            "'/tmp/control' 'nonce' 'shell-ready' || exit 125\n",
        with_session,
    );

    const command = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .zsh,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        "/tmp/command",
        .{},
        &.{},
        null,
    );
    defer std.testing.allocator.free(command);
    try std.testing.expect(
        std.mem.find(u8, command, "'command-started'") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, command, "|| exit 125; (( ${+functions[builtin]} )) && \\unfunction builtin; \\builtin unsetopt equals nomatch; builtin eval --") != null,
    );
    try std.testing.expect(
        std.mem.find(u8, command, "exit \"$fx_terminal_status\"") != null,
    );

    const bash_command = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .bash,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        "/tmp/command",
        .{},
        &.{},
        null,
    );
    defer std.testing.allocator.free(bash_command);
    try std.testing.expect(
        std.mem.find(u8, bash_command, "|| exit 125; \\unset -f builtin; builtin eval --") != null,
    );
    try std.testing.expect(std.mem.find(u8, bash_command, "unsetopt") == null);

    const source = try buildSourceCommand(
        std.testing.allocator,
        "/tmp/bootstrap'file",
    );
    defer std.testing.allocator.free(source);
    try std.testing.expectEqualStrings(
        ". '/tmp/bootstrap'\"'\"'file'\n",
        source,
    );
}

test "bootstrap exports the start's own variables, quoted, after the agent's, so a command in the terminal can reach the fx mcp call bridge" {
    const bootstrap = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .bash,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        null,
        .{ .session_id = "chat-1" },
        &.{
            .{ .name = "FX_MCP_CALL_SOCKET", .value = "/tmp/fx-mcp call'1/sock" },
            .{ .name = "FX_MCP_CALL_TOKEN", .value = "00ff" },
        },
        null,
    );
    defer std.testing.allocator.free(bootstrap);
    try std.testing.expectEqualStrings(
        "set +x +v\nexport AI_AGENT='fx'; export FX_SESSION_ID='chat-1'; unset FX_AGENT; unset FX_PARENT_SESSION_ID; unset FX_BIN; unset FX_SOCKET; unset FX_TOKEN; unset FX_MCP_CALL_SOCKET; unset FX_MCP_CALL_TOKEN; " ++
            "export FX_MCP_CALL_SOCKET='/tmp/fx-mcp call'\"'\"'1/sock'; export FX_MCP_CALL_TOKEN='00ff'; " ++
            "'/tmp/fx' '--fx-internal-terminal-control' '/tmp/control' 'nonce' 'shell-ready' || exit 125\n",
        bootstrap,
    );
}

fn checkBootstrapAllocationFailures(alloc: Allocator) !void {
    const bootstrap = try buildBootstrapWithPathRestore(
        alloc,
        .zsh,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        "/tmp/command",
        .{ .session_id = "child-session-1" },
        &.{.{ .name = "FX_MCP_CALL_TOKEN", .value = "00ff" }},
        null,
    );
    defer alloc.free(bootstrap);
    const source = try buildSourceCommand(alloc, "/tmp/bootstrap");
    defer alloc.free(source);
}

test "bootstrap construction cleans every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkBootstrapAllocationFailures,
        .{},
    );
}

test "the runner launch is /bin/sh -c with the exec text unchanged, without a login flag" {
    // The text `launch.invocation` writes for a runner whose root has a space, a single
    // quote and a dollar, and whose command has a quote and a dollar.
    const text = "exec /opt/fx/fx __fx_runner__ run --root '/Users/example/my repo'\\''s $x' -- 'echo '\\''a b'\\'' $HOME'";
    const invocation = runnerLaunch(text);
    try std.testing.expectEqualStrings("/bin/sh", invocation.path);
    const argv = invocation.argv();
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("/bin/sh", argv[0]);
    try std.testing.expectEqualStrings("-c", argv[1]);
    try std.testing.expectEqualStrings(text, argv[2]);
    for (argv) |word| try std.testing.expect(!std.mem.eql(u8, word, "-l"));
}

test "shell_resolver capture scripts inflate byte for byte" {
    try std.testing.expectEqualStrings(@embedFile("capture_zsh_script.txt"), cold_blob.shell_capture.slice(0));
    try std.testing.expectEqualStrings(@embedFile("capture_bash_script.txt"), cold_blob.shell_capture.slice(1));
}

test "restoredPathForReset preserves order only on exact system defaults" {
    const alloc = std.testing.allocator;

    // Debian/Alpine root reset: inherited entries stay ahead of /usr/local/bin.
    const root_res = (try restoredPathForReset(
        alloc,
        "/opt/venv/bin:/root/.local/bin:/go/bin:/usr/local/go/bin:/usr/local/bin/::rel/bin:~/bin:/proc/self/cwd:/proc/thread-self/cwd/:/go/bin",
        system_root_default_path,
    )).?;
    defer alloc.free(root_res);
    try std.testing.expectEqualStrings(
        "/opt/venv/bin:/root/.local/bin:/go/bin:/usr/local/go/bin:/usr/local/bin/:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin",
        root_res,
    );

    // Debian non-root reset: keeps tool dirs ahead of /usr/local/bin and /usr/games, skips sbin.
    const user_res = (try restoredPathForReset(
        alloc,
        "/opt/venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        system_user_default_path,
    )).?;
    defer alloc.free(user_res);
    try std.testing.expectEqualStrings(
        "/opt/venv/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/games:/usr/games",
        user_res,
    );

    // Non-root with only sbin extras returns null (does not re-inject sbin).
    try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(
        alloc,
        system_root_default_path,
        system_user_default_path,
    ));

    // Equal, subset, empty, relative-only, trailing-slash-only, or non-reset paths return null.
    const noops = [_]struct { inh: []const u8, cap: []const u8 }{
        .{ .inh = "", .cap = system_root_default_path },
        .{ .inh = system_root_default_path, .cap = system_root_default_path },
        .{ .inh = "/usr/local/bin/:/usr/bin:/bin", .cap = system_root_default_path },
        .{ .inh = "::rel:.:..", .cap = system_root_default_path },
        .{ .inh = "/opt/nul\x00/bin", .cap = system_root_default_path },
        .{ .inh = "/opt/conda/envs/ml/bin:/usr/bin", .cap = "/opt/conda/bin:/usr/bin" },
        .{ .inh = "/opt/homebrew/bin:/usr/bin", .cap = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" },
        .{ .inh = "/opt/bin:/usr/bin", .cap = "" },
        .{ .inh = "/opt/bin:/usr/bin", .cap = "/usr/bin:/bin" },
        .{ .inh = "/opt/bin:/usr/bin", .cap = system_root_default_path ++ ":" },
    };
    for (noops) |case| {
        try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(alloc, case.inh, case.cap));
    }

    // Oversized inherited PATH is skipped to stay safely below MAX_ARG_STRLEN.
    const huge = try alloc.alloc(u8, max_restored_path_bytes + 2);
    defer alloc.free(huge);
    @memset(huge, 'a');
    huge[0] = '/';
    try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(alloc, huge, system_root_default_path));
}

test "formatPathResetRestore quotes special characters and skips no-ops" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?[]u8, null), try formatPathResetRestore(alloc, "/usr/bin:/bin"));

    const snippet = (try formatPathResetRestore(alloc, "/opt/my's $bin:/usr/bin")).?;
    defer alloc.free(snippet);
    try std.testing.expect(std.mem.startsWith(u8, snippet, "\\builtin \\test \"${PATH-}\" \\= "));
    try std.testing.expect(std.mem.find(u8, snippet, " && (PATH=) 2>/dev/null && PATH='/opt/my'\"'\"'s $bin:") != null);
    try std.testing.expect(std.mem.endsWith(u8, snippet, " || \\:; "));
}

test "restoredPathForReset normalizes POSIX paths for proc, sbin, and dedup" {
    const alloc = std.testing.allocator;
    const proc_entries =
        "/proc:/proc/:/proc//self/cwd://proc/self/cwd:/proc/./self/cwd:/proc/self/cwd/.:/proc/123/cwd:/proc/self/cwd/../../../../bin:/usr/../proc/bin";
    try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(alloc, proc_entries, system_root_default_path));
    try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(alloc, proc_entries, system_user_default_path));

    const sbin_entries = "/usr//sbin://sbin:/usr/./sbin:/usr/local/sbin/.:/usr/bin/../sbin";
    try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(alloc, sbin_entries, system_user_default_path));
    try std.testing.expectEqual(@as(?[]u8, null), try restoredPathForReset(alloc, "/usr//bin:/usr/./bin", system_root_default_path));

    const mixed_user = (try restoredPathForReset(
        alloc,
        proc_entries ++ ":" ++ sbin_entries ++ ":/proc2/bin:/process/bin:/opt/proc/bin:/sbin2:/opt/sbin:/usr/sbin/sub",
        system_user_default_path,
    )).?;
    defer alloc.free(mixed_user);
    try std.testing.expectEqualStrings(
        "/proc2/bin:/process/bin:/opt/proc/bin:/sbin2:/opt/sbin:/usr/sbin/sub:" ++ system_user_default_path,
        mixed_user,
    );

    const deduped = (try restoredPathForReset(alloc, "/opt/x/../bin:/opt/bin:/..:/", system_root_default_path)).?;
    defer alloc.free(deduped);
    try std.testing.expectEqualStrings("/opt/x/../bin:/..:" ++ system_root_default_path, deduped);
}

test "formatPathResetRestore enforces combined snippet byte cap" {
    const alloc = std.testing.allocator;
    const ascii_65k = try alloc.alloc(u8, 65 * 1024);
    defer alloc.free(ascii_65k);
    @memset(ascii_65k, 'a');
    ascii_65k[0] = '/';
    try std.testing.expectEqual(@as(?[]u8, null), try formatPathResetRestore(alloc, ascii_65k));
    try std.testing.expectEqual(@as(?[]u8, null), try formatPathResetRestore(alloc, ascii_65k[0 .. 20 * 1024]));

    const quotes_14k = try alloc.alloc(u8, 14 * 1024);
    defer alloc.free(quotes_14k);
    @memset(quotes_14k, '\'');
    quotes_14k[0] = '/';
    try std.testing.expectEqual(@as(?[]u8, null), try formatPathResetRestore(alloc, quotes_14k));

    const fixed_overhead = pathRestoreArmLen(system_root_default_path, ":" ++ system_root_default_path) +
        pathRestoreArmLen(system_user_default_path, ":" ++ system_user_default_path);
    const max_entry_len = (max_path_restore_snippet_bytes - fixed_overhead) / 2;
    const fit = (try formatPathResetRestore(alloc, ascii_65k[0..max_entry_len])).?;
    defer alloc.free(fit);
    try std.testing.expect(fit.len <= max_path_restore_snippet_bytes);
    try std.testing.expectEqual(@as(?[]u8, null), try formatPathResetRestore(alloc, ascii_65k[0 .. max_entry_len + 1]));

    const non_utf8 = (try formatPathResetRestore(alloc, "/opt/x\xff/bin:/usr/bin")).?;
    defer alloc.free(non_utf8);
    try std.testing.expect(std.mem.find(u8, non_utf8, "/opt/x\xff/bin") != null);
}

test "buildBootstrapWithPathRestore places path restore before start variables" {
    const snippet = (try formatPathResetRestore(std.testing.allocator, "/opt/fx-tools/bin")).?;
    defer std.testing.allocator.free(snippet);
    const bootstrap = try buildBootstrapWithPathRestore(
        std.testing.allocator,
        .bash,
        "/tmp/fx",
        "/tmp/control",
        "nonce",
        null,
        .{},
        &.{.{ .name = "FX_MCP_CALL_TOKEN", .value = "00ff" }},
        snippet,
    );
    defer std.testing.allocator.free(bootstrap);
    const restore_pos = std.mem.find(u8, bootstrap, snippet) orelse return error.TestUnexpectedResult;
    const export_pos = std.mem.find(u8, bootstrap, "export FX_MCP_CALL_TOKEN='00ff'; ") orelse return error.TestUnexpectedResult;
    const ready_pos = std.mem.find(u8, bootstrap, "'shell-ready'") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, bootstrap, "set +x +v\n"));
    try std.testing.expect(restore_pos < export_pos);
    try std.testing.expect(export_pos < ready_pos);
}

test "formatPathResetRestore snippet runs safely in real bash and zsh" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const snippet = (try formatPathResetRestore(alloc, "/opt/fx-tools/bin:/usr/sbin")).?;
    defer alloc.free(snippet);

    const root_expected = "/opt/fx-tools/bin:/usr/sbin:/usr/local/sbin:/usr/local/bin:/usr/bin:/sbin:/bin";
    const user_expected = "/opt/fx-tools/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/games:/usr/games";
    const upper_root = "/USR/LOCAL/SBIN:/USR/LOCAL/BIN:/USR/SBIN:/USR/BIN:/SBIN:/BIN";

    const Case = struct {
        setup: []const u8,
        expected: []const u8,
        bash_only: bool = false,
    };
    const cases = [_]Case{
        .{ .setup = "set -euo pipefail\nPATH='" ++ system_root_default_path ++ "'\n", .expected = root_expected },
        .{ .setup = "set -euo pipefail\nPATH='" ++ system_user_default_path ++ "'\n", .expected = user_expected },
        .{ .setup = "set -euo pipefail\nPATH='/opt/custom/bin:/usr/bin'\n", .expected = "/opt/custom/bin:/usr/bin" },
        .{ .setup = "set -euo pipefail\nPATH='" ++ upper_root ++ "'\n", .expected = upper_root },
        .{ .setup = "set -euo pipefail\nshopt -s nocasematch\nPATH='" ++ upper_root ++ "'\n", .expected = upper_root, .bash_only = true },
        .{ .setup = "set -euo pipefail\nPATH='" ++ system_root_default_path ++ "'\nreadonly PATH\n", .expected = system_root_default_path },
        .{ .setup = "set -euo pipefail\nPATH='" ++ system_user_default_path ++ "'\nreadonly PATH\n", .expected = system_user_default_path },
        .{
            .setup = "set -euo pipefail\nalias case='echo HIJ #'\nalias if='echo HIJ #'\n" ++
                "alias test='echo HIJ #'\nalias :='echo HIJ #'\nPATH='" ++ system_root_default_path ++ "'\n",
            .expected = root_expected,
        },
    };
    const ShellSpec = struct {
        path: []const u8,
        flags: []const []const u8,
        is_bash: bool,
    };
    const shells = [_]ShellSpec{
        .{ .path = "/bin/bash", .flags = &.{ "--noprofile", "--norc", "-O", "expand_aliases" }, .is_bash = true },
        .{ .path = "/bin/zsh", .flags = &.{"-f"}, .is_bash = false },
    };

    var ran_any = false;
    for (shells) |shell| {
        std.Io.Dir.accessAbsolute(std.testing.io, shell.path, .{}) catch continue;
        ran_any = true;
        for (cases) |case| {
            if (case.bash_only and !shell.is_bash) continue;
            const script = try alloc.print("{s}{s}printf '%s' \"$PATH\"\n", .{ case.setup, snippet });
            defer alloc.free(script);
            var argv_buf: [8][]const u8 = undefined;
            var argv_len: usize = 0;
            argv_buf[argv_len] = shell.path;
            argv_len += 1;
            for (shell.flags) |flag| {
                argv_buf[argv_len] = flag;
                argv_len += 1;
            }
            argv_buf[argv_len] = "-c";
            argv_len += 1;
            argv_buf[argv_len] = script;
            argv_len += 1;

            const result = try process_group.run(alloc, std.testing.io, .{ .argv = argv_buf[0..argv_len] });
            defer alloc.free(result.stdout);
            defer alloc.free(result.stderr);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
            try std.testing.expectEqualStrings("", result.stderr);
            try std.testing.expectEqualStrings(case.expected, result.stdout);
        }
    }
    if (!ran_any) return error.SkipZigTest;
}

fn checkRestoredPathOom(alloc: Allocator) !void {
    if (try restoredPathForReset(alloc, "/opt/venv/bin:/go/bin:/usr/bin", system_root_default_path)) |value| {
        alloc.free(value);
    }
}

test "restoredPathForReset handles allocation failures cleanly" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkRestoredPathOom, .{});
}

fn checkFormatPathResetOom(alloc: Allocator) !void {
    if (try formatPathResetRestore(alloc, "/opt/my's bin:/usr//bin:/opt/x/../tools")) |value| {
        alloc.free(value);
    }
}

test "formatPathResetRestore handles allocation failures cleanly" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkFormatPathResetOom, .{});
}

test "shellsFileContains parses comments, whitespace, and exact bash or zsh paths" {
    const sample =
        "# comment\n" ++
        "   # indented comment\n" ++
        "\n" ++
        "/bin/sh\n" ++
        "/bin/bash\r\n" ++
        "  /opt/homebrew/bin/bash  \n" ++
        "\t/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-zsh-5.9/bin/zsh\t\r\n" ++
        "# /tmp/commented/bash\n" ++
        "/usr/bin/fish\n" ++
        "/bin/../tmp/bash\n" ++
        "/bin//bash\n" ++
        "/tmp/trailing/bash # comment\n";
    try std.testing.expect(shellsFileContains(sample, "/bin/bash"));
    try std.testing.expect(shellsFileContains(sample, "/opt/homebrew/bin/bash"));
    try std.testing.expect(shellsFileContains(sample, "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-zsh-5.9/bin/zsh"));
    try std.testing.expect(!shellsFileContains(sample, "/bin/sh"));
    try std.testing.expect(!shellsFileContains(sample, "/usr/bin/fish"));
    try std.testing.expect(!shellsFileContains(sample, "/tmp/commented/bash"));
    try std.testing.expect(!shellsFileContains(sample, "/bin/../tmp/bash"));
    try std.testing.expect(!shellsFileContains(sample, "/bin//bash"));
    try std.testing.expect(!shellsFileContains(sample, "/tmp/trailing/bash"));
    try std.testing.expect(!shellsFileContains(sample, "bash"));
    try std.testing.expect(!shellsFileContains(sample, "/bin/bash\x00"));
    try std.testing.expect(!shellsFileContains(sample, ""));
    try std.testing.expect(!shellsFileContains("", "/bin/bash"));
}

test "resolve keeps accepting Homebrew and Nix bash and zsh executables" {
    const brew = try resolve(null, .{ .executable = .{ .path = "/opt/homebrew/bin/bash", .clean_start = true } });
    try std.testing.expectEqualStrings("/opt/homebrew/bin/bash", brew.path);
    const nix = try resolve(null, .{ .executable = .{ .path = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-zsh-5.9/bin/zsh", .clean_start = false } });
    try std.testing.expectEqualStrings("/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-zsh-5.9/bin/zsh", nix.path);
}

const shells_file_contains_fuzz_buffer_bytes: usize = 1024;

fn driveShellsFileContainsFuzz(input: []const u8) !void {
    const split = std.mem.findScalar(u8, input, 0) orelse input.len / 2;
    const candidate = input[0..split];
    const contents = if (split < input.len) input[split + 1 ..] else "";
    if (shellsFileContains(contents, candidate)) {
        try std.testing.expect(std.Io.Dir.path.isAbsolute(candidate));
        try std.testing.expect(shellKind(candidate) != null);
        try std.testing.expect(std.mem.findScalar(u8, candidate, 0) == null);
        try std.testing.expect(std.mem.find(u8, candidate, "//") == null);
        try std.testing.expect(std.mem.find(u8, candidate, "/./") == null);
        try std.testing.expect(std.mem.find(u8, candidate, "/../") == null);
    }
}

fn fuzzShellsFileContains(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [shells_file_contains_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    try driveShellsFileContainsFuzz(buffer[0..len]);
}

test "shells_file_contains: shellsFileContains parses fuzzed entries safely" {
    try std.testing.fuzz({}, fuzzShellsFileContains, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "/bin/bash\x00/bin/bash\n",
            "/opt/homebrew/bin/zsh\x00# c\n  /opt/homebrew/bin/zsh \r\n",
            "/bin/../tmp/bash\x00/bin/../tmp/bash\n",
            "/tmp/x/bash\x00/bin/bash\n/bin/zsh\n",
        }) ++ @import("fuzz_corpus").shells_file_contains.*),
    });
}

test "shells_file_contains: every saved input starts with its length" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").shells_file_contains, shells_file_contains_fuzz_buffer_bytes);
}

test "cleanScript returns borrowed bytes unchanged and rejects NUL" {
    const empty = "";
    const empty_out = try cleanScript(empty);
    try std.testing.expectEqualStrings(empty, empty_out);
    try std.testing.expectEqual(empty.ptr, empty_out.ptr);

    const normal = "pkill -f example-worker\nprintf 'ok'";
    const normal_out = try cleanScript(normal);
    try std.testing.expectEqualStrings(normal, normal_out);
    try std.testing.expectEqual(normal.ptr, normal_out.ptr);

    try std.testing.expectError(error.BadPathName, cleanScript("\x00echo"));
    try std.testing.expectError(error.BadPathName, cleanScript("echo\x00ok"));
    try std.testing.expectError(error.BadPathName, cleanScript("echo\x00"));
    try std.testing.expectError(error.BadPathName, cleanScript("\x00"));

    const bash_a = try capturedInvocation(std.testing.failing_allocator, .{ .clean = "/bin/bash" }, "pkill -f alpha");
    const bash_b = try capturedInvocation(std.testing.failing_allocator, .{ .clean = "/bin/bash" }, "pkill -f beta");
    try std.testing.expectEqualStrings(clean_bash_launcher, bash_a.argv()[4]);
    try std.testing.expectEqualStrings(clean_bash_launcher, bash_b.argv()[4]);
    try std.testing.expect(std.mem.find(u8, bash_a.argv()[4], "alpha") == null);

    const zsh_a = try capturedInvocation(std.testing.failing_allocator, .{ .clean = "/bin/zsh" }, "pkill -f alpha");
    const zsh_b = try capturedInvocation(std.testing.failing_allocator, .{ .clean = "/bin/zsh" }, "pkill -f beta");
    try std.testing.expectEqualStrings(clean_zsh_launcher, zsh_a.argv()[3]);
    try std.testing.expectEqualStrings(clean_zsh_launcher, zsh_b.argv()[3]);
    try std.testing.expect(std.mem.find(u8, zsh_a.argv()[3], "alpha") == null);
}

const clean_shell_invocation_fuzz_buffer_bytes: usize = 1024;

fn driveCleanShellInvocationFuzz(input: []const u8) !void {
    if (std.mem.findScalar(u8, input, 0) != null) {
        try std.testing.expectError(error.BadPathName, cleanScript(input));
    } else {
        const script = try cleanScript(input);
        try std.testing.expectEqualStrings(input, script);
        try std.testing.expectEqual(input.ptr, script.ptr);
    }
    const bash_clean = try capturedInvocation(std.testing.failing_allocator, .{ .clean = "/bin/bash" }, input);
    try std.testing.expectEqual(@as(usize, 5), bash_clean.argv().len);
    try std.testing.expectEqualStrings(clean_bash_launcher, bash_clean.argv()[4]);
    const zsh_clean = try capturedInvocation(std.testing.failing_allocator, .{ .clean = "/bin/zsh" }, input);
    try std.testing.expectEqual(@as(usize, 4), zsh_clean.argv().len);
    try std.testing.expectEqualStrings(clean_zsh_launcher, zsh_clean.argv()[3]);
}

fn fuzzCleanShellInvocation(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [clean_shell_invocation_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    try driveCleanShellInvocationFuzz(buffer[0..len]);
}

test "clean_shell_invocation keeps command out of argv and rejects NUL on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzCleanShellInvocation, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00",
            "\x00echo",
            "a\x00b",
            "abc\x00",
            "pkill -f some-worker-process",
            "echo 'a\\nb'\r\n",
            "\xff\xfe",
            "-not-a-cmd",
            "echo " ++
                "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++
                "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++
                "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++
                "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        }) ++ @import("fuzz_corpus").clean_shell_invocation.*),
    });
}

test "clean_shell_invocation: every saved input starts with its length" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").clean_shell_invocation, clean_shell_invocation_fuzz_buffer_bytes);
}
