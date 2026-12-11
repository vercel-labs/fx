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
//! own site, and pass until their fixes remove them.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

const strict_env = "FX_TEST_INPUT_LOOP_NETWORK_GUARD";

threadlocal var on_input_loop: bool = false;
threadlocal var finished_waits: u32 = 0;
threadlocal var known_wait: ?KnownWait = null;
threadlocal var known_wait_waited: bool = false;
threadlocal var reports_for_test: u32 = 0;
threadlocal var stale_reports_for_test: u32 = 0;
// Tests only: every report, seen from any thread.
var report_count_for_test: std.atomic.Value(u32) = .init(0);

/// The waits on the input loop that fx has today, each named by the one site
/// that wraps it in `beginKnownWait`, with the board bug that tracks its fix.
/// A wait there passes. A wait anywhere else still panics in the terminal
/// tests, and so does a listed site that no longer waits, so a fix removes
/// its entry and its `beginKnownWait`. The list only shrinks: never add to it.
pub const KnownWait = enum {
    /// N902: a terminal reset inside tmux runs `tmux` and waits for it.
    tmux_reset_clear,
    /// N903: a sign-in runs the browser opener and waits for it.
    sign_in_browser,
    /// N919: `/feedback` runs the browser opener and waits for it.
    feedback_browser,
    /// N904: `/copy` runs the clipboard tool.
    copy_command_clipboard,
    /// N904: a clipboard text read runs the clipboard tool.
    paste_clipboard_read,
    /// N905: the sign-in after `/mcp add` waits for the MCP owner thread.
    mcp_sign_in_after_add,
    /// N906: closing agents joins their worker threads (`stopSet`).
    close_agent_workers,
    /// N906: closing an instance joins its worker thread (`closeInContext`).
    close_instance_worker,
    /// N906: turning the subagent host off joins its slot threads.
    subagent_slots_join,
    /// N906: a close stops the commands, awaits their stops, and joins their
    /// threads (`stopAllAndJoin`). Bounded since #5433.
    command_threads_stop,
    /// N907: a session close awaits the cancel marker task.
    session_close_cancel_marker,
    /// N908: a cancelled sign-in joins its poll thread.
    sign_in_cancel_join,
    /// N908: a provider switch joins the cancelled catalog fetch.
    catalog_fetch_cancel_join,
    /// N908: the token pass awaits a cancelled credits lookup.
    credits_lookup_cancel,
    /// N908: loading the transcript archive again awaits the cancelled read.
    archive_read_cancel,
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
/// does a wait inside `beginFinishedWait`.
pub fn noteBlockingWork(kind: []const u8) void {
    if (!on_input_loop or finished_waits > 0) return;
    if (known_wait) |site| {
        known_wait_waited = true;
        debug_trace.logf("input_loop", "listed wait on input loop site={t} kind={s}", .{ site, kind });
        return;
    }
    if (comptime builtin.is_test) {
        reports_for_test += 1;
        _ = report_count_for_test.fetchAdd(1, .release);
    }
    debug_trace.logf("input_loop", "blocking work on input loop kind={s}", .{kind});
    if (strict()) std.debug.panic("blocking work on the input loop: {s}", .{kind});
}

/// Starts a wait on work that the caller saw finish, such as a task whose
/// done flag it read. Such a wait returns at once, so it is not reported.
/// Call `end` right after that one wait.
pub fn beginFinishedWait() FinishedWait {
    finished_waits += 1;
    return .{};
}

pub const FinishedWait = struct {
    pub fn end(_: FinishedWait) void {
        finished_waits -= 1;
    }
};

/// Starts the listed wait `site` (`KnownWait`) on the input loop. Wrap only
/// the call that waits, and call `end` right after it.
pub fn beginKnownWait(site: KnownWait) KnownWaitScope {
    if (!on_input_loop) return .{ .site = null, .outer = null, .outer_waited = false };
    const scope: KnownWaitScope = .{ .site = site, .outer = known_wait, .outer_waited = known_wait_waited };
    known_wait = site;
    known_wait_waited = false;
    return scope;
}

pub const KnownWaitScope = struct {
    site: ?KnownWait,
    outer: ?KnownWait,
    outer_waited: bool,

    /// Ends the listed wait. A site that did not wait is stale: in the
    /// terminal tests that panics, so its fix removes the entry.
    pub fn end(self: KnownWaitScope) void {
        const site = self.site orelse return;
        const waited = known_wait_waited;
        known_wait = self.outer;
        known_wait_waited = self.outer_waited or waited;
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
    noteBlockingWork("task_await");
    wrapped_inner.?.await(userdata, future, result, alignment);
}

fn cancelTask(userdata: ?*anyopaque, future: *std.Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
    noteBlockingWork("task_cancel");
    wrapped_inner.?.cancel(userdata, future, result, alignment);
}

fn awaitGroup(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) std.Io.Cancelable!void {
    noteBlockingWork("group_await");
    return wrapped_inner.?.groupAwait(userdata, group, token);
}

fn cancelGroup(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) void {
    noteBlockingWork("group_cancel");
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
    noteBlockingWork("test");
    try std.testing.expectEqual(before, reports_for_test);
}

test "input loop guard reports each task and group wait on the input loop, but not one on finished work" {
    const io = io_mod.getIo();
    const Work = struct {
        fn run() void {}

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

    var finished = try io.concurrent(Work.run, .{});
    {
        const wait = beginFinishedWait();
        defer wait.end();
        finished.await(io);
    }
    try std.testing.expectEqual(before + 4, reports_for_test);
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

test "input loop guard passes a wait at its listed site and reports a site that did not wait" {
    enter();
    defer leave();
    const reports = reports_for_test;
    const stale = stale_reports_for_test;

    const waited = beginKnownWait(.tmux_reset_clear);
    noteBlockingWork("test");
    waited.end();
    try std.testing.expectEqual(reports, reports_for_test);
    try std.testing.expectEqual(stale, stale_reports_for_test);

    const dry = beginKnownWait(.tmux_reset_clear);
    dry.end();
    try std.testing.expectEqual(stale + 1, stale_reports_for_test);

    noteBlockingWork("test");
    try std.testing.expectEqual(reports + 1, reports_for_test);
}

test "input loop guard lists nothing off the input loop" {
    const stale = stale_reports_for_test;
    const dry = beginKnownWait(.tmux_reset_clear);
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
            sites[index] += std.mem.count(u8, source, "beginKnownWait(." ++ name ++ ")");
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
