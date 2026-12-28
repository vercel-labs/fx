//! Process-wide in-memory snapshot of the user's shell startup state.
//!
//! The first captured `user` profile command in a process runs the login
//! shell once and captures its exported environment plus a replay of its
//! aliases, functions, and selected options. Later commands start a clean
//! shell restored from that snapshot, so startup files run once per process
//! instead of once per command. A changed startup file or an explicit reload
//! marks the snapshot dirty: the next command recaptures it, and the approval
//! epoch advances so remembered shell approvals stop matching.
//!
//! Snapshot contents stay in memory. They reach a command only through its
//! environment and the supervisor's stdin script, and are never logged. The
//! `/trace` report shows only `traceView`: the state, the number of names, and
//! which of `traced_command_names` the startup files redefine, with the first
//! word an alias runs.
//!
//! TLA+ model: `tests/tla/terminal/ShellSnapshot.tla`.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const name_fold = @import("../shared/name_fold.zig");
const child_env = @import("../child_env/child_env.zig");
const experiments = @import("../config/experiments.zig");
const packed_words = @import("../shared/packed_words.zig");
const poll_once = @import("../shared/poll_once.zig");
const text_utils = @import("../shared/text_utils.zig");
const shell_resolver = @import("shell_resolver.zig");
const command_runner = @import("../execution/command_runner.zig");

const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// Longest time the login shell may take to report its state.
const capture_timeout_ms: i64 = 10_000;
/// Largest captured payload accepted; larger states fall back to full startup.
const max_capture_bytes: usize = 8 * 1024 * 1024;
/// Longest command word, without its quotes, that the name check compares;
/// a longer word counts as a redefined name.
const max_checked_word_bytes: usize = 1024;

const wait_poll_ns: u64 = 2 * std.time.ns_per_ms;
const read_poll_ms: i64 = 100;
pub const max_notice_bytes = 256;
/// Starts the fallback warning every surface shows once when the startup files cannot be replayed.
pub const fallback_notice_prefix = "shell snapshot unavailable ";
const nonce_bytes = 16;

/// zsh reads its user files from up to three directories: an inherited
/// ZDOTDIR, HOME, and a ZDOTDIR the startup files set.
const max_user_dirs = 3;
const max_stamps = @max(
    zsh_system_files_src.len + max_user_dirs * zsh_user_files_src.len,
    bash_system_files_src.len + max_user_dirs * bash_user_files_src.len,
);

/// Environment entries a clean shell must set for itself instead of
/// inheriting them from the capture shell.
const shell_owned_variables = packed_words.pack(.{ "PWD", "OLDPWD", "SHLVL", "_" });

pub fn isSupported() bool {
    return comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi;
}

const Stamp = struct {
    present: bool = false,
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    mtime_ns: i96 = 0,
    ctime_ns: i96 = 0,

    fn eql(a: Stamp, b: Stamp) bool {
        return a.present == b.present and a.inode == b.inode and a.size == b.size and
            a.mtime_ns == b.mtime_ns and a.ctime_ns == b.ctime_ns;
    }
};

/// Metadata of the startup files a login shell reads. A difference means the
/// files changed since the snapshot was captured.
const Fingerprint = struct {
    stamps: [max_stamps]Stamp = @splat(.{}),
    len: usize = 0,

    pub fn eql(a: *const Fingerprint, b: *const Fingerprint) bool {
        if (a.len != b.len) return false;
        for (a.stamps[0..a.len], b.stamps[0..b.len]) |left, right| {
            if (!left.eql(right)) return false;
        }
        return true;
    }

    fn add(self: *Fingerprint, path: []const u8) void {
        std.debug.assert(self.len < max_stamps);
        self.stamps[self.len] = stampFile(path);
        self.len += 1;
    }
};

fn stampFile(path: []const u8) Stamp {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return .{};
    return .{
        .present = true,
        .inode = stat.inode,
        .size = stat.size,
        .mtime_ns = stat.mtime.nanoseconds,
        .ctime_ns = stat.ctime.nanoseconds,
    };
}

const zsh_user_files_src = [_][]const u8{ ".zshenv", ".zprofile", ".zshrc", ".zlogin" };
const zsh_system_files_src = [_][]const u8{
    "/etc/zshenv",     "/etc/zprofile",     "/etc/zshrc",     "/etc/zlogin",
    "/etc/zsh/zshenv", "/etc/zsh/zprofile", "/etc/zsh/zshrc", "/etc/zsh/zlogin",
};
const bash_user_files_src = [_][]const u8{ ".bash_profile", ".bash_login", ".profile", ".bashrc" };
const bash_system_files_src = [_][]const u8{ "/etc/profile", "/etc/bash.bashrc", "/etc/bashrc" };

/// Whether `name`, one path component, names a startup file that bash or zsh reads from a user's home folder or
/// ZDOTDIR. Names compare as `name_fold.eql` compares them, because on macOS a name that differs in case, or in a
/// letter APFS reads as an ASCII one, is the same file. File tools use it to keep changes to these files on the
/// automatic review path (`tool_admission.zig`).
pub fn isUserStartupFileName(name: []const u8) bool {
    for (zsh_user_files_src ++ bash_user_files_src) |file| {
        if (name_fold.eql(name, file)) return true;
    }
    return false;
}

const zsh_user_files = packed_words.pack(zsh_user_files_src);
const zsh_system_files = packed_words.pack(zsh_system_files_src);
const bash_user_files = packed_words.pack(bash_user_files_src);
const bash_system_files = packed_words.pack(bash_system_files_src);

/// Stamps the startup files `kind` reads. User files come from each distinct
/// directory in `user_dirs` (HOME and any ZDOTDIR), in order.
fn fingerprintFor(kind: shell_resolver.ShellKind, user_dirs: []const ?[]const u8) Fingerprint {
    std.debug.assert(user_dirs.len <= max_user_dirs);
    var result: Fingerprint = .{};
    const system_files: []const u8 = switch (kind) {
        .zsh => &zsh_system_files,
        .bash => &bash_system_files,
    };
    const user_files: []const u8 = switch (kind) {
        .zsh => &zsh_user_files,
        .bash => &bash_user_files,
    };
    var sys_iter: packed_words.Iter = .{ .bytes = system_files };
    while (sys_iter.next()) |path| result.add(path);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (user_dirs, 0..) |maybe_dir, index| {
        const dir = maybe_dir orelse continue;
        if (dir.len == 0) continue;
        var repeated = false;
        for (user_dirs[0..index]) |earlier| {
            const value = earlier orelse continue;
            if (std.mem.eql(u8, value, dir)) repeated = true;
        }
        if (repeated) continue;
        var user_iter: packed_words.Iter = .{ .bytes = user_files };
        while (user_iter.next()) |name| {
            const path = std.mem.print(&path_buffer, "{s}/{s}", .{ dir, name }) catch continue;
            result.add(path);
        }
    }
    return result;
}

/// Adds the stamps of a ZDOTDIR the startup files set to the stamps taken
/// before the capture. The earlier stamps stay, so an edit made while the
/// capture ran still marks the snapshot dirty.
fn withMovedZdotdir(before: Fingerprint, extended: Fingerprint) Fingerprint {
    if (extended.len <= before.len) return before;
    var result = extended;
    @memcpy(result.stamps[0..before.len], before.stamps[0..before.len]);
    return result;
}

/// One immutable captured state. Its arena owns every field; the owner frees
/// it once it is replaced and its last lease ends.
pub const Generation = struct {
    arena: std.heap.ArenaAllocator,
    id: u64 = 0,
    epoch: u64 = 0,
    shell_path: []const u8 = "",
    environ: Environ.Map,
    replay: []const u8 = "",
    names: collections.StringArrayMap(void) = .empty,
    zdotdir: ?[]const u8 = null,
    fingerprint: Fingerprint = .{},
    // Guarded by the owning Owner's mutex.
    leases: usize = 0,
    retired: bool = false,
    next_retired: ?*Generation = null,

    /// Allocates an empty generation whose arena owns all later allocations.
    pub fn create() Allocator.Error!*Generation {
        const generation = try std.heap.page_allocator.create(Generation);
        generation.* = .{
            .arena = .init(std.heap.page_allocator),
            .environ = undefined,
        };
        generation.environ = .init(generation.arena.allocator());
        return generation;
    }

    pub fn destroy(self: *Generation) void {
        self.arena.deinit();
        std.heap.page_allocator.destroy(self);
    }

    /// Reports whether the snapshot defines an alias or function `name`.
    fn defines(self: *const Generation, name: []const u8) bool {
        return self.names.contains(name);
    }
};

/// Command names an agent's shell commands often use. `/trace` names the ones
/// a user's startup files redefine, since an alias or function there changes
/// what those commands run and print, as `ls` running eza does.
const traced_command_names_src = [_][]const u8{
    "awk",    "bash", "cat",    "cd",     "cp",      "curl", "diff", "echo",
    "env",    "find", "git",    "grep",   "head",    "kill", "less", "ln",
    "ls",     "make", "mkdir",  "mv",     "node",    "npm",  "npx",  "open",
    "printf", "ps",   "pwd",    "python", "python3", "rg",   "rm",   "sed",
    "sh",     "sort", "source", "sudo",   "tail",    "tar",  "test", "time",
    "touch",  "uniq", "wc",     "which",  "xargs",   "zsh",
};
const traced_command_names = packed_words.pack(traced_command_names_src);

const max_alias_target_len: usize = 64;

/// A common command the startup files redefine.
pub const RedefinedCommand = struct {
    /// One of `traced_command_names`.
    name: []const u8,
    kind: enum { alias, function },
    target_buf: [max_alias_target_len]u8 = @splat(0),
    target_len: u8 = 0,

    /// The first word the alias runs, such as `eza`; null for a function or
    /// an alias whose first word is not plain text.
    pub fn aliasTarget(self: *const RedefinedCommand) ?[]const u8 {
        if (self.kind != .alias or self.target_len == 0) return null;
        return self.target_buf[0..self.target_len];
    }
};

pub const TraceView = struct {
    /// `empty`, `capturing`, `ready`, or `failed`.
    state: []const u8,
    dirty: bool,
    failure: ?[]const u8 = null,
    /// Every alias and function name the snapshot holds.
    names_total: usize = 0,
    redefined_buf: [traced_command_names_src.len]RedefinedCommand = undefined,
    redefined_len: usize = 0,

    pub fn redefined(self: *const TraceView) []const RedefinedCommand {
        return self.redefined_buf[0..self.redefined_len];
    }

    /// Lists each traced name the snapshot defines, reading every alias
    /// line of the replay once.
    fn collectRedefined(self: *TraceView, generation: *const Generation) void {
        var targets: [traced_command_names_src.len]?[]const u8 = @splat(null);
        var lines = std.mem.splitScalar(u8, generation.replay, '\n');
        while (lines.next()) |line| {
            const alias = parseAliasLine(line) orelse continue;
            var name_iter: packed_words.Iter = .{ .bytes = &traced_command_names };
            var index: usize = 0;
            while (name_iter.next()) |name| : (index += 1) {
                if (targets[index] == null and std.mem.eql(u8, name, alias.name)) targets[index] = alias.target;
            }
        }
        var name_iter: packed_words.Iter = .{ .bytes = &traced_command_names };
        var index: usize = 0;
        while (name_iter.next()) |name| : (index += 1) {
            if (!generation.defines(name)) continue;
            var entry: RedefinedCommand = .{ .name = name, .kind = .function };
            if (targets[index]) |target| {
                entry.kind = .alias;
                const len = @min(target.len, max_alias_target_len);
                @memcpy(entry.target_buf[0..len], target[0..len]);
                entry.target_len = @intCast(len);
            }
            self.redefined_buf[self.redefined_len] = entry;
            self.redefined_len += 1;
        }
    }
};

const AliasLine = struct {
    name: []const u8,
    /// The first word of the value, cut to `max_alias_target_len` without part
    /// of a secret the cut splits; empty when it starts with anything but
    /// plain text.
    target: []const u8,
};

/// Reads an `alias -L` or `alias -p` line, such as `alias ls='eza --icons'`
/// or `alias -- -x=y`. Indented lines are part of a function body and are not
/// alias lines.
fn parseAliasLine(line: []const u8) ?AliasLine {
    if (!std.mem.startsWith(u8, line, "alias ")) return null;
    var rest = line["alias ".len..];
    // Flags such as `-g`, `-s`, and the `--` before a name starting with `-`.
    while (std.mem.startsWith(u8, rest, "-")) {
        const space = std.mem.findScalar(u8, rest, ' ') orelse return null;
        const flag = rest[0..space];
        rest = rest[space + 1 ..];
        if (std.mem.eql(u8, flag, "--")) break;
    }
    const equals = std.mem.findScalar(u8, rest, '=') orelse return null;
    const name = rest[0..equals];
    if (name.len == 0) return null;
    var value = rest[equals + 1 ..];
    if (value.len > 0 and (value[0] == '\'' or value[0] == '"')) value = value[1..];
    var end: usize = 0;
    while (end < value.len and isAliasTargetByte(value[end])) end += 1;
    const word = value[0..end];
    // The target is cut without part of a secret the cut splits
    // (`text_utils.secretSafePrefixLen`), since `/trace` masks it.
    const kept = word[0..text_utils.secretSafePrefixLen(word, max_alias_target_len)];
    return .{ .name = name, .target = kept };
}

fn isAliasTargetByte(byte: u8) bool {
    return switch (byte) {
        '\'', '"', ';', '&', '|', '`', '$', '(', ')', '<', '>', '\\' => false,
        else => byte > ' ' and byte < 0x7f,
    };
}

const CaptureFailure = enum {
    unsupported_shell,
    spawn_failed,
    timed_out,
    too_large,
    incomplete,
    out_of_memory,
    replay_failed,

    fn description(self: CaptureFailure) []const u8 {
        return switch (self) {
            .unsupported_shell => "the login shell is not bash or zsh",
            .spawn_failed => "the login shell could not start",
            .timed_out => std.fmt.comptimePrint(
                "the login shell did not finish within {d} s",
                .{capture_timeout_ms / std.time.ms_per_s},
            ),
            .too_large => std.fmt.comptimePrint(
                "the captured state exceeded {d} MiB",
                .{max_capture_bytes / (1024 * 1024)},
            ),
            .incomplete => "the login shell exited before reporting its state",
            .out_of_memory => "fx ran out of memory",
            .replay_failed => "the captured state could not be restored",
        };
    }
};

pub const CaptureRequest = struct {
    shell_path: []const u8,
    cwd: []const u8,
    /// Environment for the capture shell; null inherits fx's environment.
    environ: ?*const Environ.Map = null,
};

pub const CaptureOutcome = union(enum) {
    ready: *Generation,
    failed: CaptureFailure,
};

const CaptureFn = *const fn (request: CaptureRequest) CaptureOutcome;

const DirtyReason = enum { startup_files_changed, user_reload, agent_reload };

const WaitControl = struct {
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline_ms: ?i64 = null,
};

const AcquireError = error{ Cancelled, TimeoutExpired };

/// What `Owner.checkNames` found.
pub const NameCheck = union(enum) {
    /// The startup files define none of the command's words, in the
    /// snapshot of this approval epoch.
    clear: u64,
    /// An alias or function redefines one of the command's words.
    redefined,
    /// fx cannot tell: the capture failed, or the wait was cancelled or
    /// timed out.
    unknown,
};

/// Whether any word of `command` names an alias or function of
/// `generation`. A word counts both split at quotes and with its quotes and
/// backslashes removed, as the shell reads it, so `'ll'`, `\\ll`, and
/// `l""l` all name `ll`: quoting stops an alias but never a function. A word
/// too long to check counts as a name, so the command goes to review.
fn definesAnyWord(generation: *const Generation, command: []const u8) bool {
    var pieces = std.mem.tokenizeAny(u8, command, " \t\r\n;|&()<>'\"`$\\{}!");
    while (pieces.next()) |piece| {
        if (generation.defines(piece)) return true;
    }
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n;|&()<>`${}!");
    var unquoted: [max_checked_word_bytes]u8 = undefined;
    while (words.next()) |word| {
        var len: usize = 0;
        for (word) |byte| switch (byte) {
            '\'', '"', '\\' => {},
            else => {
                if (len == unquoted.len) return true;
                unquoted[len] = byte;
                len += 1;
            },
        };
        if (len > 0 and generation.defines(unquoted[0..len])) return true;
    }
    return false;
}

pub const Lease = struct {
    owner: *Owner,
    generation: *Generation,

    pub fn release(self: Lease) void {
        self.owner.releaseGeneration(self.generation);
    }
};

const Acquired = union(enum) {
    snapshot: Lease,
    /// No usable snapshot: run the command with today's full startup.
    full_startup,
};

const State = enum { empty, capturing, ready, failed };

const Decision = union(enum) {
    lease: *Generation,
    full_startup,
    wait,
};

const Notice = struct {
    text: [max_notice_bytes]u8 = undefined,
    len: usize = 0,
    ui_pending: bool = false,
    result_pending: bool = false,
};

const PendingCapture = struct {
    owner: *Owner,
    shell_path: []u8,
    cwd: []u8,
    epoch: u64,
    fingerprint: Fingerprint,
};

/// Owns the snapshot state machine. One instance serves the whole process;
/// tests create their own with a fake capture function. All fields are
/// guarded by `mutex`.
pub const Owner = struct {
    mutex: std.Io.Mutex = .init,
    state: State = .empty,
    active: ?*Generation = null,
    retired: ?*Generation = null,
    dirty: bool = false,
    epoch: u64 = 0,
    next_id: u64 = 0,
    capture_thread: ?std.Thread = null,
    capture_fn: ?CaptureFn = null,
    capture_environ: ?*const Environ.Map = null,
    failed_shell: [std.Io.Dir.max_path_bytes]u8 = undefined,
    failed_shell_len: usize = 0,
    failed_fingerprint: Fingerprint = .{},
    /// Why the last capture failed, while `state` is `.failed`.
    last_failure: ?CaptureFailure = null,
    notice: Notice = .{},

    /// Returns a lease on a ready snapshot, starts or waits for the single
    /// capture, or reports that the command must use full startup. Blocks
    /// only while a capture is running; cancellation and the deadline end the
    /// wait without cancelling the capture.
    pub fn acquire(
        self: *Owner,
        shell_path: []const u8,
        cwd: []const u8,
        control: WaitControl,
    ) AcquireError!Acquired {
        const io = io_mod.getIo();
        while (true) {
            self.mutex.lockUncancelable(io);
            const decision = self.decideLocked(shell_path, cwd);
            self.mutex.unlock(io);
            switch (decision) {
                .lease => |generation| return .{ .snapshot = .{
                    .owner = self,
                    .generation = generation,
                } },
                .full_startup => return .full_startup,
                .wait => {},
            }
            if (control.cancel_flag) |flag| {
                if (flag.load(.acquire)) return error.Cancelled;
            }
            if (control.deadline_ms) |deadline| {
                if (io_mod.milliTimestamp() >= deadline) return error.TimeoutExpired;
            }
            io_mod.sleep(wait_poll_ns);
        }
    }

    /// Requests a recapture before the next command and advances the
    /// approval epoch. A request while one is already pending is a no-op.
    pub fn markDirty(self: *Owner, reason: DirtyReason) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.markDirtyLocked(reason);
    }

    /// Fails the active generation after its replay could not be restored,
    /// so later commands use full startup until the startup files change.
    pub fn markReplayFailed(self: *Owner, generation: *Generation) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.state != .ready or self.active != generation) return;
        self.recordFailureLocked(generation.shell_path, &generation.fingerprint, .replay_failed);
    }

    /// Current approval epoch. Remembered shell approvals made under an
    /// earlier epoch no longer apply.
    pub fn approvalEpoch(self: *Owner) u64 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.epoch;
    }

    /// Starts a refresh when the startup files changed since the last
    /// capture. Admission calls this first so a remembered shell approval
    /// from before the change is asked again.
    pub fn checkStartupFiles(self: *Owner) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        switch (self.state) {
            .ready => self.noteChangesLocked(self.active.?.shell_path),
            .failed => self.noteChangesLocked(self.failed_shell[0..self.failed_shell_len]),
            .empty, .capturing => {},
        }
    }

    /// What `/trace` shows of the snapshot: its state, why its capture failed,
    /// and which common commands the startup files redefine. It copies no
    /// alias or function body.
    pub fn traceView(self: *Owner) TraceView {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var view: TraceView = .{
            .state = @tagName(self.state),
            .dirty = self.dirty,
            .failure = if (self.state == .failed)
                if (self.last_failure) |reason| reason.description() else null
            else
                null,
        };
        if (self.active) |generation| {
            view.names_total = generation.names.count();
            view.collectRedefined(generation);
        }
        return view;
    }

    /// Checks the words of `command` against the aliases and functions of
    /// the snapshot the command will run with, for a routine command that
    /// skips review unless the startup files redefine one of its words. It
    /// starts or waits for the capture as `acquire` does, so the first
    /// command and the first after a startup file changed see real names.
    /// A `.clear` decision holds only under its epoch: the runner refuses the
    /// command when the snapshot it runs with has another
    /// (`tests/tla/terminal/ShellSnapshot.tla` `AutoRunsOnCheckedNames`).
    pub fn checkNames(
        self: *Owner,
        shell_path: []const u8,
        cwd: []const u8,
        control: WaitControl,
        command: []const u8,
    ) NameCheck {
        const acquired = self.acquire(shell_path, cwd, control) catch |err| {
            debug_trace.logf("core", "shell snapshot name check gave up err={s}", .{@errorName(err)});
            return .unknown;
        };
        const lease = switch (acquired) {
            .snapshot => |value| value,
            // The startup files run in full, so fx cannot tell which names
            // they define.
            .full_startup => return .unknown,
        };
        defer lease.release();
        if (definesAnyWord(lease.generation, command)) return .redefined;
        return .{ .clear = lease.generation.epoch };
    }

    /// Takes the pending fallback notice for a user-facing surface. The
    /// returned slice borrows `buffer`.
    pub fn takeUiNotice(self: *Owner, buffer: []u8) ?[]const u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.notice.ui_pending) return null;
        self.notice.ui_pending = false;
        const len = @min(buffer.len, self.notice.len);
        @memcpy(buffer[0..len], self.notice.text[0..len]);
        return buffer[0..len];
    }

    /// Takes the pending fallback notice for a tool result. Caller owns the
    /// returned text.
    pub fn takeResultNotice(self: *Owner, alloc: Allocator) Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.notice.result_pending) return null;
        const text = try alloc.dupe(u8, self.notice.text[0..self.notice.len]);
        self.notice.result_pending = false;
        return text;
    }

    fn decideLocked(self: *Owner, shell_path: []const u8, cwd: []const u8) Decision {
        self.noteChangesLocked(shell_path);
        switch (self.state) {
            .capturing => return .wait,
            .ready => if (!self.dirty) {
                const generation = self.active.?;
                generation.leases += 1;
                return .{ .lease = generation };
            },
            .failed => if (!self.dirty) return .full_startup,
            .empty => {},
        }
        self.startCaptureLocked(shell_path, cwd) catch |err| {
            debug_trace.logf("core", "shell snapshot capture could not start err={s}", .{@errorName(err)});
            const fingerprint = currentFingerprint(shell_path, null);
            self.recordFailureLocked(shell_path, &fingerprint, .spawn_failed);
            return .full_startup;
        };
        return .wait;
    }

    fn noteChangesLocked(self: *Owner, shell_path: []const u8) void {
        if (self.dirty) return;
        switch (self.state) {
            .ready => {
                const generation = self.active.?;
                const fingerprint = currentFingerprint(generation.shell_path, generation.zdotdir);
                if (!std.mem.eql(u8, generation.shell_path, shell_path) or
                    !fingerprint.eql(&generation.fingerprint))
                {
                    self.markDirtyLocked(.startup_files_changed);
                }
            },
            .failed => {
                const failed_shell = self.failed_shell[0..self.failed_shell_len];
                const fingerprint = currentFingerprint(failed_shell, null);
                if (!std.mem.eql(u8, failed_shell, shell_path) or
                    !fingerprint.eql(&self.failed_fingerprint))
                {
                    self.markDirtyLocked(.startup_files_changed);
                }
            },
            .empty, .capturing => {},
        }
    }

    fn markDirtyLocked(self: *Owner, reason: DirtyReason) void {
        if (self.dirty) return;
        self.dirty = true;
        self.epoch += 1;
        debug_trace.logf("core", "shell snapshot dirty reason={s} epoch={d}", .{ @tagName(reason), self.epoch });
    }

    fn startCaptureLocked(self: *Owner, shell_path: []const u8, cwd: []const u8) !void {
        if (self.capture_thread) |thread| {
            // The previous capture already finished; only its thread remains.
            thread.join();
            self.capture_thread = null;
        }
        const pending = try std.heap.page_allocator.create(PendingCapture);
        errdefer std.heap.page_allocator.destroy(pending);
        const owned_shell = try std.heap.page_allocator.dupe(u8, shell_path);
        errdefer std.heap.page_allocator.free(owned_shell);
        const owned_cwd = try std.heap.page_allocator.dupe(u8, cwd);
        errdefer std.heap.page_allocator.free(owned_cwd);
        pending.* = .{
            .owner = self,
            .shell_path = owned_shell,
            .cwd = owned_cwd,
            .epoch = self.epoch,
            // Taken before the shell reads the files, so an edit during the
            // capture still marks the result dirty.
            .fingerprint = currentFingerprint(shell_path, null),
        };
        self.capture_thread = try std.Thread.spawn(.{}, runPendingCapture, .{pending});
        self.state = .capturing;
        self.dirty = false;
        debug_trace.logf("core", "shell snapshot capture started shell={s} epoch={d}", .{ shell_path, self.epoch });
    }

    fn finishCaptureLocked(self: *Owner, pending: *const PendingCapture, outcome: CaptureOutcome) void {
        switch (outcome) {
            .ready => |generation| {
                self.next_id += 1;
                generation.id = self.next_id;
                generation.epoch = pending.epoch;
                generation.fingerprint = pending.fingerprint;
                if (generation.zdotdir) |zdotdir| {
                    // The startup files moved ZDOTDIR; watch its files too.
                    generation.fingerprint = withMovedZdotdir(
                        pending.fingerprint,
                        currentFingerprint(pending.shell_path, zdotdir),
                    );
                }
                self.retireLocked(self.active);
                self.active = generation;
                self.state = .ready;
                self.last_failure = null;
                self.notice.ui_pending = false;
                self.notice.result_pending = false;
                debug_trace.logf(
                    "core",
                    "shell snapshot ready generation={d} epoch={d} env_entries={d} names={d} replay_bytes={d}",
                    .{ generation.id, generation.epoch, generation.environ.count(), generation.names.count(), generation.replay.len },
                );
            },
            .failed => |reason| self.recordFailureLocked(pending.shell_path, &pending.fingerprint, reason),
        }
    }

    fn recordFailureLocked(
        self: *Owner,
        shell_path: []const u8,
        fingerprint: *const Fingerprint,
        reason: CaptureFailure,
    ) void {
        self.retireLocked(self.active);
        self.active = null;
        self.state = .failed;
        self.last_failure = reason;
        const len = @min(shell_path.len, self.failed_shell.len);
        @memcpy(self.failed_shell[0..len], shell_path[0..len]);
        self.failed_shell_len = len;
        self.failed_fingerprint = fingerprint.*;
        const text = std.mem.print(
            &self.notice.text,
            fallback_notice_prefix ++ "({s}); startup files run for every command",
            .{reason.description()},
        ) catch self.notice.text[0..0];
        self.notice.len = text.len;
        self.notice.ui_pending = true;
        self.notice.result_pending = true;
        debug_trace.logf("core", "shell snapshot capture failed reason={s} shell={s}", .{ @tagName(reason), shell_path });
    }

    fn retireLocked(self: *Owner, maybe_generation: ?*Generation) void {
        const generation = maybe_generation orelse return;
        if (generation.leases == 0) {
            generation.destroy();
            return;
        }
        generation.retired = true;
        generation.next_retired = self.retired;
        self.retired = generation;
    }

    fn releaseGeneration(self: *Owner, generation: *Generation) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(generation.leases > 0);
        generation.leases -= 1;
        if (!generation.retired or generation.leases != 0) return;
        var link = &self.retired;
        while (link.*) |candidate| : (link = &candidate.next_retired) {
            if (candidate == generation) {
                link.* = candidate.next_retired;
                break;
            }
        }
        generation.destroy();
    }
};

fn runPendingCapture(pending: *PendingCapture) void {
    const owner = pending.owner;
    const capture_fn = owner.capture_fn orelse captureWithShell;
    const outcome = capture_fn(.{
        .shell_path = pending.shell_path,
        .cwd = pending.cwd,
        .environ = owner.capture_environ,
    });
    const io = io_mod.getIo();
    owner.mutex.lockUncancelable(io);
    owner.finishCaptureLocked(pending, outcome);
    owner.mutex.unlock(io);
    std.heap.page_allocator.free(pending.shell_path);
    std.heap.page_allocator.free(pending.cwd);
    std.heap.page_allocator.destroy(pending);
}

fn currentFingerprint(shell_path: []const u8, snapshot_zdotdir: ?[]const u8) Fingerprint {
    const kind = shell_resolver.shellKind(shell_path) orelse return .{};
    const dirs = [_]?[]const u8{ io_mod.getenv("ZDOTDIR"), io_mod.homeDir(), snapshot_zdotdir };
    return fingerprintFor(kind, if (kind == .zsh) &dirs else dirs[1..2]);
}

var process_owner: Owner = .{};

/// The owner shared by every host and subagent in this process.
pub fn processOwner() *Owner {
    return &process_owner;
}

/// Test-only: drops the process owner's state and installs `capture_fn`.
pub fn resetProcessOwnerForTest(capture_fn: CaptureFn) void {
    if (comptime !builtin.is_test) @compileError("resetProcessOwnerForTest is test-only");
    deinitOwnerForTest(&process_owner);
    process_owner = .{ .capture_fn = capture_fn };
}

/// Test-only: the real capture function, for restoring the process owner.
pub const real_capture_fn: CaptureFn = captureWithShell;

const ParseError = error{ MissingSection, InvalidEntry } || Allocator.Error;

/// Parses a capture payload into `generation`. Output before the first
/// marker, such as text printed by startup files, is ignored.
fn parsePayload(generation: *Generation, payload: []const u8, nonce: []const u8) ParseError!void {
    const alloc = generation.arena.allocator();
    const env_marker = try markerText(alloc, nonce, "ENV", "", "\x00");
    const names_marker = try markerText(alloc, nonce, "NAMES", "", "");
    const replay_marker = try markerText(alloc, nonce, "REPLAY", "", "");
    const end_marker = try markerText(alloc, nonce, "END", "\x00", "\x00");

    const env_start = (std.mem.find(u8, payload, env_marker) orelse return error.MissingSection) + env_marker.len;
    var cursor = env_start;
    var section: enum { env, names } = .env;
    const replay_start = while (cursor < payload.len) {
        const terminator = std.mem.findScalarPos(u8, payload, cursor, 0) orelse return error.MissingSection;
        const entry = payload[cursor..terminator];
        cursor = terminator + 1;
        switch (section) {
            .env => {
                if (std.mem.eql(u8, entry, names_marker)) {
                    section = .names;
                    continue;
                }
                const separator = std.mem.findScalar(u8, entry, '=') orelse return error.InvalidEntry;
                if (separator == 0) return error.InvalidEntry;
                const key = entry[0..separator];
                const value = entry[separator + 1 ..];
                // The capture shell gets no bridge names, but a startup file
                // can set them; a snapshot never carries them to a command.
                if (isShellOwned(key) or child_env.isBridgeName(key, .{ .identity = experiments.on(.child_cooperation) })) continue;
                if (std.mem.eql(u8, key, "ZDOTDIR") and value.len != 0) {
                    generation.zdotdir = try alloc.dupe(u8, value);
                }
                try generation.environ.put(key, value);
            },
            .names => {
                if (std.mem.eql(u8, entry, replay_marker)) break cursor;
                if (entry.len == 0) continue;
                try generation.names.put(alloc, try alloc.dupe(u8, entry), {});
            },
        }
    } else return error.MissingSection;

    const replay_end = std.mem.findPos(u8, payload, replay_start, end_marker) orelse return error.MissingSection;
    generation.replay = try alloc.dupe(u8, payload[replay_start..replay_end]);
}

fn markerText(
    alloc: Allocator,
    nonce: []const u8,
    section: []const u8,
    prefix: []const u8,
    suffix: []const u8,
) Allocator.Error![]const u8 {
    return std.mem.concat(alloc, u8, &.{ prefix, shell_resolver.snapshot_marker_prefix, nonce, ":", section, suffix });
}

fn isShellOwned(key: []const u8) bool {
    return packed_words.contains(&shell_owned_variables, key);
}

/// Runs the login shell once and captures its state. Never logs payload
/// contents.
fn captureWithShell(request: CaptureRequest) CaptureOutcome {
    const started_ms = io_mod.milliTimestamp();
    debug_trace.logf("core", "shell snapshot capture thread running shell={s}", .{request.shell_path});
    const outcome = captureWithShellChecked(request) catch |err| switch (err) {
        error.OutOfMemory => CaptureOutcome{ .failed = .out_of_memory },
        else => CaptureOutcome{ .failed = .spawn_failed },
    };
    debug_trace.logf("core", "shell snapshot capture finished outcome={s} duration_ms={d}", .{
        @tagName(std.meta.activeTag(outcome)),
        io_mod.milliTimestamp() - started_ms,
    });
    return outcome;
}

fn captureWithShellChecked(request: CaptureRequest) !CaptureOutcome {
    // Targets without detached process sessions, such as WASI, cannot run
    // the capture shell.
    if (comptime !command_runner.supports_foreground_session) return .{ .failed = .spawn_failed };
    const kind = shell_resolver.shellKind(request.shell_path) orelse
        return .{ .failed = .unsupported_shell };
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var nonce_raw: [nonce_bytes]u8 = undefined;
    io_mod.getIo().random(&nonce_raw);
    const nonce = std.fmt.bytesToHex(nonce_raw, .lower);
    const script = try shell_resolver.snapshotCaptureScript(scratch, kind, &nonce);
    const invocation = try shell_resolver.capturedInvocation(scratch, .{ .user = request.shell_path }, script);
    const end_marker = try markerText(scratch, &nonce, "END", "\x00", "\x00");

    // The user's startup files run in this shell, so it never gets the
    // `fx mcp call` access an outer fx's command gave this fx.
    var environment = if (request.environ) |given| try given.clone(scratch) else try io_mod.cloneEnvironMap(scratch);
    child_env.removeBridgeNames(&environment, .{ .identity = experiments.on(.child_cooperation) });

    // The capture runs a login shell (interactive for zsh, non-interactive for
    // bash). Without its own session it would share fx's controlling terminal,
    // stop on job control, and its startup files could write over the fx interface.
    var session = command_runner.spawnDetachedSession(
        scratch,
        invocation.argv(),
        request.cwd,
        &environment,
    ) catch |err| {
        debug_trace.logf("core", "shell snapshot capture spawn failed err={s}", .{@errorName(err)});
        return .{ .failed = .spawn_failed };
    };
    const child = &session.child;
    const supervisor_pid: std.posix.pid_t = child.id orelse return .{ .failed = .spawn_failed };
    // The supervisor, not fx, stops the shell and anything its startup files
    // left running, then exits on its own.
    defer if (command_runner.finishDetachedSession(&session)) |term| {
        traceSupervisorExit(supervisor_pid, term);
    } else |err| {
        debug_trace.logf("core", "shell snapshot capture wait failed err={s}", .{@errorName(err)});
    };

    var payload: std.ArrayList(u8) = .empty;
    const read_status = try readPayload(scratch, &payload, child.stdout.?.handle, child.stderr.?.handle, end_marker);
    debug_trace.logf("core", "shell snapshot capture read status={s} payload_bytes={d}", .{
        @tagName(read_status),
        payload.items.len,
    });
    switch (read_status) {
        .complete => {},
        .timed_out => return .{ .failed = .timed_out },
        .too_large => return .{ .failed = .too_large },
        .incomplete => return .{ .failed = .incomplete },
    }

    const generation = try Generation.create();
    errdefer generation.destroy();
    generation.shell_path = try generation.arena.allocator().dupe(u8, request.shell_path);
    parsePayload(generation, payload.items, &nonce) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MissingSection, error.InvalidEntry => {
            debug_trace.logf("core", "shell snapshot capture payload rejected err={s}", .{@errorName(err)});
            generation.destroy();
            return .{ .failed = .incomplete };
        },
    };
    if (environment.get("PATH")) |inherited| {
        if (generation.environ.get("PATH")) |captured| {
            if (try shell_resolver.restoredPathForReset(scratch, inherited, captured)) |restored| {
                defer scratch.free(restored);
                const captured_bytes = captured.len;
                try generation.environ.put("PATH", restored);
                debug_trace.logf(
                    "core",
                    "shell snapshot path restored inherited_bytes={d} captured_bytes={d} restored_bytes={d}",
                    .{ inherited.len, captured_bytes, restored.len },
                );
            }
        }
    }
    debug_trace.logf("core", "shell snapshot capture payload parsed env_entries={d} names={d} replay_bytes={d}", .{
        generation.environ.count(),
        generation.names.count(),
        generation.replay.len,
    });
    return .{ .ready = generation };
}

fn traceSupervisorExit(pid: std.posix.pid_t, term: std.process.Child.Term) void {
    switch (term) {
        .exited => |code| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} exited code={d}", .{ pid, code }),
        .signal => |signal| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} signaled signal={d}", .{ pid, @backingInt(signal) }),
        .stopped => |signal| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} stopped signal={d}", .{ pid, @backingInt(signal) }),
        .unknown => |status| debug_trace.logf("core", "shell snapshot capture supervisor pid={d} unknown status={d}", .{ pid, status }),
    }
}

const ReadStatus = enum { complete, timed_out, too_large, incomplete };

/// Reads the payload from `fd` until the end marker, discarding whatever the
/// startup files write to `stderr_fd` so a chatty file cannot fill its pipe.
fn readPayload(
    alloc: Allocator,
    payload: *std.ArrayList(u8),
    fd: std.posix.fd_t,
    stderr_fd: std.posix.fd_t,
    end_marker: []const u8,
) !ReadStatus {
    const started_ms = io_mod.milliTimestamp();
    const deadline = started_ms + capture_timeout_ms;
    var chunk: [64 * 1024]u8 = undefined;
    var fds = [_]std.posix.pollfd{
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = stderr_fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    var stderr_bytes: usize = 0;
    while (true) {
        const now = io_mod.milliTimestamp();
        if (now >= deadline) return .timed_out;
        const wait_ms: i32 = @intCast(@min(deadline - now, read_poll_ms));
        const outcome = poll_once.pollOnce(&fds, wait_ms) catch |err| {
            debug_trace.logf("core", "shell snapshot capture poll failed err={s}", .{@errorName(err)});
            return .incomplete;
        };
        if (outcome != .ready) continue;
        if (fds[1].revents != 0) {
            const drained = std.posix.read(stderr_fd, &chunk) catch 0;
            if (stderr_bytes == 0 and drained > 0) {
                debug_trace.logf("core", "shell snapshot capture first stderr bytes={d} elapsed_ms={d}", .{
                    drained,
                    io_mod.milliTimestamp() - started_ms,
                });
            }
            stderr_bytes += drained;
            // Stop watching stderr once it closes.
            if (drained == 0) fds[1].fd = -1;
        }
        if (fds[0].revents == 0) continue;
        const read_len = std.posix.read(fd, &chunk) catch |err| {
            debug_trace.logf("core", "shell snapshot capture stdout read failed err={s} payload_bytes={d}", .{
                @errorName(err),
                payload.items.len,
            });
            return .incomplete;
        };
        if (read_len == 0) {
            debug_trace.logf("core", "shell snapshot capture stdout closed before the end marker payload_bytes={d} stderr_bytes={d} elapsed_ms={d}", .{
                payload.items.len,
                stderr_bytes,
                io_mod.milliTimestamp() - started_ms,
            });
            return .incomplete;
        }
        if (payload.items.len == 0) {
            debug_trace.logf("core", "shell snapshot capture first stdout bytes={d} elapsed_ms={d}", .{
                read_len,
                io_mod.milliTimestamp() - started_ms,
            });
        }
        if (payload.items.len + read_len > max_capture_bytes) return .too_large;
        const search_from = payload.items.len -| end_marker.len;
        try payload.appendSlice(alloc, chunk[0..read_len]);
        if (std.mem.findPos(u8, payload.items, search_from, end_marker) != null) return .complete;
    }
}

const testing = std.testing;
const testing_event = @import("../shared/testing_event.zig");

fn testPayload(alloc: Allocator, nonce: []const u8, chatter: []const u8) ![]u8 {
    return std.mem.concat(alloc, u8, &.{
        chatter,
        "FXSNAP:",
        nonce,
        ":ENV\x00",
        "PATH=/opt/fx-marker/bin:/usr/bin\x00",
        "PWD=/capture/cwd\x00",
        "SHLVL=2\x00",
        "FX_SOCKET=/tmp/fx-mcp-outer/s\x00",
        "FX_TOKEN=outer-token\x00",
        "FX_MCP_CALL_SOCKET=/tmp/fx-mcp-outer/s\x00",
        "FX_MCP_CALL_TOKEN=outer-token\x00",
        "MULTI=line one\nline two\x00",
        "ZDOTDIR=/home/user/.config/zsh\x00",
        "FXSNAP:",
        nonce,
        ":NAMES\x00",
        "ll\x00fx_function\x00\x00",
        "FXSNAP:",
        nonce,
        ":REPLAY\x00",
        "alias ll='ls -l'\nfx_function () {\n\tprint ok\n}\n",
        "\x00FXSNAP:",
        nonce,
        ":END\x00",
    });
}

test "snapshot payload parsing ignores startup output and shell-owned variables" {
    const generation = try Generation.create();
    defer generation.destroy();
    const nonce = "00112233445566778899aabbccddeeff";
    const payload = try testPayload(generation.arena.allocator(), nonce, "welcome from .zshrc\nFXSNAP:other:ENV\x00");
    try parsePayload(generation, payload, nonce);

    try testing.expectEqualStrings("/opt/fx-marker/bin:/usr/bin", generation.environ.get("PATH").?);
    try testing.expectEqualStrings("line one\nline two", generation.environ.get("MULTI").?);
    try testing.expect(generation.environ.get("PWD") == null);
    try testing.expect(generation.environ.get("SHLVL") == null);
    try testing.expectEqualStrings("/home/user/.config/zsh", generation.zdotdir.?);
    try testing.expect(generation.defines("ll"));
    try testing.expect(generation.defines("fx_function"));
    try testing.expect(!generation.defines("ls"));
    try testing.expectEqualStrings(
        "alias ll='ls -l'\nfx_function () {\n\tprint ok\n}\n",
        generation.replay,
    );
}

test "snapshot payload parsing drops the bridge's names a startup file set" {
    const generation = try Generation.create();
    defer generation.destroy();
    const nonce = "00112233445566778899aabbccddeeff";
    const payload = try testPayload(generation.arena.allocator(), nonce, "");
    try parsePayload(generation, payload, nonce);

    for (child_env.bridge_variable_names) |name| try testing.expect(generation.environ.get(name) == null);
    try testing.expectEqualStrings("/opt/fx-marker/bin:/usr/bin", generation.environ.get("PATH").?);
}

test "snapshot payload parsing rejects truncated or malformed payloads" {
    const nonce = "00112233445566778899aabbccddeeff";
    var scratch_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const full = try testPayload(scratch, nonce, "");

    const truncated = full[0 .. full.len - 4];
    const generation = try Generation.create();
    defer generation.destroy();
    try testing.expectError(error.MissingSection, parsePayload(generation, truncated, nonce));

    const malformed = try std.mem.concat(scratch, u8, &.{ "FXSNAP:", nonce, ":ENV\x00", "NOEQUALS\x00" });
    const second = try Generation.create();
    defer second.destroy();
    try testing.expectError(error.InvalidEntry, parsePayload(second, malformed, nonce));

    const third = try Generation.create();
    defer third.destroy();
    try testing.expectError(error.MissingSection, parsePayload(third, "no markers here", nonce));
}

const FakeCapture = struct {
    var calls: std.atomic.Value(u32) = .init(0);
    var hold: bool = false;
    var entered: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var fail: bool = false;

    fn reset(should_hold: bool, should_fail: bool) void {
        calls.store(0, .seq_cst);
        hold = should_hold;
        entered = .unset;
        release = .unset;
        fail = should_fail;
    }

    fn unblock() void {
        release.set(io_mod.getIo());
    }

    fn capture(request: CaptureRequest) CaptureOutcome {
        _ = calls.fetchAdd(1, .seq_cst);
        entered.set(io_mod.getIo());
        if (hold) _ = testing_event.setInTime(&release);
        if (fail) return .{ .failed = .timed_out };
        const generation = Generation.create() catch return .{ .failed = .out_of_memory };
        generation.shell_path = generation.arena.allocator().dupe(u8, request.shell_path) catch {
            generation.destroy();
            return .{ .failed = .out_of_memory };
        };
        generation.replay = "alias ll='ls -l'\n";
        generation.names.put(generation.arena.allocator(), "ll", {}) catch {};
        return .{ .ready = generation };
    }
};

/// Test-only: joins the capture thread and frees every generation of an
/// unshared `Owner`.
fn deinitOwnerForTest(owner: *Owner) void {
    if (comptime !builtin.is_test) @compileError("deinitOwnerForTest is test-only");
    if (owner.capture_thread) |thread| thread.join();
    owner.capture_thread = null;
    if (owner.active) |generation| {
        std.debug.assert(generation.leases == 0);
        generation.destroy();
    }
    owner.active = null;
    while (owner.retired) |generation| {
        owner.retired = generation.next_retired;
        generation.destroy();
    }
}

test "snapshot owner captures once for concurrent first commands" {
    FakeCapture.reset(true, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    const Worker = struct {
        fn run(target: *Owner, result: *?u64) void {
            const acquired = target.acquire("/bin/zsh", "/tmp", .{}) catch return;
            switch (acquired) {
                .snapshot => |lease| {
                    result.* = lease.generation.id;
                    lease.release();
                },
                .full_startup => {},
            }
        }
    };
    var ids: [4]?u64 = @splat(null);
    var threads: [4]std.Thread = undefined;
    {
        // Joins every started thread, a failed spawn included, before the
        // owner and the ids they point at go away.
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        defer FakeCapture.unblock();
        for (&threads, &ids) |*thread, *id| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &owner, id });
            started += 1;
        }
        try testing.expect(testing_event.setInTime(&FakeCapture.entered));
    }

    try testing.expectEqual(@as(u32, 1), FakeCapture.calls.load(.seq_cst));
    for (ids) |id| try testing.expectEqual(@as(?u64, 1), id);
}

test "snapshot owner keeps a leased generation alive across a refresh" {
    FakeCapture.reset(false, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    const first = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    const epoch_before = owner.approvalEpoch();
    owner.markDirty(.user_reload);
    try testing.expectEqual(epoch_before + 1, owner.approvalEpoch());
    owner.markDirty(.agent_reload);
    try testing.expectEqual(epoch_before + 1, owner.approvalEpoch());

    const second = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    try testing.expectEqual(@as(u32, 2), FakeCapture.calls.load(.seq_cst));
    try testing.expect(first.generation != second.generation);
    try testing.expect(first.generation.retired);
    // The retired generation is still readable while its lease is held.
    try testing.expectEqualStrings("alias ll='ls -l'\n", first.generation.replay);
    try testing.expectEqual(epoch_before + 1, second.generation.epoch);
    first.release();
    try testing.expect(owner.retired == null);
    second.release();
}

test "snapshot owner moves the approval epoch on refresh, once per pending refresh" {
    FakeCapture.reset(false, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    try testing.expectEqual(@as(u64, 0), owner.approvalEpoch());
    owner.markDirty(.user_reload);
    try testing.expectEqual(@as(u64, 1), owner.approvalEpoch());
    owner.markDirty(.user_reload);
    try testing.expectEqual(@as(u64, 1), owner.approvalEpoch());
}

test "a name check waits for the first capture, so the first command sees the startup files' names" {
    FakeCapture.reset(false, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    // Nothing is captured yet: the check starts the capture and waits for it.
    try testing.expect(owner.checkNames("/bin/zsh", "/tmp", .{}, "ll -a") == .redefined);
    try testing.expectEqual(@as(u32, 1), FakeCapture.calls.load(.seq_cst));
    try testing.expect(owner.checkNames("/bin/zsh", "/tmp", .{}, "git status && ll") == .redefined);
    try testing.expect(owner.checkNames("/bin/zsh", "/tmp", .{}, "echo $(ll)") == .redefined);
    try testing.expectEqual(NameCheck{ .clear = 0 }, owner.checkNames("/bin/zsh", "/tmp", .{}, "ls -l"));
    try testing.expectEqual(NameCheck{ .clear = 0 }, owner.checkNames("/bin/zsh", "/tmp", .{}, "llama --help"));
    // One capture served every check, and no lease is left.
    try testing.expectEqual(@as(u32, 1), FakeCapture.calls.load(.seq_cst));
    try testing.expectEqual(@as(u32, 0), owner.active.?.leases);
}

test "a name check reads a word as the shell does, with its quotes and backslashes removed" {
    FakeCapture.reset(false, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    // Quoting stops an alias but never a function, so each of these runs `ll`.
    for ([_][]const u8{ "l\"\"l -a", "l''l", "'ll'", "\"ll\"", "\\ll", "l\\l", "git status && 'l'l" }) |command| {
        try testing.expect(owner.checkNames("/bin/zsh", "/tmp", .{}, command) == .redefined);
    }
    try testing.expectEqual(NameCheck{ .clear = 0 }, owner.checkNames("/bin/zsh", "/tmp", .{}, "'l l'"));
    try testing.expectEqual(NameCheck{ .clear = 0 }, owner.checkNames("/bin/zsh", "/tmp", .{}, "lll"));
    // Any number of quotes between the letters is still the name.
    try testing.expect(owner.checkNames("/bin/zsh", "/tmp", .{}, "l" ++ text_utils.repeat("\"\"", 600) ++ "l") == .redefined);
    // A word too long to check goes to review.
    try testing.expect(owner.checkNames("/bin/zsh", "/tmp", .{}, text_utils.repeat("a", max_checked_word_bytes + 1)) == .redefined);
    try testing.expectEqual(NameCheck{ .clear = 0 }, owner.checkNames("/bin/zsh", "/tmp", .{}, text_utils.repeat("a", max_checked_word_bytes)));
}

test "a name check cannot tell after a failed capture or a cancelled wait" {
    FakeCapture.reset(false, true);
    var failed: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&failed);
    try testing.expect(failed.checkNames("/bin/zsh", "/tmp", .{}, "ls -l") == .unknown);

    FakeCapture.reset(true, false);
    var slow: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&slow);
    defer FakeCapture.unblock();
    var cancel: std.atomic.Value(bool) = .init(true);
    try testing.expect(slow.checkNames("/bin/zsh", "/tmp", .{ .cancel_flag = &cancel }, "ls -l") == .unknown);
}

test "a name check after a refresh checks the new snapshot's names under its new epoch" {
    FakeCapture.reset(false, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    try testing.expectEqual(NameCheck{ .clear = 0 }, owner.checkNames("/bin/zsh", "/tmp", .{}, "ls -l"));
    owner.markDirty(.user_reload);
    try testing.expectEqual(NameCheck{ .clear = 1 }, owner.checkNames("/bin/zsh", "/tmp", .{}, "ls -l"));
    try testing.expectEqual(@as(u32, 2), FakeCapture.calls.load(.seq_cst));
}

const TraceCapture = struct {
    fn capture(request: CaptureRequest) CaptureOutcome {
        const generation = Generation.create() catch return .{ .failed = .out_of_memory };
        const alloc = generation.arena.allocator();
        generation.shell_path = alloc.dupe(u8, request.shell_path) catch {
            generation.destroy();
            return .{ .failed = .out_of_memory };
        };
        // A function body's own alias line is indented and is not the alias.
        generation.replay = "cd () {\n\talias ls=not-this\n\tbuiltin cd \"$@\"\n}\n" ++
            "alias gs=git\nalias ll='ls -l'\nalias ls='eza --icons'\nalias -g grep='$(rg)'\n";
        for ([_][]const u8{ "cd", "gs", "grep", "ll", "ls" }) |name| {
            generation.names.put(alloc, name, {}) catch {};
        }
        return .{ .ready = generation };
    }
};

test "snapshot trace view names redefined common commands and what their aliases run" {
    var owner: Owner = .{ .capture_fn = TraceCapture.capture };
    defer deinitOwnerForTest(&owner);

    const before = owner.traceView();
    try testing.expectEqualStrings("empty", before.state);
    try testing.expectEqual(@as(usize, 0), before.redefined().len);

    const lease = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    lease.release();
    const view = owner.traceView();
    try testing.expectEqualStrings("ready", view.state);
    try testing.expect(view.failure == null);
    try testing.expectEqual(@as(usize, 5), view.names_total);
    const redefined = view.redefined();
    try testing.expectEqual(@as(usize, 3), redefined.len);
    try testing.expectEqualStrings("cd", redefined[0].name);
    try testing.expect(redefined[0].kind == .function);
    try testing.expect(redefined[0].aliasTarget() == null);
    try testing.expectEqualStrings("grep", redefined[1].name);
    try testing.expect(redefined[1].kind == .alias);
    try testing.expect(redefined[1].aliasTarget() == null);
    try testing.expectEqualStrings("ls", redefined[2].name);
    try testing.expectEqualStrings("eza", redefined[2].aliasTarget().?);
}

const SecretAliasCapture = struct {
    fn capture(request: CaptureRequest) CaptureOutcome {
        const generation = Generation.create() catch return .{ .failed = .out_of_memory };
        const alloc = generation.arena.allocator();
        generation.shell_path = alloc.dupe(u8, request.shell_path) catch {
            generation.destroy();
            return .{ .failed = .out_of_memory };
        };
        // `ls` keeps its word; `cat`'s first word is one token longer than the
        // trace view keeps.
        generation.replay = "alias ls='eza --icons'\n" ++
            "alias cat='ghp_" ++ text_utils.repeat("A", 36) ++ text_utils.repeat("B", 40) ++ "'\n";
        for ([_][]const u8{ "cat", "ls" }) |name| {
            generation.names.put(alloc, name, {}) catch {};
        }
        return .{ .ready = generation };
    }
};

test "the trace view keeps no part of a secret its alias target cut splits" {
    var owner: Owner = .{ .capture_fn = SecretAliasCapture.capture };
    defer deinitOwnerForTest(&owner);

    const lease = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    lease.release();
    const view = owner.traceView();
    try testing.expectEqualStrings("ready", view.state);
    const redefined = view.redefined();
    try testing.expectEqual(@as(usize, 2), redefined.len);
    // The token word is one run longer than `max_alias_target_len`, so the
    // cut leaves it out whole and no target is named.
    try testing.expectEqualStrings("cat", redefined[0].name);
    try testing.expect(redefined[0].aliasTarget() == null);
    try testing.expectEqualStrings("ls", redefined[1].name);
    try testing.expectEqualStrings("eza", redefined[1].aliasTarget().?);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (redefined) |entry| {
        const masked = try text_utils.maskSecrets(arena_state.allocator(), entry.aliasTarget() orelse "");
        try testing.expect(std.mem.find(u8, masked, "AAAAAA") == null);
    }
}

test "snapshot trace view says why the capture failed" {
    FakeCapture.reset(false, true);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    try testing.expect((try owner.acquire("/bin/zsh", "/tmp", .{})) == .full_startup);
    const view = owner.traceView();
    try testing.expectEqualStrings("failed", view.state);
    try testing.expectEqualStrings("the login shell did not finish within 10 s", view.failure.?);
    try testing.expectEqual(@as(usize, 0), view.redefined().len);
}

test "alias lines give the first word their alias runs" {
    const cases = [_]struct { line: []const u8, name: []const u8, target: []const u8 }{
        .{ .line = "alias ls=eza", .name = "ls", .target = "eza" },
        .{ .line = "alias ls='eza --icons'", .name = "ls", .target = "eza" },
        .{ .line = "alias ll=\"ls -la\"", .name = "ll", .target = "ls" },
        .{ .line = "alias -- -x=y", .name = "-x", .target = "y" },
        .{ .line = "alias -g G='| grep'", .name = "G", .target = "" },
        .{ .line = "alias cat='bat\x1b[0m'", .name = "cat", .target = "bat" },
    };
    for (cases) |case| {
        const alias = parseAliasLine(case.line).?;
        try testing.expectEqualStrings(case.name, alias.name);
        try testing.expectEqualStrings(case.target, alias.target);
    }
    try testing.expect(parseAliasLine("\talias ls=eza") == null);
    try testing.expect(parseAliasLine("ls () {") == null);
    try testing.expect(parseAliasLine("alias =x") == null);
    try testing.expect(parseAliasLine("alias -g") == null);
}

test "alias line reading stays bounded on fuzzed bytes" {
    try testing.fuzz({}, fuzzAliasLines, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "alias ls='eza --icons'\nalias -- -x=y\n",
            "alias -g -s -- =\nalias a=\x00\xff'\n",
            "cd () {\n\talias ls=no\n}\n",
        }) ++ @import("fuzz_corpus").snapshot_alias_lines.*),
    });
}

test "every saved input of the snapshot_alias_lines fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").snapshot_alias_lines, snapshot_alias_lines_buffer_bytes);
}

/// The most bytes of an input that `fuzzAliasLines` reads. A saved input past it
/// reads as empty.
const snapshot_alias_lines_buffer_bytes = 512;

fn fuzzAliasLines(_: void, smith: *std.testing.Smith) !void {
    var buffer: [snapshot_alias_lines_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var lines = std.mem.splitScalar(u8, buffer[0..len], '\n');
    while (lines.next()) |line| {
        const alias = parseAliasLine(line) orelse continue;
        try testing.expect(alias.name.len > 0);
        try testing.expect(alias.target.len <= max_alias_target_len);
        for (alias.target) |byte| try testing.expect(isAliasTargetByte(byte));
        // Both slices point into the line.
        try testing.expect(@intFromPtr(alias.name.ptr) >= @intFromPtr(line.ptr));
        try testing.expect(@intFromPtr(alias.target.ptr) + alias.target.len <= @intFromPtr(line.ptr) + line.len);
    }
}

test "the startup name check flags a defined name however its letters are quoted, on fuzzed commands" {
    try testing.fuzz({}, fuzzNameWords, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "git status && l\"\"l -a",
            "echo $(g'i't) \\fx; 'l'l",
            "\x00\xff\"\\'\\\"",
        }) ++ @import("fuzz_corpus").snapshot_name_words.*),
    });
}

test "every saved input of the snapshot_name_words fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").snapshot_name_words, snapshot_name_words_buffer_bytes);
}

/// The most bytes of an input that `fuzzNameWords` reads. A saved input past
/// it reads as empty.
const snapshot_name_words_buffer_bytes = 512;

/// Names the fuzzed snapshot defines, as startup files define a function or
/// an alias.
const fuzzed_snapshot_names = [_][]const u8{ "ll", "git", "fx" };

/// Any command reads without failing, and a defined name planted in it as
/// one word, with quotes and backslashes put between its letters, is always
/// found, since the shell runs the name and quoting never stops a function.
fn fuzzNameWords(_: void, smith: *std.testing.Smith) !void {
    const generation = try Generation.create();
    defer generation.destroy();
    for (fuzzed_snapshot_names) |name| try generation.names.put(generation.arena.allocator(), name, {});

    var buffer: [snapshot_name_words_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    _ = definesAnyWord(generation, buffer[0..len]);

    // The same bytes with a quoted defined name added as its own word.
    var command: [snapshot_name_words_buffer_bytes * 2]u8 = undefined;
    var out: std.Io.Writer = .fixed(&command);
    out.writeAll(buffer[0..@min(len, snapshot_name_words_buffer_bytes / 2)]) catch return;
    out.writeAll(" ; ") catch return;
    const name = fuzzed_snapshot_names[smith.index(fuzzed_snapshot_names.len)];
    for (name, 0..) |letter, index| {
        if (index > 0) {
            for (0..smith.valueRangeAtMost(u8, 0, 3)) |_| {
                const quote: []const u8 = switch (smith.valueRangeAtMost(u8, 0, 2)) {
                    0 => "\"\"",
                    1 => "''",
                    else => "\\",
                };
                out.writeAll(quote) catch return;
            }
        }
        out.writeByte(letter) catch return;
    }
    out.writeAll(" ;") catch return;
    try testing.expect(definesAnyWord(generation, out.buffered()));
}

test "snapshot owner falls back with one notice and recovers after reload" {
    FakeCapture.reset(false, true);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    try testing.expect((try owner.acquire("/bin/zsh", "/tmp", .{})) == .full_startup);
    try testing.expect((try owner.acquire("/bin/zsh", "/tmp", .{})) == .full_startup);
    try testing.expectEqual(@as(u32, 1), FakeCapture.calls.load(.seq_cst));

    var buffer: [max_notice_bytes]u8 = undefined;
    const notice = owner.takeUiNotice(&buffer).?;
    try testing.expect(std.mem.find(u8, notice, "startup files run for every command") != null);
    try testing.expect(owner.takeUiNotice(&buffer) == null);
    const result_notice = (try owner.takeResultNotice(testing.allocator)).?;
    defer testing.allocator.free(result_notice);
    try testing.expectEqualStrings(notice, result_notice);
    try testing.expect((try owner.takeResultNotice(testing.allocator)) == null);

    FakeCapture.fail = false;
    owner.markDirty(.user_reload);
    const lease = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    lease.release();
    try testing.expect(owner.takeUiNotice(&buffer) == null);
}

test "snapshot owner waiters stop on cancellation without cancelling the capture" {
    FakeCapture.reset(true, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);
    defer FakeCapture.unblock();

    var cancel = std.atomic.Value(bool).init(true);
    try testing.expectError(
        error.Cancelled,
        owner.acquire("/bin/zsh", "/tmp", .{ .cancel_flag = &cancel }),
    );
    try testing.expect(testing_event.setInTime(&FakeCapture.entered));
    FakeCapture.unblock();
    const lease = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    lease.release();
    try testing.expectEqual(@as(u32, 1), FakeCapture.calls.load(.seq_cst));
}

test "snapshot owner fails the active generation after a replay failure" {
    FakeCapture.reset(false, false);
    var owner: Owner = .{ .capture_fn = FakeCapture.capture };
    defer deinitOwnerForTest(&owner);

    const lease = (try owner.acquire("/bin/zsh", "/tmp", .{})).snapshot;
    owner.markReplayFailed(lease.generation);
    lease.release();
    try testing.expect((try owner.acquire("/bin/zsh", "/tmp", .{})) == .full_startup);
    var buffer: [max_notice_bytes]u8 = undefined;
    const notice = owner.takeUiNotice(&buffer).?;
    try testing.expect(std.mem.find(u8, notice, "could not be restored") != null);
}

test "snapshot fingerprint changes when a startup file changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch_state.deinit();
    const home = try io_mod.dirRealpathAlloc(scratch_state.allocator(), tmp.dir, ".");
    const dirs = [_]?[]const u8{ home, home };

    const before = fingerprintFor(.zsh, &dirs);
    try testing.expect(before.eql(&fingerprintFor(.zsh, &dirs)));
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".zshrc", .data = "alias ll='ls -l'\n" });
    const after = fingerprintFor(.zsh, &dirs);
    try testing.expect(!before.eql(&after));
    try testing.expectEqual(zsh_system_files_src.len + zsh_user_files_src.len, after.len);
}

test "packed startup and traced command word tables match source lists" {
    const cases = .{
        .{ zsh_user_files_src, &zsh_user_files },
        .{ zsh_system_files_src, &zsh_system_files },
        .{ bash_user_files_src, &bash_user_files },
        .{ bash_system_files_src, &bash_system_files },
        .{ traced_command_names_src, &traced_command_names },
    };
    inline for (cases) |case| {
        var iter: packed_words.Iter = .{ .bytes = case[1] };
        for (case[0]) |expected| try testing.expectEqualStrings(expected, iter.next().?);
        try testing.expect(iter.next() == null);
    }
}

test "snapshot fingerprint stamps every startup directory zsh can read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    for ([_][]const u8{ "inherited", "home", "moved" }) |name| try tmp.dir.createDir(io_mod.getIo(), name, .default_dir);
    const dirs = [_]?[]const u8{
        try io_mod.dirRealpathAlloc(scratch, tmp.dir, "inherited"),
        try io_mod.dirRealpathAlloc(scratch, tmp.dir, "home"),
        try io_mod.dirRealpathAlloc(scratch, tmp.dir, "moved"),
    };

    const before = fingerprintFor(.zsh, &dirs);
    try testing.expectEqual(zsh_system_files_src.len + max_user_dirs * zsh_user_files_src.len, before.len);
    // The last directory's files are watched like the first's.
    try writeTestFile(tmp.dir, "moved/.zshrc", "alias ll='ls -l'\n");
    try testing.expect(!before.eql(&fingerprintFor(.zsh, &dirs)));
}

test "a moved ZDOTDIR keeps the stamps taken before the capture" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    for ([_][]const u8{ "home", "moved" }) |name| try tmp.dir.createDir(io_mod.getIo(), name, .default_dir);
    const home = try io_mod.dirRealpathAlloc(scratch, tmp.dir, "home");
    const moved = try io_mod.dirRealpathAlloc(scratch, tmp.dir, "moved");
    const now = [_]?[]const u8{ null, home, moved };

    const before_capture = fingerprintFor(.zsh, &[_]?[]const u8{ null, home, null });
    // An edit while the capture runs, then the capture reports the move.
    try writeTestFile(tmp.dir, "home/.zshrc", "export ZDOTDIR=moved\n");
    const merged = withMovedZdotdir(before_capture, fingerprintFor(.zsh, &now));
    try testing.expectEqual(before_capture.len + zsh_user_files_src.len, merged.len);
    try testing.expect(!merged.eql(&fingerprintFor(.zsh, &now)));

    // Without an edit during the capture, the merged stamps match.
    const after_edit = fingerprintFor(.zsh, &[_]?[]const u8{ null, home, null });
    const clean = withMovedZdotdir(after_edit, fingerprintFor(.zsh, &now));
    try testing.expect(clean.eql(&fingerprintFor(.zsh, &now)));
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(io_mod.getIo(), .{ .sub_path = path, .data = data });
}

const TestFile = struct { path: []const u8, data: []const u8 };

/// Captures `shell_path` as a login shell in an isolated HOME that holds
/// `files`, and skips the test when the shell is missing. A `.bashrc` also
/// gets a `.bash_profile` that sources it. The caller destroys the returned
/// generation.
fn captureRealShell(shell_path: []const u8, files: []const TestFile) !*Generation {
    return captureRealShellWithPath(shell_path, "/usr/bin:/bin", files);
}

fn captureRealShellWithPath(shell_path: []const u8, inherited_path: []const u8, files: []const TestFile) !*Generation {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), shell_path, .{}) catch return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const home = try io_mod.dirRealpathAlloc(scratch, tmp.dir, ".");
    for (files) |file| {
        if (std.Io.Dir.path.dirname(file.path)) |parent| try tmp.dir.createDirPath(io_mod.getIo(), parent);
        try writeTestFile(tmp.dir, file.path, file.data);
        if (std.mem.eql(u8, file.path, ".bashrc")) {
            try writeTestFile(tmp.dir, ".bash_profile", ". \"$HOME/.bashrc\"\n");
        }
    }

    var environ = Environ.Map.init(scratch);
    try environ.put("HOME", home);
    try environ.put("ZDOTDIR", home);
    try environ.put("PATH", inherited_path);
    try environ.put("TERM", "dumb");

    const outcome = captureWithShell(.{ .shell_path = shell_path, .cwd = home, .environ = &environ });
    return switch (outcome) {
        .ready => |value| value,
        .failed => |reason| {
            // Names the failure in the test output without a direct write.
            try testing.expectEqualStrings("ready", @tagName(reason));
            unreachable;
        },
    };
}

// Both checks name the text in the test output without a direct write.
fn expectReplayHas(generation: *const Generation, needles: []const []const u8) !void {
    for (needles) |needle| {
        if (std.mem.find(u8, generation.replay, needle) == null) {
            try testing.expectEqualStrings(needle, "(missing from the replay)");
        }
    }
}

fn expectReplayLacks(generation: *const Generation, needles: []const []const u8) !void {
    for (needles) |needle| {
        if (std.mem.find(u8, generation.replay, needle) != null) {
            try testing.expectEqualStrings("(absent from the replay)", needle);
        }
    }
}

fn expectRealCapture(shell_path: []const u8, file_name: []const u8, contents: []const u8) !void {
    const generation = try captureRealShell(shell_path, &.{.{ .path = file_name, .data = contents }});
    defer generation.destroy();
    try testing.expectEqualStrings("captured-from-startup", generation.environ.get("FX_TEST_SNAPSHOT_MARKER").?);
    try testing.expect(std.mem.startsWith(u8, generation.environ.get("PATH").?, "/opt/fx-snapshot-marker/bin:"));
    try testing.expect(generation.environ.get("PWD") == null);
    try testing.expect(generation.defines("fxll"));
    try testing.expect(generation.defines("fx_snapshot_function"));
    try testing.expect(std.mem.find(u8, generation.replay, "fx_snapshot_function") != null);
    try testing.expect(std.mem.find(u8, generation.replay, "fxll") != null);
    try testing.expect(std.mem.find(u8, generation.replay, "startup chatter") == null);
}

test "snapshot capture reads a real zsh login shell" {
    try expectRealCapture(
        "/bin/zsh",
        ".zshrc",
        "print -r -- 'startup chatter'\n" ++
            "export FX_TEST_SNAPSHOT_MARKER=captured-from-startup\n" ++
            "export PATH=\"/opt/fx-snapshot-marker/bin:$PATH\"\n" ++
            "alias fxll='print -r -- alias-ok'\n" ++
            "fx_snapshot_function() { print -r -- function-ok; }\n" ++
            "_fx_completion_helper() { :; }\n",
    );
}

test "snapshot capture reads a real bash login shell" {
    try expectRealCapture(
        "/bin/bash",
        ".bashrc",
        "echo 'startup chatter'\n" ++
            "export FX_TEST_SNAPSHOT_MARKER=captured-from-startup\n" ++
            "export PATH=\"/opt/fx-snapshot-marker/bin:$PATH\"\n" ++
            "alias fxll='echo alias-ok'\n" ++
            "fx_snapshot_function() { echo function-ok; }\n",
    );
}

test "snapshot capture restores inherited PATH only on exact system reset" {
    if (comptime !isSupported()) return error.SkipZigTest;
    const inherited = "/opt/fx-venv/bin:/go/bin:/usr/local/go/bin:/usr/local/bin:/usr/bin:/bin";
    const reset_script = "export PATH=\"" ++ shell_resolver.system_root_default_path ++ "\"\n";
    for ([_][]const u8{ "/bin/bash", "/bin/zsh" }) |shell_path| {
        const rc = if (std.mem.endsWith(u8, shell_path, "bash")) ".bash_profile" else ".zshrc";
        const reset_gen = try captureRealShellWithPath(shell_path, inherited, &.{.{ .path = rc, .data = reset_script }});
        defer reset_gen.destroy();
        const restored = reset_gen.environ.get("PATH").?;
        try testing.expect(std.mem.startsWith(u8, restored, "/opt/fx-venv/bin:/go/bin:/usr/local/go/bin:"));

        const switched_gen = try captureRealShellWithPath(
            shell_path,
            inherited,
            &.{.{ .path = rc, .data = "export PATH=\"/opt/fx-base/bin:/usr/bin:/bin\"\n" }},
        );
        defer switched_gen.destroy();
        try testing.expectEqualStrings("/opt/fx-base/bin:/usr/bin:/bin", switched_gen.environ.get("PATH").?);

        const unset_gen = try captureRealShellWithPath(shell_path, inherited, &.{.{ .path = rc, .data = "unset PATH\n" }});
        defer unset_gen.destroy();
        try testing.expectEqual(@as(?[]const u8, null), unset_gen.environ.get("PATH"));
    }
}

test "snapshot capture restores inherited PATH on user default reset without re-injecting sbin" {
    if (comptime !isSupported()) return error.SkipZigTest;
    const inherited = "/opt/fx-venv/bin:/usr/local/sbin://sbin:/usr/bin/../sbin:/proc//self/cwd:/usr/local/bin:/usr/bin:/bin";
    const reset_script = "export PATH=\"" ++ shell_resolver.system_user_default_path ++ "\"\n";
    for ([_][]const u8{ "/bin/bash", "/bin/zsh" }) |shell_path| {
        const rc = if (std.mem.endsWith(u8, shell_path, "bash")) ".bash_profile" else ".zshrc";
        const reset_gen = try captureRealShellWithPath(shell_path, inherited, &.{.{ .path = rc, .data = reset_script }});
        defer reset_gen.destroy();
        try testing.expectEqualStrings(
            "/opt/fx-venv/bin:/usr/local/bin:/usr/bin:/bin:/usr/local/games:/usr/games",
            reset_gen.environ.get("PATH").?,
        );
    }
}

// A wrapper such as Socket Firewall's `pnpm` calls a helper whose name starts
// with `_`, so the replay needs that helper. Completion functions also start
// with `_`, but come from autoload files and stay out of the replay.
test "snapshot capture keeps zsh underscore helpers and skips completion functions" {
    const generation = try captureRealShell("/bin/zsh", &.{
        .{
            .path = ".zshrc",
            .data = "fpath=(\"$HOME/completions\" $fpath)\n" ++
                "_fx_wrap_helper() { print -r -- \"FX_WRAPPED_HELPER_OK $*\"; }\n" ++
                "fxwrapped() { _fx_wrap_helper fxwrapped \"$@\"; }\n" ++
                "eval '_fx_eval_helper() { print -r -- FX_EVAL_HELPER_OK; }'\n" ++
                // compinit registers each completion function this way.
                "autoload -Uz \"$HOME/completions/_fx_comp_stub\"\n" ++
                "autoload -Uz _fx_comp_unresolved\n" ++
                "autoload -Uz +X _fx_comp_loaded\n" ++
                "prompt_fxtheme_setup() { print -r -- FX_PROMPT_THEME_BODY; }\n" ++
                "__fx_snapshot_probe() { print -r -- FX_SNAPSHOT_PREFIX_BODY; }\n",
        },
        .{ .path = "completions/_fx_comp_stub", .data = "print -r -- FX_COMPLETION_STUB_BODY\n" },
        .{ .path = "completions/_fx_comp_unresolved", .data = "print -r -- FX_COMPLETION_UNRESOLVED_BODY\n" },
        .{ .path = "completions/_fx_comp_loaded", .data = "print -r -- FX_COMPLETION_LOADED_BODY\n" },
    });
    defer generation.destroy();
    try expectReplayHas(generation, &.{ "FX_WRAPPED_HELPER_OK", "FX_EVAL_HELPER_OK" });
    try expectReplayLacks(generation, &.{
        "_fx_comp_stub",
        "_fx_comp_unresolved",
        "_fx_comp_loaded",
        "FX_COMPLETION_LOADED_BODY",
        "FX_PROMPT_THEME_BODY",
        "FX_SNAPSHOT_PREFIX_BODY",
    });
    try testing.expect(generation.defines("_fx_comp_stub"));
}

test "snapshot capture keeps bash underscore helpers and skips completion-file functions" {
    const generation = try captureRealShell("/bin/bash", &.{
        .{
            .path = ".bashrc",
            .data = "_fx_wrap_helper() { echo \"FX_WRAPPED_HELPER_OK $*\"; }\n" ++
                "fxwrapped() { _fx_wrap_helper fxwrapped \"$@\"; }\n" ++
                // The defining file decides, not a name that mentions completion.
                "_fx_completion_helper() { echo FX_NAMED_HELPER_OK; }\n" ++
                ". \"$HOME/bash-completion/fx.bash\"\n" ++
                // Under extdebug, a failing DEBUG trap skips the next command.
                "trap false DEBUG\n",
        },
        .{ .path = "bash-completion/fx.bash", .data = "_fx_complete() { echo FX_COMPLETION_FILE_BODY; }\n" ++
            "complete -F _fx_complete fxwrapped\n" },
    });
    defer generation.destroy();
    try expectReplayHas(generation, &.{ "FX_WRAPPED_HELPER_OK", "FX_NAMED_HELPER_OK" });
    try expectReplayLacks(generation, &.{"FX_COMPLETION_FILE_BODY"});
    try testing.expect(generation.defines("_fx_complete"));
}
