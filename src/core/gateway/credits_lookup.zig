//! Runs the `/credits` lookup off the input loop as a `std.Io` task. One
//! lookup runs at a time. The event loop takes its result when it finishes.
//! A cancel on the loop retires the task without a wait, and shutdown
//! cancels every task and awaits its bounded requests.

const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const secret = @import("../auth/secret.zig");
const credentials = @import("../auth/credentials.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const gateway_provider = @import("gateway_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");

pub const Start = enum { started, busy };

const renewal_failed_message = "Could not renew the sign-in to check credits. Try again.";
const renewal_sign_in_message = "Your sign-in has expired. Run /login, then check credits again.";

/// Renews a refreshable credential that is past its refresh deadline before
/// the lookup asks for credits.
pub const Renewal = struct {
    transport: oauth_transport.Provider,
    source: credentials.Source,
    account_id: ?[]const u8,
};

pub const Result = struct {
    snapshot: output_contracts.CreditsSnapshot,
    /// The credential the lookup renewed, for the caller to adopt.
    renewed: ?credentials.Credential = null,
    /// The caller's epoch when this lookup's request started.
    epoch: u32 = 0,

    /// Releases everything with `std.heap.c_allocator`, which allocated it.
    pub fn deinit(self: *Result) void {
        self.snapshot.deinit(std.heap.c_allocator);
        if (self.renewed) |*credential| credential.deinit(std.heap.c_allocator);
        self.* = undefined;
    }
};

pub const Lookup = struct {
    task: ?*Task = null,
    /// The epoch the caller passed when the running lookup's task started.
    epoch: u32 = 0,
    /// Lookups `cancel` stopped, which may still run. Each is freed once it
    /// ended (`reapRetired`), and its result is dropped unread.
    retired: ?*Task = null,

    /// Copies `input` and `renewal`, then fetches in a `std.Io` task. Returns
    /// `.busy` while an earlier lookup runs. The result carries `epoch`, so
    /// the caller can tell a reply for an earlier credential.
    /// `provider.context` and the renewal transport's context must outlive
    /// the lookup.
    pub fn start(
        self: *Lookup,
        provider: gateway_provider.CreditsProvider,
        input: gateway_provider.CreditsLookupInput,
        renewal: ?Renewal,
        epoch: u32,
    ) !Start {
        self.reapRetired();
        if (self.task != null) return .busy;
        self.task = try Task.start(provider, input, renewal);
        self.epoch = epoch;
        return .started;
    }

    /// Returns the finished result once, and null while the lookup runs or
    /// when none started. The caller owns the result.
    pub fn take(self: *Lookup) ?Result {
        self.reapRetired();
        const task = self.task orelse return null;
        if (!task.done.isSet()) return null;
        self.task = null;
        const finished_wait = input_loop_guard.beginFinishedWait(task.done.isSet());
        var result = task.finish();
        finished_wait.end();
        result.epoch = self.epoch;
        return result;
    }

    /// The running lookup's wake count, or 0 when none runs. A waiter reads
    /// it before it looks at what it waits for and passes it to
    /// `awaitFinish`, so a finish or a `wake` after that look still ends
    /// the wait.
    pub fn wakeCount(self: *const Lookup) u32 {
        const task = self.task orelse return 0;
        return task.wake_count.load(.acquire);
    }

    /// Waits at most `wait_ms` for the running lookup to finish or for a
    /// `wake`, and returns at once when either came since `seen` was read
    /// or when none runs. A wait can end early, so the caller checks the
    /// lookup and the time again.
    pub fn awaitFinish(self: *Lookup, seen: u32, wait_ms: i64) std.Io.Cancelable!void {
        const task = self.task orelse return;
        _ = task.sleepers.fetchAdd(1, .monotonic);
        defer _ = task.sleepers.fetchSub(1, .monotonic);
        try io_mod.getIo().futexWaitTimeout(u32, &task.wake_count.raw, seen, .{ .duration = .{
            .raw = .fromMilliseconds(wait_ms),
            .clock = .awake,
        } });
    }

    /// Ends every `awaitFinish` on the running lookup at once, so its caller
    /// looks again, such as at a cancel flag it set before this call.
    pub fn wake(self: *Lookup) void {
        const task = self.task orelse return;
        task.wakeWaiters();
    }

    /// `deinit` for process exit, which never waits. A lookup still running,
    /// such as one renewing the sign-in, which is never cut off
    /// (`oauth_transport.Request` `outlives_cancel`), is cancelled and left to
    /// end with the process. It holds only its own copies and static providers.
    /// It stays on `retired`, so only `deinit`, which the process exit skips,
    /// frees it, and frees it once.
    pub fn leaveForExit(self: *Lookup) void {
        self.cancel();
        self.reapRetired();
        if (self.retired == null) return;
        debug_trace.logf("credits", "lookup left running reason=process_exit", .{});
    }

    /// Asks a running lookup to stop and returns at once, so the input loop
    /// never waits for it (R2.1). The task goes on `retired` until it ended,
    /// and nothing reads its result: `take` sees only a newer lookup.
    pub fn cancel(self: *Lookup) void {
        const task = self.task orelse return;
        self.task = null;
        task.cancel.store(true, .seq_cst);
        // A waiter in `awaitFinish` reads `task`, which is gone, and looks again.
        task.wakeWaiters();
        task.next = self.retired;
        self.retired = task;
    }

    /// Frees each retired lookup that ended. Its await finds it done.
    pub fn reapRetired(self: *Lookup) void {
        var link = &self.retired;
        while (link.*) |task| {
            if (!task.done.isSet()) {
                link = &task.next;
                continue;
            }
            link.* = task.next;
            const finished_wait = input_loop_guard.beginFinishedWait(true);
            var result = task.finish();
            finished_wait.end();
            result.deinit();
        }
    }

    /// Cancels every lookup and waits for its bounded requests to stop. For
    /// an end off the input loop.
    pub fn deinit(self: *Lookup) void {
        if (self.task) |task| if (!task.done.isSet()) {
            debug_trace.logf("credits", "lookup dropped reason=shutdown", .{});
        };
        self.cancel();
        while (self.retired) |task| {
            self.retired = task.next;
            var result = task.finish();
            result.deinit();
        }
    }
};

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    const left_bytes = left orelse return right == null;
    const right_bytes = right orelse return false;
    return std.mem.eql(u8, left_bytes, right_bytes);
}

fn snapshotIsUnauthorized(snapshot: output_contracts.CreditsSnapshot) bool {
    const msg = snapshot.err_message orelse return false;
    return std.mem.find(u8, msg, "HTTP 401") != null;
}

fn shouldRetryWithReloadedCredential(
    expected_tenant: ?[]const u8,
    rejected_token: []const u8,
    candidate: credentials.Credential,
) bool {
    if (candidate.token.len == 0 or std.mem.eql(u8, candidate.token, rejected_token)) return false;
    return optionalBytesEqual(expected_tenant, candidate.gatewayTeam());
}

const Task = struct {
    provider: gateway_provider.CreditsProvider,
    credential: ?[]u8,
    credential_source: ?credentials.Source,
    tenant: ?[]u8,
    renewal: ?Renewal,
    renewal_account_id: ?[]u8,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set once `result` is final.
    done: std.Io.Event = .unset,
    /// Changes when the task finishes and on each `Lookup.wake`; a waiter
    /// sleeps on it (`Lookup.awaitFinish`).
    wake_count: std.atomic.Value(u32) = .init(0),
    /// How many threads sleep in `Lookup.awaitFinish`; a test acts once one
    /// does.
    sleepers: std.atomic.Value(u32) = .init(0),
    result: Result = .{ .snapshot = .{} },
    future: std.Io.Future(void) = undefined,
    /// The next lookup on `Lookup.retired`.
    next: ?*Task = null,

    fn start(
        provider: gateway_provider.CreditsProvider,
        input: gateway_provider.CreditsLookupInput,
        renewal: ?Renewal,
    ) !*Task {
        const alloc = std.heap.c_allocator;
        const task = try alloc.create(Task);
        errdefer alloc.destroy(task);
        const credential = if (input.credential) |value| try alloc.dupe(u8, value) else null;
        errdefer if (credential) |value| secret.zeroAndFree(alloc, value);
        const tenant = if (input.tenant) |value| try alloc.dupe(u8, value) else null;
        errdefer if (tenant) |value| alloc.free(value);
        const raw_account_id = (if (renewal) |value| value.account_id else null) orelse input.account_id;
        const account_id = if (raw_account_id) |id| try alloc.dupe(u8, id) else null;
        errdefer if (account_id) |id| alloc.free(id);
        task.* = .{
            .provider = provider,
            .credential = credential,
            .credential_source = input.credential_source,
            .tenant = tenant,
            .renewal = renewal,
            .renewal_account_id = account_id,
        };
        task.future = try io_mod.getIo().concurrent(run, .{task});
        return task;
    }

    fn run(self: *Task) void {
        const alloc = std.heap.c_allocator;
        var credential: ?[]const u8 = self.credential;
        var tenant: ?[]const u8 = self.tenant;
        if (self.renewal) |renewal| {
            var transport: oauth_transport.Cancellable = .{ .inner = renewal.transport, .cancel_flag = &self.cancel, .cancel_until_sent = true };
            const renewed = auth_runtime.refreshCredentialForRoute(
                transport.provider(),
                alloc,
                renewal.source,
                .if_needed,
                self.renewal_account_id,
                self.tenant,
                null,
                null,
            ) catch |err| {
                // A cancel is no renewal failure: the lookup ends with no message.
                if (err == error.Cancelled) {
                    self.finished();
                    return;
                }
                debug_trace.logf("credits", "lookup could not renew source={t} err={s}", .{ renewal.source, @errorName(err) });
                const message = if (auth_runtime.classifyCredentialFailure(renewal.source, err).requiresSignIn())
                    renewal_sign_in_message
                else
                    renewal_failed_message;
                self.result.snapshot = .{ .err_message = alloc.dupe(u8, message) catch null };
                self.finished();
                return;
            };
            if (renewed) |value| {
                var owned = value;
                if (self.tenant != null and !optionalBytesEqual(self.tenant, owned.gatewayTeam())) {
                    debug_trace.logf("credits", "lookup renewal rejected reason=tenant_mismatch", .{});
                    owned.deinit(alloc);
                    self.result.snapshot = .{ .err_message = alloc.dupe(u8, renewal_failed_message) catch null };
                    self.finished();
                    return;
                }
                self.result.renewed = owned;
                credential = owned.token;
                tenant = owned.gatewayTeam();
            }
        }
        self.result.snapshot = self.provider.fetch(alloc, .{
            .credential = credential,
            .credential_source = self.credential_source,
            .account_id = self.renewal_account_id,
            .tenant = tenant,
            .cancel_flag = &self.cancel,
        });
        if (snapshotIsUnauthorized(self.result.snapshot) and !self.cancel.load(.seq_cst)) {
            if (credential) |rejected| if (rejected.len > 0) {
                if (self.reloadStoredForRetry(alloc, rejected)) |reloaded_value| {
                    var reloaded = reloaded_value;
                    if (shouldRetryWithReloadedCredential(self.tenant, rejected, reloaded)) {
                        self.result.snapshot.deinit(alloc);
                        self.result.snapshot = self.provider.fetch(alloc, .{
                            .credential = reloaded.token,
                            .credential_source = self.credential_source,
                            .account_id = reloaded.accountId() orelse self.renewal_account_id,
                            .previous_credential = rejected,
                            .tenant = self.tenant,
                            .cancel_flag = &self.cancel,
                        });
                        if (self.result.renewed) |*prev| prev.deinit(alloc);
                        self.result.renewed = reloaded;
                    } else {
                        debug_trace.logf("credits", "lookup retry skipped reason=tenant_or_token_mismatch", .{});
                        reloaded.deinit(alloc);
                    }
                }
            };
        }
        self.finished();
    }

    fn reloadStoredForRetry(self: *const Task, alloc: std.mem.Allocator, rejected: []const u8) ?credentials.Credential {
        const sign_in = auth_runtime.SharedSignIn.forSource(self.credential_source, self.renewal_account_id, self.tenant) orelse return null;
        return auth_runtime.storedReplacement(alloc, sign_in, rejected) catch null;
    }

    fn finished(self: *Task) void {
        self.done.set(io_mod.getIo());
        // After `done`, so a reader that sees the line can take the result
        // (`tests/e2e/cli.test.ts` "fx ask --no-save starts on the saved Token
        // Pass answer and leaves it as it was when the check answers otherwise
        // or late").
        debug_trace.logf("credits", "lookup finished", .{});
        self.wakeWaiters();
    }

    fn wakeWaiters(self: *Task) void {
        _ = self.wake_count.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.wake_count.raw, std.math.maxInt(u32));
    }

    /// Awaits the task, frees it, and returns its result.
    fn finish(self: *Task) Result {
        self.future.await(io_mod.getIo());
        const result = self.result;
        const alloc = std.heap.c_allocator;
        if (self.credential) |value| secret.zeroAndFree(alloc, value);
        if (self.tenant) |value| alloc.free(value);
        if (self.renewal_account_id) |id| alloc.free(id);
        alloc.destroy(self);
        return result;
    }
};

const HeldCredits = @import("credits_lookup_testing.zig").HeldCredits;

fn takeWhenDone(lookup: *Lookup) Result {
    while (true) {
        if (lookup.take()) |result| return result;
        std.Thread.yield() catch {};
    }
}

test "credits lookup at exit keeps a lookup still running for its deinit, after a start freed the retired one that ended" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var ended: HeldCredits = .{};
    var running: HeldCredits = .{ .ignores_cancel = true };
    var lookup: Lookup = .{};
    // Frees each lookup once, also the one left for exit, after the release
    // below, and when a check fails first.
    defer lookup.deinit();
    defer running.release();
    ended.release();

    try std.testing.expectEqual(Start.started, try lookup.start(ended.provider(), .{ .credential = null, .tenant = null }, null, 0));
    const ended_task = lookup.task.?;
    lookup.cancel();
    // The retired lookup ends before the next start, as it often does on macOS.
    ended_task.done.waitUncancelable(io_mod.getIo());
    try std.testing.expectEqual(Start.started, try lookup.start(running.provider(), .{ .credential = null, .tenant = null }, null, 1));
    try std.testing.expect(lookup.retired == null);
    const running_task = lookup.task.?;

    lookup.leaveForExit();
    try std.testing.expect(lookup.task == null);
    try std.testing.expect(lookup.retired == running_task);
    try std.testing.expect(running_task.next == null);
    try std.testing.expect(running_task.cancel.load(.seq_cst));
    try std.testing.expect(!running_task.done.isSet());
}

test "credits lookup hands over its finished snapshot once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var fake: HeldCredits = .{};
    var lookup: Lookup = .{};
    defer lookup.deinit();

    var credential = "credential".*;
    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{
        .credential = &credential,
        .tenant = "tenant",
    }, null, 0));
    // The lookup owns copies, so the caller's buffers may change at once.
    @memset(&credential, 'x');
    try std.testing.expect(lookup.take() == null);

    fake.release();
    var result = takeWhenDone(&lookup);
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.snapshot.balance.?);
    try std.testing.expect(result.renewed == null);
    try std.testing.expect(fake.saw_input.load(.seq_cst));
    try std.testing.expect(lookup.take() == null);
}

test "credits lookup reports busy while one runs" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var fake: HeldCredits = .{};
    var lookup: Lookup = .{};
    defer lookup.deinit();

    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, null, 0));
    try std.testing.expectEqual(Start.busy, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, null, 0));

    fake.release();
    var result = takeWhenDone(&lookup);
    result.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.calls.load(.seq_cst));
    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, null, 0));
}

test "credits lookup wakes a waiter when it finishes, and a wait with none running returns at once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const wait_ms: i64 = 5_000;
    var fake: HeldCredits = .{};
    var lookup: Lookup = .{};
    defer lookup.deinit();

    var started_ms = io_mod.awakeMilliTimestamp();
    try lookup.awaitFinish(lookup.wakeCount(), wait_ms);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started_ms < @divTrunc(wait_ms, 2));

    _ = try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, null, 0);
    const seen = lookup.wakeCount();
    const releaser = try std.Thread.spawn(.{}, HeldCredits.releaseOnceWaiting, .{ &fake, &lookup.task.?.sleepers, 2 * wait_ms });
    started_ms = io_mod.awakeMilliTimestamp();
    const waited = lookup.awaitFinish(seen, wait_ms);
    const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;
    // Joined before the wait's error returns, since the thread reads the
    // fake and the task, which the deinit frees.
    releaser.join();
    try waited;

    var result = lookup.take() orelse return error.TestExpectedFinished;
    result.deinit();
    try std.testing.expect(waited_ms < @divTrunc(wait_ms, 2));
}

test "credits lookup at exit is cancelled and left running instead of waited for" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var fake: HeldCredits = .{ .ignores_cancel = true };
    var lookup: Lookup = .{};
    // The process would end before this deinit; the test frees the lookup
    // left for exit with it, after the release below.
    defer lookup.deinit();
    defer fake.release();

    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, null, 0));
    while (fake.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    const task = lookup.task.?;
    lookup.leaveForExit();
    try std.testing.expect(lookup.task == null);
    try std.testing.expect(lookup.retired == task);
    try std.testing.expect(task.cancel.load(.seq_cst));
    try std.testing.expect(!task.done.isSet());
}

test "credits lookup frees several retired lookups that ended in one pass, with no wait the guard counts" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var first: HeldCredits = .{ .ignores_cancel = true };
    var second: HeldCredits = .{ .ignores_cancel = true };
    var lookup: Lookup = .{};
    defer lookup.deinit();
    // Before the deinit, which awaits the tasks, when a check fails first.
    defer first.release();
    defer second.release();

    try std.testing.expectEqual(Start.started, try lookup.start(first.provider(), .{ .credential = null, .tenant = null }, null, 0));
    // A failed yield only spins once more.
    while (first.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    const first_task = lookup.task.?;
    lookup.cancel();
    try std.testing.expectEqual(Start.started, try lookup.start(second.provider(), .{ .credential = null, .tenant = null }, null, 1));
    while (second.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    const second_task = lookup.task.?;
    lookup.cancel();
    try std.testing.expect(lookup.retired == second_task);
    try std.testing.expect(second_task.next == first_task);

    first.release();
    second.release();
    first_task.done.waitUncancelable(io_mod.getIo());
    second_task.done.waitUncancelable(io_mod.getIo());
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    lookup.reapRetired();
    input_loop_guard.leave();
    try std.testing.expect(lookup.retired == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "credits lookup at exit frees a retired lookup that ended and leaves the ones still running" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var ended: HeldCredits = .{ .ignores_cancel = true };
    var running: HeldCredits = .{ .ignores_cancel = true };
    var current: HeldCredits = .{ .ignores_cancel = true };
    var lookup: Lookup = .{};
    // The process would end before this deinit; the test frees the lookups
    // left for exit with it, after the releases below.
    defer lookup.deinit();
    defer ended.release();
    defer running.release();
    defer current.release();

    try std.testing.expectEqual(Start.started, try lookup.start(ended.provider(), .{ .credential = null, .tenant = null }, null, 0));
    // A failed yield only spins once more.
    while (ended.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    const ended_task = lookup.task.?;
    lookup.cancel();
    try std.testing.expectEqual(Start.started, try lookup.start(running.provider(), .{ .credential = null, .tenant = null }, null, 1));
    while (running.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    const running_task = lookup.task.?;
    lookup.cancel();
    try std.testing.expectEqual(Start.started, try lookup.start(current.provider(), .{ .credential = null, .tenant = null }, null, 2));
    while (current.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    const current_task = lookup.task.?;
    ended.release();
    ended_task.done.waitUncancelable(io_mod.getIo());

    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    lookup.leaveForExit();
    input_loop_guard.leave();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(lookup.task == null);
    try std.testing.expect(lookup.retired == current_task);
    try std.testing.expect(current_task.next == running_task);
    try std.testing.expect(running_task.next == null);
    try std.testing.expect(current_task.cancel.load(.seq_cst));
    try std.testing.expect(!running_task.done.isSet());
    try std.testing.expect(!current_task.done.isSet());
}

test "credits lookup shutdown cancels a stalled fetch and waits for it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var fake: HeldCredits = .{};
    var lookup: Lookup = .{};

    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, null, 0));
    while (fake.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    lookup.deinit();

    try std.testing.expect(lookup.task == null);
    try std.testing.expect(!fake.released.load(.seq_cst));
}

/// Every request ends as a cancel, as after a Ctrl-C during a renewal.
const CancelledRenewal = struct {
    fn execute(_: ?*anyopaque, _: std.mem.Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        return error.Cancelled;
    }

    const provider: oauth_transport.Provider = .{ .context = null, .execute_fn = execute };
};

fn traceText(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return alloc.dupe(u8, ""),
        else => return err,
    };
    defer file.close(zio);
    return io_mod.readFileToEnd(alloc, &file, 8192);
}

test "credits lookup ends a cancelled sign-in renewal as a cancel, with no failure message or trace" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("expired-access", "team_fixture", 1);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home.home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var fake: HeldCredits = .{};
    var lookup: Lookup = .{};
    defer lookup.deinit();
    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, .{
        .transport = CancelledRenewal.provider,
        .source = .fx_login,
        .account_id = null,
    }, 0));
    var result = takeWhenDone(&lookup);
    defer result.deinit();
    try std.testing.expect(result.snapshot.err_message == null);
    try std.testing.expect(result.renewed == null);
    try std.testing.expectEqual(@as(usize, 0), fake.calls.load(.seq_cst));

    const trace = try traceText(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "lookup could not renew") == null);
}

/// Answers the renewal's discovery, then holds the token request before its
/// send until a cancel reaches its gate. Without a gate it records nothing
/// and fails at once, so the test fails instead of waiting.
const StallBeforeRenewalSend = struct {
    entered: std.atomic.Value(bool) = .init(false),
    saw_gate: std.atomic.Value(bool) = .init(false),

    const max_polls: usize = 1_000_000;

    fn provider(self: *StallBeforeRenewalSend) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: std.mem.Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *StallBeforeRenewalSend = @ptrCast(@alignCast(raw.?));
        if (request.method == .get) return .{
            .disposition = .accepted,
            .body = try alloc.dupe(u8, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/oauth/device\",\"token_endpoint\":\"https://vercel.com/oauth/token\"}"),
        };
        self.entered.store(true, .seq_cst);
        const gate = request.send_gate orelse return error.TestUnexpectedResult;
        self.saw_gate.store(true, .seq_cst);
        var polls: usize = 0;
        while (polls < max_polls) : (polls += 1) {
            if (gate.cancelBeforeSend()) return error.Cancelled;
            // A failed yield only skips one pause before the next poll.
            std.Thread.yield() catch {};
        }
        return error.TestUnexpectedResult;
    }
};

test "credits lookup deinit ends a renewal that stalls before its send as a cancel" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("expired-access", "team_fixture", 1);

    var fake: HeldCredits = .{};
    var renewal: StallBeforeRenewalSend = .{};
    var lookup: Lookup = .{};
    try std.testing.expectEqual(Start.started, try lookup.start(fake.provider(), .{ .credential = null, .tenant = null }, .{
        .transport = renewal.provider(),
        .source = .fx_login,
        .account_id = null,
    }, 0));
    var polls: usize = 0;
    while (!renewal.entered.load(.seq_cst) and polls < StallBeforeRenewalSend.max_polls) : (polls += 1) {
        // A failed yield only skips one pause before the next poll.
        std.Thread.yield() catch {};
    }

    const started_ms = io_mod.awakeMilliTimestamp();
    lookup.deinit();
    const waited_ms = io_mod.awakeMilliTimestamp() - started_ms;

    try std.testing.expectEqual(true, renewal.saw_gate.load(.seq_cst));
    try std.testing.expectEqual(true, waited_ms < 5_000);
    try std.testing.expectEqual(@as(usize, 0), fake.calls.load(.seq_cst));
}

test "credits lookup 401 retry rejects tenant mismatch and identical token, and retries once when tenant matches" {
    // Pure guard checks.
    var tok_new = "tok-new".*;
    var tok_old = "tok-old".*;
    var tok_empty = "".*;
    var team_a = "team_a".*;
    var team_b = "team_b".*;
    try std.testing.expect(!shouldRetryWithReloadedCredential("team_a", "tok-old", .{ .token = &tok_new, .source = .fx_login, .team_id = &team_b }));
    try std.testing.expect(!shouldRetryWithReloadedCredential("team_a", "tok-old", .{ .token = &tok_new, .source = .fx_login, .team_id = null }));
    try std.testing.expect(!shouldRetryWithReloadedCredential(null, "tok-old", .{ .token = &tok_new, .source = .fx_login, .team_id = &team_a }));
    try std.testing.expect(!shouldRetryWithReloadedCredential("team_a", "tok-old", .{ .token = &tok_old, .source = .fx_login, .team_id = &team_a }));
    try std.testing.expect(!shouldRetryWithReloadedCredential("team_a", "tok-old", .{ .token = &tok_empty, .source = .fx_login, .team_id = &team_a }));
    try std.testing.expect(shouldRetryWithReloadedCredential("team_a", "tok-old", .{ .token = &tok_new, .source = .fx_login, .team_id = &team_a }));

    if (builtin.single_threaded) return error.SkipZigTest;
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const alloc = std.testing.allocator;
    const StubProvider = struct {
        calls: std.atomic.Value(usize) = .init(0),
        accept_token: []const u8 = "tok-fresh-a",

        fn provider(self: *@This()) gateway_provider.CreditsProvider {
            return .{ .context = self, .fetch_fn = fetch };
        }

        fn fetch(raw: ?*anyopaque, a: std.mem.Allocator, input: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.calls.fetchAdd(1, .seq_cst);
            if (std.mem.eql(u8, input.credential orelse "", self.accept_token)) {
                return .{ .balance = a.dupe(u8, "99") catch null };
            }
            return .{ .err_message = a.dupe(u8, "API access denied · HTTP 401") catch null };
        }
    };

    // Stored login for team_b must not trigger a retry for a team_a lookup.
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("tok-fresh-b", "team_b", stored_login_testing.far_future_ms);

    var stub_mismatch: StubProvider = .{};
    var lookup_mismatch: Lookup = .{};
    defer lookup_mismatch.deinit();
    try std.testing.expectEqual(Start.started, try lookup_mismatch.start(stub_mismatch.provider(), .{
        .credential = "tok-old",
        .credential_source = .fx_login,
        .tenant = "team_a",
    }, null, 0));
    var res_mismatch = takeWhenDone(&lookup_mismatch);
    defer res_mismatch.deinit();
    try std.testing.expectEqual(@as(usize, 1), stub_mismatch.calls.load(.seq_cst));
    try std.testing.expect(res_mismatch.renewed == null);

    // Stored login for team_a retries once and succeeds.
    try home.store("tok-fresh-a", "team_a", stored_login_testing.far_future_ms);
    var stub_match: StubProvider = .{};
    var lookup_match: Lookup = .{};
    defer lookup_match.deinit();
    try std.testing.expectEqual(Start.started, try lookup_match.start(stub_match.provider(), .{
        .credential = "tok-old",
        .credential_source = .fx_login,
        .tenant = "team_a",
    }, null, 0));
    var res_match = takeWhenDone(&lookup_match);
    defer res_match.deinit();
    try std.testing.expectEqual(@as(usize, 2), stub_match.calls.load(.seq_cst));
    try std.testing.expectEqualStrings("99", res_match.snapshot.balance.?);
    try std.testing.expectEqualStrings("team_a", res_match.renewed.?.gatewayTeam().?);
}

test "credits lookup 401 retry scopes reload by input.account_id when renewal is null" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const oauth_session = @import("../auth/oauth_session.zig");
    const stored_login_testing = @import("../auth/stored_login_testing.zig");
    const alloc = std.testing.allocator;
    const StubProvider = struct {
        calls: std.atomic.Value(usize) = .init(0),

        fn provider(self: *@This()) gateway_provider.CreditsProvider {
            return .{ .context = self, .fetch_fn = fetch };
        }

        fn fetch(raw: ?*anyopaque, a: std.mem.Allocator, input: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.calls.fetchAdd(1, .seq_cst);
            if (std.mem.eql(u8, input.credential orelse "", "tok-fresh-acct1")) {
                return .{ .balance = a.dupe(u8, "99") catch null };
            }
            return .{ .err_message = a.dupe(u8, "API access denied · HTTP 401") catch null };
        }
    };

    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    var buf: [512]u8 = undefined;
    const json = try std.mem.print(&buf, "{{\"version\":1,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
        "\"access_token\":\"tok-fresh-acct1\",\"refresh_token\":\"refresh\",\"expires_at_ms\":{d}," ++
        "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_a\",\"account_id\":\"acct_test_1\"}}", .{stored_login_testing.far_future_ms});
    try oauth_session.seedLoginForTest(alloc, null, json);

    // Different account_id must not trigger a retry.
    var stub_other: StubProvider = .{};
    var lookup_other: Lookup = .{};
    defer lookup_other.deinit();
    try std.testing.expectEqual(Start.started, try lookup_other.start(stub_other.provider(), .{
        .credential = "tok-old",
        .credential_source = .fx_login,
        .account_id = "acct_test_2",
        .tenant = "team_a",
    }, null, 0));
    var res_other = takeWhenDone(&lookup_other);
    defer res_other.deinit();
    try std.testing.expectEqual(@as(usize, 1), stub_other.calls.load(.seq_cst));
    try std.testing.expect(res_other.renewed == null);

    // Matching input.account_id retries once even with renewal == null.
    var stub_match: StubProvider = .{};
    var lookup_match: Lookup = .{};
    defer lookup_match.deinit();
    try std.testing.expectEqual(Start.started, try lookup_match.start(stub_match.provider(), .{
        .credential = "tok-old",
        .credential_source = .fx_login,
        .account_id = "acct_test_1",
        .tenant = "team_a",
    }, null, 0));
    var res_match = takeWhenDone(&lookup_match);
    defer res_match.deinit();
    try std.testing.expectEqual(@as(usize, 2), stub_match.calls.load(.seq_cst));
    try std.testing.expectEqualStrings("99", res_match.snapshot.balance.?);
    try std.testing.expectEqualStrings("acct_test_1", res_match.renewed.?.accountId().?);
}
