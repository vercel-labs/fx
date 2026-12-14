//! The control-file guard's front door: keeps the person's control files as the person last accepted them while fx's
//! agent runs (`RULES.md` R4.3). fx has no sandbox for the agent's commands, so the guard does not read commands: it
//! compares the files themselves after each agent action, puts back what the agent changed, and asks the person about
//! a change it did not see them make. It works the same in every permission mode.
//!
//! Outside code imports only this file (`scripts/check-control-files-boundary.sh`). One guard runs per process, started
//! by the surface that runs agents (the terminal, `fx ask`, ACP) and ended by its exit; every other call is a no-op
//! without one.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const build_options = @import("build_options");
const host_target = @import("../hosts/target.zig");
const process_group = @import("../shared/process_group.zig");
const items = @import("items.zig");
const observe = @import("observe.zig");
const guard_mod = @import("guard.zig");
const plan = @import("plan.zig");
const put_back = @import("put_back.zig");
const record = @import("record.zig");

pub const Item = items.Item;
pub const Surface = plan.Surface;
pub const Notice = guard_mod.Notice;
pub const NoticeAction = guard_mod.NoticeAction;
pub const Question = guard_mod.Question;
/// No question's detail is longer: a host's prompt refuses a longer one (`permission_request.max_explanation_bytes`).
pub const max_question_detail_bytes = guard_mod.max_question_detail_bytes;
pub const Outcome = guard_mod.Outcome;
pub const AcceptedBytes = guard_mod.AcceptedBytes;
pub const Written = guard_mod.Written;
pub const Writers = put_back.Writers;
pub const Lock = put_back.Lock;
pub const guarded_settings_keys = items.guarded_settings_keys;
/// The tool name of a control-file question, as the permission prompt shows it.
pub const question_tool_name = "control_file";

pub const Applied = items.Applied;
pub const AppliedSet = items.AppliedSet;
pub const appliedBy = items.appliedBy;

/// What a check's outcome makes fx derive again.
pub fn reapplyOf(outcome: Outcome) AppliedSet {
    return outcome.reapply;
}

/// The permission mode to apply after the accepted mode changed to `saved`. The person's "keep" applies it as it is,
/// unless the launch pinned the mode; any other change only takes access away, so a stricter mode the person chose for
/// this session stays. `Mode`'s tags go from the strictest to the widest, as `types.PermissionMode`'s do.
pub fn reappliedMode(comptime Mode: type, applied: Mode, saved: Mode, person_kept: bool, pinned: bool) Mode {
    if (person_kept and !pinned) return saved;
    return if (@backingInt(saved) < @backingInt(applied)) saved else applied;
}

/// The widest permission mode any action may use from now on, as a tag number of the mode type; `no_ceiling` until a
/// narrowing of the accepted mode comes in while fx runs. Every surface's actions pass `modeAtMost`, so the narrowing
/// holds for the next tool call and permission check on every agent, whatever mode a job captured.
var mode_ceiling = std.atomic.Value(u8).init(no_ceiling);
const no_ceiling: u8 = std.math.maxInt(u8);

/// The accepted permission mode is now `saved`: a narrowing lowers the ceiling to it at once; the person's "keep"
/// lifts a ceiling a narrowing set up to it.
pub fn applyAcceptedMode(comptime Mode: type, saved: Mode, person_kept: bool) void {
    const rank: u8 = @intCast(@backingInt(saved));
    var ceiling = mode_ceiling.load(.acquire);
    while (true) {
        const next: u8 = if (person_kept) (if (ceiling == no_ceiling) no_ceiling else @max(ceiling, rank)) else @min(ceiling, rank);
        if (next == ceiling) return;
        ceiling = mode_ceiling.cmpxchgWeak(ceiling, next, .acq_rel, .acquire) orelse {
            debug_trace.logf("control_files", "mode ceiling now={s}", .{@tagName(saved)});
            return;
        };
    }
}

/// The person chose `saved` as the permission mode, through fx's own writer: the ceiling a narrowing set rises to it.
pub fn personChoseMode(comptime Mode: type, saved: Mode) void {
    applyAcceptedMode(Mode, saved, true);
}

/// `mode`, lowered to the ceiling a narrowing set, and to ask, the lowest, while actions need the person: full access
/// would otherwise run them unasked.
pub fn modeAtMost(comptime Mode: type, mode: Mode) Mode {
    if (actionsNeedPerson()) return @fromBackingInt(0);
    const ceiling = mode_ceiling.load(.acquire);
    if (ceiling == no_ceiling or @backingInt(mode) <= ceiling) return mode;
    return @fromBackingInt(@intCast(ceiling));
}

/// Whether configured allow rules are paused: a narrowing of the permission rules came in while fx runs, and the rules
/// a running session copied cannot be swapped, so no allow rule lets an action skip its check until fx starts again.
pub fn allowRulesPaused() bool {
    if (comptime is_wasm) return false;
    return guard_mod.allowRulesPaused();
}

/// Whether every action needs the person's approval: a start found a hook item or the permission rules changed in a
/// way it could not judge, and the person has not decided. Permission checks then ask for every action, and where no
/// person can answer the action does not run.
pub fn actionsNeedPerson() bool {
    if (comptime is_wasm) return false;
    return guard_mod.actionsNeedPerson();
}

/// The surface's re-apply loaded the hooks from the accepted state. An answer that changed a hook item keeps actions
/// held until this call.
pub fn hooksLoaded() void {
    if (comptime is_wasm) return;
    guard_mod.hooksLoaded();
}

/// Whether this run sends no model request: its start could not tell which place to send prompts the person chose
/// (`meet.Narrower.holds_requests`). It lasts for the run, since fx picks its provider once.
pub fn requestsHeld() bool {
    if (comptime is_wasm) return false;
    return guard_mod.requestsHeld();
}

/// Tests only: holds requests as such a start does.
pub fn setRequestsHeldForTest(value: bool) void {
    if (comptime is_wasm) return;
    guard_mod.setRequestsHeldForTest(value);
}

/// libfx, in wasm or as the Node addon's kernel, reads no control file: its host passes the providers, the mode, and
/// the MCP servers, and hooks, mods, profiles, and skills are built out. Every call is a no-op there, and the guard's
/// code is not built into it.
const is_wasm = host_target.is_wasm or build_options.libfx_kernel;

var current: std.atomic.Value(?*guard_mod.Guard) = .init(null);

/// Starts this process's guard and takes its first look, with the plan for a change made since the last run: the
/// surface calls it before anything reads a control file (the startup state, the permission mode, MCP, hooks,
/// profiles), so every loader reads the accepted state from the start (`tests/tla/control_files/ControlGuard.tla`
/// mutant-startup-reads-first). The look is a few stats and small reads; it walks no mod tree, which a mod's own load
/// checks (`RULES.md` R2.2). Its notices come with the first `check`, which also asks its questions; until the person
/// answers, loaders use the accepted state. `home` is the surface's own home folder when it has one apart from the
/// process's, as ACP's override. Without a home folder there are no control files, and fx runs without a guard.
pub fn start(gpa: std.mem.Allocator, surface: Surface, writers: Writers, home_override: ?[]const u8) void {
    if (comptime is_wasm) return;
    if (current.load(.acquire) != null) return;
    const home = home_override orelse io_mod.homeDir() orelse return;
    const root = (profile_paths.activeRoot(gpa, home) catch null) orelse return;
    defer gpa.free(root);
    const guard = guard_mod.Guard.init(gpa, .{
        .surface = surface,
        .writers = writers,
        .profile_root = root,
        .home = home,
        .fx_home_set = profile_paths.fxHomeActive(),
    }) catch |err| {
        debug_trace.logf("control_files", "guard not started err={s}", .{@errorName(err)});
        return;
    };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    guard.checkAndKeep(arena_state.allocator()) catch |err| {
        // What the look did not read is held as absent: loaders get the defaults, never the disk's values.
        debug_trace.logf("control_files", "first look failed err={s}: unread items held", .{@errorName(err)});
        guard.failClosed();
    };
    // From now on a run that starts beside this one asks it what the person accepted, never the record.
    guard.serve();
    current.store(guard, .release);
    process_group.setAgentChildrenGone(checkAtReap);
}

/// For a loader's unit test: starts a guard on `home`, as `fx ask` does, so a later write to a control file is one
/// the guard did not accept. `stop` ends it.
pub fn startLookingForTest(gpa: std.mem.Allocator, home: []const u8) void {
    if (!@import("builtin").is_test) @compileError("startLookingForTest is for unit tests");
    start(gpa, .ask, .{}, home);
}

/// For a loader's unit test: holds the running guard as a check on another thread does, or lets it go.
pub fn holdChecksForTest(held: bool) void {
    if (!@import("builtin").is_test) @compileError("holdChecksForTest is for unit tests");
    current.load(.acquire).?.holdForTest(held);
}

/// Ends this process's guard at fx's exit: a run whose agent processes are gone is recorded as a clean exit.
pub fn stop() void {
    if (comptime is_wasm) return;
    process_group.setAgentChildrenGone(null);
    mode_ceiling.store(no_ceiling, .release);
    guard_mod.resumeAllowRules();
    const guard = current.swap(null, .acq_rel) orelse return;
    guard.deinit();
}

pub fn running() bool {
    if (comptime is_wasm) return false;
    return current.load(.acquire) != null;
}

/// Counts an agent tool step. The agent loop calls it right before a step runs, and `noteAgentStepEnd` once the step's
/// calls returned: until then every check counts as the agent's.
pub fn noteAgentStep() void {
    if (comptime is_wasm) return;
    guard_mod.noteAgentStep();
    if (current.load(.acquire)) |guard| guard.noteStepStart();
}

pub fn noteAgentStepEnd() void {
    if (comptime is_wasm) return;
    guard_mod.noteAgentStepEnd();
}

/// The last agent-owned process ended: what it wrote is judged now, as the agent's, so the person's change after it is
/// not (`tests/tla/control_files/ControlGuard.tla` mutant-no-reap-check). Runs on the thread that reaped it, and asks
/// nothing: its notices and questions come with the next check.
fn checkAtReap() void {
    checkKeeping(.at_reap);
}

/// A full check with no place to show what it finds, as for a request of the person's that reads control files with
/// no turn open (ACP's session/new and session/load): a change made since the last check is planned before the
/// request reads the accepted state. Its notices, questions, and changes come with the next `check`.
pub fn checkKeeping(point: Point) void {
    if (comptime is_wasm) return;
    const guard = current.load(.acquire) orelse return;
    var arena_state = std.heap.ArenaAllocator.init(guard.gpa);
    defer arena_state.deinit();
    guard.checkAndKeep(arena_state.allocator()) catch |err| {
        debug_trace.logf("control_files", "check failed point={s} err={s}", .{ @tagName(point), @errorName(err) });
    };
}

/// Where in a turn a check runs, for its trace line.
pub const Point = enum { turn_start, before_step, after_step, before_load, idle_tick, at_reap, person_request };

/// Compares every control file and carries out the guard's plan. Runs off the input path: on the agent's worker, or
/// in a job. Notices and questions belong to `arena`.
pub fn check(arena: std.mem.Allocator, point: Point) Outcome {
    if (comptime is_wasm) return .{};
    const guard = current.load(.acquire) orelse return .{};
    return guard.check(arena) catch |err| {
        debug_trace.logf("control_files", "check failed point={s} err={s}", .{ @tagName(point), @errorName(err) });
        return .{};
    };
}

/// The check a loader runs right before it reads a control file (hooks, MCP, profiles, mods, the sandbox rules). It
/// waits on nothing and writes nothing, so a loader on the UI thread may call it: a file that moved is held from loads
/// until the agent loop's or the idle tick's next `check` plans it.
pub fn checkBeforeLoad() void {
    if (comptime is_wasm) return;
    const guard = current.load(.acquire) orelse return;
    const cancel = holdCancel();
    defer releaseCancel(cancel);
    guard.checkBeforeLoad();
}

/// A loader can run as a task fx cancels, such as the MCP reload at exit, whose busy-pin waits end on the cancel. The
/// guard's reads for it are short and catch their errors, so they run with the cancel held: a cancel that comes during
/// one stays requested for the loader's next wait instead of being used up by the read.
fn holdCancel() std.Io.CancelProtection {
    return io_mod.getIo().swapCancelProtection(.blocked);
}

fn releaseCancel(old: std.Io.CancelProtection) void {
    _ = io_mod.getIo().swapCancelProtection(old);
}

/// The person answered question `id`: keep the change, or put it back.
pub fn answer(arena: std.mem.Allocator, id: u32, keep: bool) Outcome {
    if (comptime is_wasm) return .{};
    const guard = current.load(.acquire) orelse return .{};
    return guard.answer(arena, id, keep) catch |err| {
        debug_trace.logf("control_files", "answer failed id={d} err={s}", .{ id, @errorName(err) });
        return .{};
    };
}

/// A person's step in this process wrote `item` (`/trust`, `/permissions`, `/mcp approve`, `/allowlist`, the person's
/// `fx hook`, `fx mod`): `written` is what it wrote. Called under the file's writer lock, right after the write. The
/// guard accepts exactly that, and only while the disk still holds it; anything else on disk is someone else's change
/// and goes through the normal check. It takes no lock of the guard's, so it never waits on a check.
pub fn accept(item: Item, written: Written) void {
    if (comptime is_wasm) return;
    const guard = current.load(.acquire) orelse return;
    guard.recordPersonWrite(item, written) catch |err| {
        debug_trace.logf("control_files", "dropped a person's write item={s} err={s}: the next check plans it as a change", .{ @tagName(item), @errorName(err) });
    };
}

/// What a loader uses for the control file at `path`, as fx names it (`~/.fx/...`, `~/.claude/settings.json`):
/// - `.disk`: not a control file, or the guard has not taken its first look; use `disk`.
/// - `.absent`: the accepted state has no such file.
/// - `.bytes`: the accepted bytes (whole files, profile files), or `disk` with the accepted values of the guarded keys
///   laid over it (settings files). The caller owns them.
/// No write after the guard's check can reach the load (`tests/tla/control_files/ControlGuard.tla`
/// gap-load-reads-after-check). `disk` is the loader's own read, or null when it found no file.
pub fn guardedRead(alloc: std.mem.Allocator, path: []const u8, disk: ?[]const u8) !AcceptedBytes {
    if (comptime is_wasm) return .disk;
    const guard = current.load(.acquire) orelse return .disk;
    const cancel = holdCancel();
    defer releaseCancel(cancel);
    return guard.guardedRead(alloc, path, disk);
}

/// Whether loaders may read `item` from disk now.
pub fn mayLoad(item: Item) bool {
    if (comptime is_wasm) return true;
    const guard = current.load(.acquire) orelse return true;
    return guard.mayLoad(item);
}

/// Whether the sandbox config changed while fx could not tell who changed it, and the person has not decided. No
/// config at all runs commands on this machine, so the sandbox then places no command at all.
pub fn sandboxUndecided() bool {
    if (comptime is_wasm) return false;
    const guard = current.load(.acquire) orelse return false;
    return guard.undecided(.sandbox);
}

/// `mayLoad` for a loader on the UI thread: never waits; "not now" while a check runs.
pub fn mayLoadNow(item: Item) bool {
    if (comptime is_wasm) return true;
    const guard = current.load(.acquire) orelse return true;
    return guard.mayLoadNow(item);
}

/// Whether the mod `name` may load. A mod whose tree is past the entry cap never loads, with or without a guard (6.8).
pub fn mayLoadMod(name: []const u8) bool {
    if (comptime is_wasm) return true;
    const cancel = holdCancel();
    defer releaseCancel(cancel);
    const guard = current.load(.acquire) orelse return !modTreeOverCap(name);
    return guard.mayLoadMod(name);
}

fn modTreeOverCap(name: []const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = io_mod.homeDir() orelse return false;
    const root = (profile_paths.activeRoot(arena, home) catch return false) orelse return false;
    const mods = items.path(arena, .mods, root, home) catch return false;
    const over = observe.modTreeOverCap(arena, mods, name) catch return false;
    if (over) debug_trace.logf("control_files", "mod not loaded name={f}: its tree is past {d} entries", .{ text_utils.terminalSafe(name), observe.max_tree_entries });
    return over;
}

/// The bytes a loader uses for a whole-file item: the accepted ones, from memory, so nothing written after the check
/// reaches the load; `.disk` before the guard's first check.
pub fn acceptedBytes(alloc: std.mem.Allocator, item: Item) !AcceptedBytes {
    if (comptime is_wasm) return .disk;
    const guard = current.load(.acquire) orelse return .disk;
    return guard.acceptedBytes(alloc, item);
}

pub const PathClass = enum {
    /// Not a control file.
    free,
    /// A control file: only the person changes it, so file tools always ask the person and never run where no person
    /// answers.
    person_only,
    /// `hooks-trust.json`: no file tool changes it, in any mode.
    refused,
    /// The guard's own state (`control-files/`: the record, the run markers, the writer lock, the held copies): no
    /// file tool changes it, in any mode.
    guard_state,
};

/// What `target`, a canonical path from the file tools' resolver, is. The profile root's folder is resolved the way a
/// target is, so a symlinked parent cannot hide a control file; names compare without case, because on macOS a name
/// that differs only in case can be the same file.
pub fn classifyPath(alloc: std.mem.Allocator, target: []const u8) !PathClass {
    if (comptime is_wasm) return .free;
    const home = io_mod.homeDir() orelse return .free;
    const root = (try resolvedProfileRoot(alloc, home)) orelse return .free;
    defer alloc.free(root);
    const real_home = try resolveThroughExisting(alloc, home);
    defer alloc.free(real_home);
    // The guard's own state (the record, the run markers, the writer lock, the held copies) is never the agent's to
    // write: refused, as the trust file is.
    const guard_state = try record.folder(alloc, root);
    defer alloc.free(guard_state);
    if (isSameOrInside(guard_state, target)) return .guard_state;
    for (items.all) |item| {
        const path = try items.path(alloc, item, root, real_home);
        defer alloc.free(path);
        const matches = switch (items.spec(item).kind) {
            .whole_file, .keys => std.ascii.eqlIgnoreCase(target, path),
            .agents, .mods => isSameOrInside(path, target),
        };
        if (!matches) continue;
        return if (item == .hooks_trust) .refused else .person_only;
    }
    return .free;
}

/// The profile root, resolved as a file tool's target is, or null with no profile. The caller owns the result.
fn resolvedProfileRoot(alloc: std.mem.Allocator, home: []const u8) !?[]u8 {
    const raw_root = (try profile_paths.activeRoot(alloc, home)) orelse return null;
    defer alloc.free(raw_root);
    return try resolveThroughExisting(alloc, raw_root);
}

/// Where the guard's own folder is for a walk of `folder`, a resolved folder that `glob_files`, `grep_files` or `@`
/// completion lists. The record and the held copies there keep the control files' bytes, so a walk that listed them
/// would pass a rule that denies reading the file itself, as a direct read would (`classifyPath` `.guard_state`): a walk
/// leaves the folder out, and lists nothing, counts nothing, and reads nothing in it.
pub const GuardStateInWalk = union(enum) {
    /// The walk never reaches the guard's folder.
    outside,
    /// The guard's folder, relative to `folder`: the walk leaves it out. Owned by the caller's allocator.
    below: []u8,
    /// `folder` is the guard's folder or inside it: the walk lists nothing.
    inside,
};

pub fn guardStateInWalk(alloc: std.mem.Allocator, folder: []const u8) !GuardStateInWalk {
    if (comptime is_wasm) return .outside;
    const home = io_mod.homeDir() orelse return .outside;
    const root = (try resolvedProfileRoot(alloc, home)) orelse return .outside;
    defer alloc.free(root);
    const guard_state = try record.folder(alloc, root);
    defer alloc.free(guard_state);
    if (isSameOrInside(guard_state, folder)) return .inside;
    const trimmed = std.mem.trimEnd(u8, folder, "/");
    if (trimmed.len == 0) return .{ .below = try alloc.dupe(u8, std.mem.trimStart(u8, guard_state, "/")) };
    if (!isSameOrInside(trimmed, guard_state)) return .outside;
    return .{ .below = try alloc.dupe(u8, guard_state[trimmed.len + 1 ..]) };
}

/// `path` resolved the way the file tools resolve a new file's target: its nearest folder that exists, through any
/// symlink, then the rest as written, so a symlinked home names a control file before its folder exists. Out of memory
/// is returned: an unresolved folder would not name the file a target resolves to, so the write would pass as free.
/// The caller owns the result.
fn resolveThroughExisting(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var head = path;
    while (true) {
        if (io_mod.realpathAlloc(alloc, head)) |real| {
            if (head.len == path.len) return real;
            defer alloc.free(real);
            const rest_start = if (std.mem.endsWith(u8, head, "/")) head.len else head.len + 1;
            return std.Io.Dir.path.join(alloc, &.{ real, path[rest_start..] });
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        head = std.Io.Dir.path.dirname(head) orelse return alloc.dupe(u8, path);
    }
}

/// The tool error for a file tool on control file `target` where no person can answer, as in `fx ask`. The caller
/// owns the result.
pub fn noPersonRefusal(alloc: std.mem.Allocator, target: []const u8) ![]u8 {
    const shown = try displayTarget(alloc, target);
    defer alloc.free(shown);
    return alloc.print(
        "{f} is one of your control files, so fx changes it only after you allow it, and no one can allow it here.",
        .{text_utils.terminalSafe(shown)},
    );
}

/// How the person reads `target`: under `~/.fx` (or `$FX_HOME`) or `~`, else as it is.
fn displayTarget(alloc: std.mem.Allocator, target: []const u8) ![]u8 {
    const home = io_mod.homeDir() orelse return alloc.dupe(u8, target);
    if (try profile_paths.activeRoot(alloc, home)) |raw_root| {
        defer alloc.free(raw_root);
        const root = io_mod.realpathAlloc(alloc, raw_root) catch try alloc.dupe(u8, raw_root);
        defer alloc.free(root);
        if (isSameOrInside(root, target)) {
            const shown_root = if (profile_paths.fxHomeActive()) "$FX_HOME" else "~/.fx";
            return alloc.print("{s}{s}", .{ shown_root, target[root.len..] });
        }
    }
    const real_home = io_mod.realpathAlloc(alloc, home) catch try alloc.dupe(u8, home);
    defer alloc.free(real_home);
    if (isSameOrInside(real_home, target)) return alloc.print("~{s}", .{target[real_home.len..]});
    return alloc.dupe(u8, target);
}

fn isSameOrInside(folder: []const u8, target: []const u8) bool {
    if (target.len < folder.len) return false;
    if (!std.ascii.eqlIgnoreCase(target[0..folder.len], folder)) return false;
    return target.len == folder.len or target[folder.len] == '/';
}

test {
    _ = @import("items.zig");
    _ = @import("plan.zig");
    _ = @import("keys.zig");
    _ = @import("narrows.zig");
    _ = @import("compare.zig");
    _ = @import("observe.zig");
    _ = @import("record.zig");
    _ = @import("run_id.zig");
    _ = @import("put_back.zig");
    _ = @import("guard.zig");
    _ = @import("live_runs.zig");
    _ = @import("live_answer.zig");
}

test "control files are classified under the profile and home folders, and other paths are free" {
    const alloc = std.testing.allocator;
    const home = io_mod.homeDir() orelse return error.SkipZigTest;
    const raw_root = (try profile_paths.activeRoot(alloc, home)) orelse return error.SkipZigTest;
    defer alloc.free(raw_root);
    const root = io_mod.realpathAlloc(alloc, raw_root) catch try alloc.dupe(u8, raw_root);
    defer alloc.free(root);
    const trust = try std.Io.Dir.path.join(alloc, &.{ root, "hooks-trust.json" });
    defer alloc.free(trust);
    try std.testing.expectEqual(PathClass.refused, try classifyPath(alloc, trust));
    const profile = try std.Io.Dir.path.join(alloc, &.{ root, "agents", "x", "profile.json" });
    defer alloc.free(profile);
    try std.testing.expectEqual(PathClass.person_only, try classifyPath(alloc, profile));
    const settings = try std.Io.Dir.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(settings);
    try std.testing.expectEqual(PathClass.person_only, try classifyPath(alloc, settings));
    // The guard's own state is refused, as the trust file is.
    for ([_][]const u8{ "accepted.json", "runs/1-2", "writer.lock", "held/x" }) |rel| {
        const state = try std.Io.Dir.path.join(alloc, &.{ root, "control-files", rel });
        defer alloc.free(state);
        try std.testing.expectEqual(PathClass.guard_state, try classifyPath(alloc, state));
    }
    const beside = try std.Io.Dir.path.join(alloc, &.{ root, "agents-notes.txt" });
    defer alloc.free(beside);
    try std.testing.expectEqual(PathClass.free, try classifyPath(alloc, beside));
}

test "while actions need the person, every action's mode is ask, full access too" {
    const Mode = enum { ask, auto, yolo };
    defer guard_mod.setActionsNeedPersonForTest(false);
    guard_mod.setActionsNeedPersonForTest(true);
    try std.testing.expectEqual(Mode.ask, modeAtMost(Mode, .yolo));
    try std.testing.expectEqual(Mode.ask, modeAtMost(Mode, .auto));
    guard_mod.setActionsNeedPersonForTest(false);
    try std.testing.expectEqual(Mode.yolo, modeAtMost(Mode, .yolo));
}

test "the re-apply list: a settings change derives again what its keys feed, and a narrowing never widens" {
    try std.testing.expect(appliedBy(.settings, &.{"permission_mode"}).contains(.permission_mode));
    try std.testing.expect(appliedBy(.settings, &.{"enabledMcpjsonServers"}).contains(.mcp_servers));
    try std.testing.expectEqual(@as(usize, 0), appliedBy(.agents, &.{}).count());
    try std.testing.expect(appliedBy(.mods, &.{}).contains(.mcp_servers));
    // The tags of fx's permission mode, from the strictest to the widest.
    const Mode = enum { ask, auto, yolo };
    // A narrowing lowers the mode, and leaves a stricter session mode as it is; the person's keep applies it, unless
    // the launch pinned the mode.
    try std.testing.expectEqual(Mode.auto, reappliedMode(Mode, .yolo, .auto, false, false));
    try std.testing.expectEqual(Mode.ask, reappliedMode(Mode, .ask, .yolo, false, false));
    try std.testing.expectEqual(Mode.yolo, reappliedMode(Mode, .auto, .yolo, true, false));
    try std.testing.expectEqual(Mode.auto, reappliedMode(Mode, .auto, .yolo, true, true));
    try std.testing.expectEqual(Mode.ask, reappliedMode(Mode, .yolo, .ask, false, true));
    // The ceiling: a narrowing caps every mode at once, a keep lifts it to the kept mode.
    defer mode_ceiling.store(no_ceiling, .release);
    try std.testing.expectEqual(Mode.yolo, modeAtMost(Mode, .yolo));
    applyAcceptedMode(Mode, .ask, false);
    try std.testing.expectEqual(Mode.ask, modeAtMost(Mode, .yolo));
    try std.testing.expectEqual(Mode.ask, modeAtMost(Mode, .ask));
    applyAcceptedMode(Mode, .auto, true);
    try std.testing.expectEqual(Mode.auto, modeAtMost(Mode, .yolo));
    applyAcceptedMode(Mode, .yolo, false);
    try std.testing.expectEqual(Mode.auto, modeAtMost(Mode, .yolo));
}
