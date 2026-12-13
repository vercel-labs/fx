//! Marks the thread that runs the TUI input loop. Work on that thread that
//! waits on something outside it, a network request, a child process, or
//! another thread, freezes typing and drawing until that answers (RULES.md
//! R2.1), so the doors such work goes through report it: the request door,
//! the process door, every await and cancel of a `std.Io` task or group
//! (`wrap`, on the `std.Io` that `io.zig` hands out), the joins of raw threads
//! that the input loop reaches, the MCP host's waits for its owner thread, and
//! the condition waits. With `FX_TEST_INPUT_LOOP_NETWORK_GUARD=1`, which the
//! terminal tests set, the report is a panic, so any test that reaches such
//! work fails. The waits fx has today are listed in `KnownWait`, each at its
//! own site with the kinds of wait it does, and pass until their fixes remove
//! them.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

const strict_env = "FX_TEST_INPUT_LOOP_NETWORK_GUARD";

threadlocal var on_input_loop: bool = false;
threadlocal var finished_waits: u32 = 0;
threadlocal var known_wait: ?KnownWait = null;
threadlocal var known_kinds: WaitKinds = .empty;
threadlocal var known_wait_waited: bool = false;
threadlocal var reports_for_test: u32 = 0;
threadlocal var stale_reports_for_test: u32 = 0;
// Tests only: every report, seen from any thread.
var report_count_for_test: std.atomic.Value(u32) = .init(0);

/// The door a wait goes through, which names what it waits for.
pub const WaitKind = enum {
    process_run,
    process_spawn,
    process_spawn_outliving,
    process_run_child,
    request_open,
    gateway_stream,
    bounded_http,
    task_await,
    task_cancel,
    group_await,
    group_cancel,
    thread_join,
    condition_wait,
    mcp_owner_request,
    mcp_credentials_restored,
    mcp_retired_wait,
};

const WaitKinds = std.EnumSet(WaitKind);

/// The waits on the input loop that fx has today, each named by the one site
/// that wraps it in `beginKnownWait`, with the board bug that tracks its fix.
/// A wait of the kinds its site names passes there. A wait of another kind
/// there, a wait anywhere else, and a listed site that no longer waits still
/// panic in the terminal tests, so a fix removes its entry and its
/// `beginKnownWait`. The list only shrinks: a new wait gets its fix, never an
/// entry.
pub const KnownWait = enum {
    /// N903: every sign-in that opens the browser, from all 11 callers of
    /// `openSignInBrowser`, runs the browser opener and waits for it.
    sign_in_browser,
    /// N919: `/feedback` runs the browser opener and waits for it.
    feedback_browser,
    /// N904: `/copy` runs the clipboard tool.
    copy_command_clipboard,
    /// N904: a clipboard text read runs the clipboard tool.
    paste_clipboard_read,
    /// N1090: Cmd+C and Cmd+X in the composer run the clipboard tool and wait
    /// for it (`input_selection_runtime.copyText`).
    composer_copy_clipboard,
    /// N906: closing agents joins their worker threads (`stopSet`).
    close_agent_workers,
    /// N906: closing an instance joins its worker thread (`closeInContext`).
    close_instance_worker,
    /// N906: turning the subagent host off joins its slot threads.
    subagent_slots_join,
    /// N906: a close stops the commands, awaits their stops, and joins their
    /// threads (`stopAllAndJoin`). Bounded since #5433.
    command_threads_stop,
    /// N908: a cancelled sign-in joins its poll thread.
    sign_in_cancel_join,
    /// N908: closing an agent awaits its Ctrl+O archive read that still runs
    /// (`Persistence.deinit`), because the read reads through the agent's
    /// store, which the close frees next. N1058 moves it off the loop.
    archive_read_agent_close,
    /// N1058: closing an agent awaits its session open that still runs, such
    /// as one Esc left (`SessionPickerOpen.deinit`), because the open reads
    /// through the agent's store, which the close frees next. N1058 moves it
    /// off the loop.
    session_open_agent_close,
    /// N1058: closing an agent awaits its pending input restore that still
    /// runs, or one a session switch retired (`PendingInputRestore.deinit`),
    /// because the restore reads the agent's session log, which the close
    /// frees next. N1058 moves it off the loop.
    input_restore_agent_close,
    /// N963, macOS only: a sound cue starts `afplay`.
    sound_cue_spawn,
    /// N964, macOS only: a Keychain read, write, or delete runs a `security`
    /// or osascript child and waits for it, such as for `/logout`. The E2E
    /// runs turn the Keychain off, so no test reaches it.
    keychain_child,
    /// N987: `/skills install` from a GitHub source runs `git clone` and
    /// waits for it (`installFromGitHub`). It needs the network, so no test
    /// reaches it.
    skills_install_clone,
    /// N1008: a scheduled monitor command outside the user's shell
    /// environment is planned on the input loop at each launch
    /// (`app_monitor_runtime.pollScheduledCommand`), and planning a git
    /// command runs safe git's own checks with no deadline
    /// (`safe_git.runCaptured`). No E2E test schedules such a command.
    safe_git_check,
};

/// Marks the calling thread as the input loop until `leave`.
pub fn enter() void {
    on_input_loop = true;
}

pub fn leave() void {
    on_input_loop = false;
}

/// Reports work that is about to wait on something outside the calling
/// thread, such as a server, a child process, or another thread. `kind` names
/// the door it goes through. Work on any other thread passes silently, and so
/// does a wait inside `beginFinishedWait` and a wait of the kinds that the
/// listed site around it names.
pub fn noteBlockingWork(kind: WaitKind) void {
    if (!on_input_loop or finished_waits > 0) return;
    if (known_wait) |site| {
        if (known_kinds.contains(kind)) {
            known_wait_waited = true;
            debug_trace.logf("input_loop", "listed wait on input loop site={t} kind={t}", .{ site, kind });
            return;
        }
        debug_trace.logf("input_loop", "wait of a kind its listed site does not name site={t} kind={t}", .{ site, kind });
    }
    if (comptime builtin.is_test) {
        reports_for_test += 1;
        _ = report_count_for_test.fetchAdd(1, .release);
    }
    debug_trace.logf("input_loop", "blocking work on input loop kind={t}", .{kind});
    if (strict()) std.debug.panic("blocking work on the input loop: {t}", .{kind});
}

/// Tests only: how many waits the guard reported so far, on any thread.
pub fn reportCountForTest() u32 {
    if (comptime !builtin.is_test) @compileError("reportCountForTest is for tests");
    return report_count_for_test.load(.acquire);
}

/// Tests only: how many listed sites ended without their wait on this
/// thread, each a panic in the terminal tests.
pub fn staleReportCountForTest() u32 {
    if (comptime !builtin.is_test) @compileError("staleReportCountForTest is for tests");
    return stale_reports_for_test;
}

/// Starts a wait on a task that has finished, which returns at once, so it
/// is not reported. `done` is the task's own flag that it sets as its last
/// step, read for this call. A wait whose flag is not set yet is reported
/// like any other: the guard cannot see the task itself, since `std.Io`
/// tells no caller whether a task has returned. Call `end` right after that
/// one wait.
pub fn beginFinishedWait(done: bool) FinishedWait {
    if (!done) return .{ .counted = false };
    finished_waits += 1;
    return .{ .counted = true };
}

pub const FinishedWait = struct {
    counted: bool,

    pub fn end(self: FinishedWait) void {
        if (self.counted) finished_waits -= 1;
    }
};

/// Starts the listed wait `site` (`KnownWait`) on the input loop, for waits
/// of `kinds` only. Wrap only the call that waits, and call `end` right
/// after it.
pub fn beginKnownWait(site: KnownWait, kinds: []const WaitKind) KnownWaitScope {
    if (!on_input_loop) return .{ .site = null, .outer = null, .outer_kinds = .empty, .outer_waited = false };
    const scope: KnownWaitScope = .{ .site = site, .outer = known_wait, .outer_kinds = known_kinds, .outer_waited = known_wait_waited };
    known_wait = site;
    known_kinds = .initMany(kinds);
    known_wait_waited = false;
    return scope;
}

pub const KnownWaitScope = struct {
    site: ?KnownWait,
    outer: ?KnownWait,
    outer_kinds: WaitKinds,
    outer_waited: bool,

    /// Ends the listed wait. A site that did not wait is stale: in the
    /// terminal tests that panics, so its fix removes the entry. A wait in a
    /// listed site inside another is that inner site's own, so the outer
    /// site still counts only its own waits.
    pub fn end(self: KnownWaitScope) void {
        const site = self.site orelse return;
        const waited = known_wait_waited;
        known_wait = self.outer;
        known_kinds = self.outer_kinds;
        known_wait_waited = self.outer_waited;
        if (waited) return;
        if (comptime builtin.is_test) stale_reports_for_test += 1;
        debug_trace.logf("input_loop", "listed wait did not wait site={t}", .{site});
        if (strict()) std.debug.panic("input loop wait {t} is listed but did not wait: remove it from input_loop_guard.KnownWait", .{site});
    }
};

fn strict() bool {
    const value = io_mod.getenv(strict_env) orelse return false;
    return std.mem.eql(u8, value, "1");
}

// Installed before threads start, like `net_connect.wrap`.
var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

/// `inner` with every await and cancel of a task or a group reported first:
/// each waits until that work ends on another thread. The vtable is process
/// storage, so every call must pass the same `inner` vtable.
pub fn wrap(inner: std.Io) std.Io {
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.await = awaitTask;
        wrapped_vtable.cancel = cancelTask;
        wrapped_vtable.groupAwait = awaitGroup;
        wrapped_vtable.groupCancel = cancelGroup;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

fn awaitTask(userdata: ?*anyopaque, future: *std.Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
    noteBlockingWork(.task_await);
    wrapped_inner.?.await(userdata, future, result, alignment);
}

fn cancelTask(userdata: ?*anyopaque, future: *std.Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
    noteBlockingWork(.task_cancel);
    wrapped_inner.?.cancel(userdata, future, result, alignment);
}

fn awaitGroup(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) std.Io.Cancelable!void {
    noteBlockingWork(.group_await);
    return wrapped_inner.?.groupAwait(userdata, group, token);
}

fn cancelGroup(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) void {
    noteBlockingWork(.group_cancel);
    wrapped_inner.?.groupCancel(userdata, group, token);
}

test "input loop guard marks only the thread that entered" {
    try std.testing.expect(!on_input_loop);
    enter();
    defer leave();
    try std.testing.expect(on_input_loop);

    const Probe = struct {
        fn run(seen: *bool) void {
            seen.* = on_input_loop;
        }
    };
    var worker_seen = true;
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&worker_seen});
    thread.join();
    try std.testing.expect(!worker_seen);
}

test "input loop guard passes work done off the input loop" {
    try std.testing.expect(!on_input_loop);
    const before = reports_for_test;
    noteBlockingWork(.request_open);
    try std.testing.expectEqual(before, reports_for_test);
}

test "input loop guard reports each task and group wait on the input loop, but not one on finished work" {
    const io = io_mod.getIo();
    const Work = struct {
        fn run() void {}

        fn markDone(done: *std.atomic.Value(bool)) void {
            done.store(true, .release);
        }

        // A group whose tasks all ended has nothing to wait for, so its
        // await and cancel never reach the vtable. This task ends only once
        // the guard reported the wait.
        fn runUntilReported(seen: u32) void {
            // Bounded, so a guard that never reports fails the count below
            // instead of holding the test forever.
            var spins: u64 = 0;
            while (report_count_for_test.load(.acquire) == seen and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
        }
    };
    enter();
    defer leave();
    const before = reports_for_test;

    var awaited = try io.concurrent(Work.run, .{});
    awaited.await(io);
    try std.testing.expectEqual(before + 1, reports_for_test);

    var cancelled = try io.concurrent(Work.run, .{});
    cancelled.cancel(io);
    try std.testing.expectEqual(before + 2, reports_for_test);

    var group: std.Io.Group = .init;
    try group.concurrent(io, Work.runUntilReported, .{report_count_for_test.load(.acquire)});
    try group.await(io);
    try std.testing.expectEqual(before + 3, reports_for_test);
    try group.concurrent(io, Work.runUntilReported, .{report_count_for_test.load(.acquire)});
    group.cancel(io);
    try std.testing.expectEqual(before + 4, reports_for_test);

    var done: std.atomic.Value(bool) = .init(false);
    var finished = try io.concurrent(Work.markDone, .{&done});
    var spins: u64 = 0;
    while (!done.load(.acquire) and spins < 1 << 31) : (spins += 1) std.atomic.spinLoopHint();
    {
        const wait = beginFinishedWait(done.load(.acquire));
        defer wait.end();
        finished.await(io);
    }
    try std.testing.expectEqual(before + 4, reports_for_test);

    // A task that has not set its done flag is still running, so a wait on
    // it under `beginFinishedWait` is reported like any other.
    const never_done: std.atomic.Value(bool) = .init(false);
    var running = try io.concurrent(Work.runUntilReported, .{report_count_for_test.load(.acquire)});
    {
        const wait = beginFinishedWait(never_done.load(.acquire));
        defer wait.end();
        running.await(io);
    }
    try std.testing.expectEqual(before + 5, reports_for_test);
}

test "input loop guard passes task waits off the input loop" {
    const io = io_mod.getIo();
    const Work = struct {
        fn run() void {}
    };
    const before = reports_for_test;
    var future = try io.concurrent(Work.run, .{});
    future.await(io);
    try std.testing.expectEqual(before, reports_for_test);
}

test "input loop guard passes a wait of its kind at its listed site, and reports a wait of another kind and a site that did not wait" {
    enter();
    defer leave();
    const reports = reports_for_test;
    const stale = stale_reports_for_test;

    const waited = beginKnownWait(.sign_in_browser, &.{.process_run_child});
    noteBlockingWork(.process_run_child);
    waited.end();
    try std.testing.expectEqual(reports, reports_for_test);
    try std.testing.expectEqual(stale, stale_reports_for_test);

    // A wait of a kind the site does not name is reported, and is not the
    // site's own wait.
    const other_kind = beginKnownWait(.sign_in_browser, &.{.process_run_child});
    noteBlockingWork(.request_open);
    other_kind.end();
    try std.testing.expectEqual(reports + 1, reports_for_test);
    try std.testing.expectEqual(stale + 1, stale_reports_for_test);

    const dry = beginKnownWait(.sign_in_browser, &.{.process_run_child});
    dry.end();
    try std.testing.expectEqual(stale + 2, stale_reports_for_test);

    noteBlockingWork(.process_run_child);
    try std.testing.expectEqual(reports + 2, reports_for_test);
}

test "a listed site inside another keeps its wait to itself, so the outer site that did not wait is stale" {
    enter();
    defer leave();
    const reports = reports_for_test;
    const stale = stale_reports_for_test;

    const outer = beginKnownWait(.close_agent_workers, &.{.thread_join});
    const inner = beginKnownWait(.mcp_sign_in_after_add, &.{.mcp_owner_request});
    noteBlockingWork(.mcp_owner_request);
    inner.end();
    try std.testing.expectEqual(stale, stale_reports_for_test);
    outer.end();
    try std.testing.expectEqual(stale + 1, stale_reports_for_test);
    try std.testing.expectEqual(reports, reports_for_test);

    // An outer site that waited on its own is not stale.
    const waiting = beginKnownWait(.close_agent_workers, &.{.thread_join});
    noteBlockingWork(.thread_join);
    const nested = beginKnownWait(.mcp_sign_in_after_add, &.{.mcp_owner_request});
    noteBlockingWork(.mcp_owner_request);
    nested.end();
    waiting.end();
    try std.testing.expectEqual(stale + 1, stale_reports_for_test);
    try std.testing.expectEqual(reports, reports_for_test);
}

test "input loop guard lists nothing off the input loop" {
    const stale = stale_reports_for_test;
    const dry = beginKnownWait(.sign_in_browser, &.{.process_run_child});
    dry.end();
    try std.testing.expectEqual(stale, stale_reports_for_test);
}

test "every listed input loop wait is named at exactly one site" {
    const alloc = std.testing.allocator;
    // Set by `zig build test`.
    const root = @import("test_paths").source_root;
    const io = std.testing.io;
    var src = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer src.close(io);
    var walker = try src.walk(alloc);
    defer walker.deinit();
    const names = @typeInfo(KnownWait).@"enum".field_names;
    var sites: [names.len]usize = @splat(0);
    var checked: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        if (std.mem.endsWith(u8, entry.path, "input_loop_guard.zig")) continue;
        checked += 1;
        const source = try src.readFileAlloc(io, entry.path, alloc, .limited(64 << 20));
        defer alloc.free(source);
        inline for (names, 0..) |name, index| {
            sites[index] += std.mem.count(u8, source, "beginKnownWait(." ++ name ++ ", ");
        }
    }
    var wrong: usize = 0;
    inline for (names, 0..) |name, index| {
        if (sites[index] != 1) {
            std.debug.print("input_loop_guard.KnownWait.{s} is named at {d} sites, not 1\n", .{ name, sites[index] });
            wrong += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
    try std.testing.expect(checked > 500);
}
