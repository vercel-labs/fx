//! Runs the real `/usage` reader (src/usage/accounts.zig and its AI Gateway
//! dashboard) as the process of tests/tla/usage/TokenPassUsage.tla, for
//! walk.ts.
//!
//!   lab <home>
//!
//! walk.ts copies this file into a scratch `src/` beside a copy of
//! src/usage/ and builds it there, because Zig imports only files under the
//! root file's folder.
//!
//! Each line on stdin is one step; each step prints one JSON line of what the
//! reader shows:
//!
//!   open <n>                  the host opens the reader with API key n (0: none)
//!   close | manual | poll | observe
//!   now <tick>                the clock moves to model time <tick>
//!   truth <n> <pass> <window> <left>
//!                             what AI Gateway answers for key n from now on (0 or 1)
//!   credits ok|fail           the Token Pass request in flight answers
//!   report ok|refused|failed  the usage report request in flight answers
//!
//! A fetch's requests wait, one at a time, until the walk answers them: the
//! Token Pass request, then the first report request. Later report requests
//! of the same fetch get the same answer at once. A credits answer carries
//! its key in `granted`, so the walk can tell whose answer the block shows.
const std = @import("std");
const usage = @import("usage/usage.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Model tick 0 is 10:00 UTC on a mid-month day. One tick is longer than the
/// 60-second floor, and two are at least the 15-minute timer, as in the model.
const base_ms: i64 = 20_740 * std.time.ms_per_day + 10 * std.time.ms_per_hour;
const tick_ms: i64 = 10 * std.time.ms_per_min;

const max_keys = 3;

const Truth = struct { pass: bool = false, window: bool = false, left: bool = false };

const Part = enum(u8) { none, credits, report };
const Cred = enum(u8) { none, pending, done };
const CreditsAnswer = enum(u8) { ok, fail };
const ReportAnswer = enum(u8) { ok, refused, failed };

const Lab = struct {
    io: Io,
    now_tick: std.atomic.Value(i64) = .init(0),
    truth: [max_keys]Truth = @splat(.{}),
    /// The gate a request waits in, set before `entered`.
    waiting: std.atomic.Value(Part) = .init(.none),
    entered: Io.Event = .unset,
    released: Io.Event = .unset,
    /// The fetch in flight: whose, when it started, and its Token Pass part.
    job_active: std.atomic.Value(bool) = .init(false),
    job_n: std.atomic.Value(u32) = .init(0),
    job_at: std.atomic.Value(i64) = .init(0),
    job_cred: std.atomic.Value(Cred) = .init(.none),
    job_cancel: std.atomic.Value(?*std.atomic.Value(bool)) = .init(null),
    /// Set once the walk answered the report: the fetch's later report
    /// requests pass.
    report_open: std.atomic.Value(bool) = .init(false),
    credits_answer: std.atomic.Value(CreditsAnswer) = .init(.ok),
    report_answer: std.atomic.Value(ReportAnswer) = .init(.ok),

    fn host(self: *Lab, home: []const u8) usage.Host {
        return .{ .ctx = self, .fetch_fn = fetch, .now_fn = now, .io_fn = ioOf, .home = home };
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *Lab = @ptrCast(@alignCast(ctx.?));
        return base_ms + self.now_tick.load(.acquire) * tick_ms;
    }

    fn ioOf(ctx: ?*anyopaque) Io {
        const self: *Lab = @ptrCast(@alignCast(ctx.?));
        return self.io;
    }

    /// The first request of a fetch names it.
    fn begin(self: *Lab, n: u32, cancel: *std.atomic.Value(bool), cred: Cred) void {
        if (self.job_active.load(.acquire)) return;
        self.job_n.store(n, .release);
        self.job_at.store(self.now_tick.load(.acquire), .release);
        self.job_cancel.store(cancel, .release);
        self.job_cred.store(cred, .release);
        self.job_active.store(true, .release);
    }

    fn wait(self: *Lab, part: Part) void {
        self.waiting.store(part, .release);
        self.entered.set(self.io);
        self.released.waitUncancelable(self.io);
        self.released.reset();
        self.waiting.store(.none, .release);
    }

    fn fetch(ctx: ?*anyopaque, alloc: Allocator, request: usage.Request, cancel: *std.atomic.Value(bool)) usage.FetchError!usage.Response {
        const self: *Lab = @ptrCast(@alignCast(ctx.?));
        const n = keyOf(request.bearer);
        if (std.mem.startsWith(u8, request.path, usage.token_pass.credits_path)) {
            self.begin(n, cancel, .pending);
            self.wait(.credits);
            if (cancel.load(.acquire)) return error.Cancelled;
            self.job_cred.store(.done, .release);
            if (self.credits_answer.load(.acquire) == .fail) return error.Unavailable;
            return .{ .status = 200, .body = try creditsBody(alloc, self.truth[@min(n, max_keys - 1)], n) };
        }
        // A fetch that asked no Token Pass starts with its report.
        self.begin(n, cancel, .none);
        if (!self.report_open.load(.acquire)) self.wait(.report);
        if (cancel.load(.acquire)) return error.Cancelled;
        return switch (self.report_answer.load(.acquire)) {
            .ok => .{ .status = 200, .body = try alloc.dupe(u8, "{\"results\":[]}") },
            .refused => .{ .status = 403, .body = try alloc.dupe(u8, "{}") },
            .failed => error.Unavailable,
        };
    }
};

/// The n of `key-n`.
fn keyOf(bearer: []const u8) u32 {
    const dash = std.mem.findScalarLast(u8, bearer, '-') orelse return 0;
    return std.fmt.parseInt(u32, bearer[dash + 1 ..], 10) catch 0;
}

fn creditsBody(alloc: Allocator, truth: Truth, n: u32) Allocator.Error![]u8 {
    if (!truth.pass) return alloc.dupe(u8, "{\"balance\":\"0\",\"token_pass\":null}");
    const window = if (truth.window)
        "{\"limit\":\"1\",\"used\":\"0.5\",\"started_at\":\"2026-10-14T09:00:00.000Z\",\"resets_at\":\"2026-10-14T14:00:00.000Z\"}"
    else
        "null";
    return alloc.print("{{\"balance\":\"0\",\"token_pass\":{{\"granted\":\"{d}\",\"remaining\":\"{s}\",\"resets_at\":\"2026-11-01T00:00:00.000Z\",\"window\":{s}}}}}", .{
        n, if (truth.left) "1" else "0", window,
    });
}

const Session = struct {
    lab: *Lab,
    accounts: usage.Accounts,
    signed: u32 = 0,
    key: [16]u8 = undefined,

    fn dashboard(self: *Session) *usage.Dashboard {
        return self.accounts.dashboards.getPtr(.gateway);
    }

    fn open(self: *Session, n: u32) !void {
        var connections: usage.Connections = .{};
        if (n > 0) {
            const name = std.mem.print(&self.key, "key-{d}", .{n}) catch unreachable;
            connections.built_in.set(.gateway, .{ .credential = .{ .scope = .api_key, .bearer = name, .team = null, .subject = name, .label = "API key" } });
        }
        try self.accounts.open(connections);
        self.signed = n;
    }

    fn inFlight(self: *Session) bool {
        const d = self.dashboard();
        d.mutex.lockUncancelable(self.lab.io);
        defer d.mutex.unlock(self.lab.io);
        return d.fetch_state.in_flight;
    }

    /// Waits until the fetch in flight, if any, waits in a gate or has ended.
    fn settle(self: *Session) void {
        while (self.inFlight() and !self.lab.entered.isSet()) self.pause();
        if (!self.inFlight()) self.ended();
    }

    fn pause(self: *Session) void {
        // The sleep fails only when the lab's task is canceled. The caller
        // then looks at the fetch again without the pause, and its loop still
        // ends when the fetch ends.
        self.lab.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    /// The fetch ended: the next request starts a new one.
    fn ended(self: *Session) void {
        const never: std.atomic.Value(bool) = .init(false);
        self.dashboard().waitForFetchUnless(&never);
        self.lab.job_active.store(false, .release);
        self.lab.report_open.store(false, .release);
        self.lab.entered.reset();
    }

    fn answerCredits(self: *Session, with: CreditsAnswer) !void {
        if (self.lab.waiting.load(.acquire) != .credits) return error.NoCreditsRequest;
        self.lab.credits_answer.store(with, .release);
        self.lab.entered.reset();
        self.lab.released.set(self.lab.io);
    }

    fn answerReport(self: *Session, with: ReportAnswer) !void {
        if (self.lab.waiting.load(.acquire) != .report) return error.NoReportRequest;
        self.lab.report_answer.store(with, .release);
        self.lab.report_open.store(true, .release);
        self.lab.entered.reset();
        self.lab.released.set(self.lab.io);
        while (self.inFlight()) self.pause();
    }

    fn report(self: *Session, out: *Io.Writer) !void {
        const d = self.dashboard();
        var snap = try d.snapshot(std.heap.page_allocator);
        defer snap.deinit();
        const failure: ?usage.Failure = blk: {
            d.mutex.lockUncancelable(self.lab.io);
            defer d.mutex.unlock(self.lab.io);
            break :blk d.failure;
        };
        try out.print("{{\"open\":{},\"signed\":{d},\"tp\":", .{ self.accounts.is_open, self.signed });
        if (snap.token_pass) |shown| {
            const at = @divExact(shown.at_ms - base_ms, tick_ms);
            if (shown.usage) |u| {
                const owner = std.fmt.parseInt(u32, u.granted orelse "0", 10) catch 0;
                try out.print("{{\"owner\":{d},\"at\":{d},\"pass\":true,\"window\":{},\"left\":{},\"fiveHour\":{}}}", .{
                    owner, at, u.window != null, !u.usedUp(), u.showsWindow(),
                });
            } else try out.print("{{\"at\":{d},\"pass\":false}}", .{at});
        } else try out.writeAll("null");
        try out.print(",\"rep\":\"{s}\",\"fetch\":[", .{if (failure) |f| switch (f) {
            .not_available => "not_available",
            .network => "network",
            else => @tagName(f),
        } else "clear"});
        if (self.inFlight()) {
            const cancelled = if (self.lab.job_cancel.load(.acquire)) |c| c.load(.acquire) else false;
            try out.print("{{\"n\":{d},\"at\":{d},\"cancelled\":{},\"rep\":\"pending\",\"cred\":\"{t}\"}}", .{
                self.lab.job_n.load(.acquire), self.lab.job_at.load(.acquire), cancelled, self.lab.job_cred.load(.acquire),
            });
        }
        try out.writeAll("]}\n");
        try out.flush();
    }
};

fn flag(word: ?[]const u8) !bool {
    const w = word orelse return error.MissingValue;
    return std.mem.eql(u8, w, "1");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.skip();
    const home = args.next() orelse return error.MissingHome;

    var lab: Lab = .{ .io = io };
    var session: Session = .{ .lab = &lab, .accounts = usage.Accounts.init(std.heap.page_allocator, lab.host(home)) };
    // A fetch still held waits for its answer, so the gate lets go before
    // the reader cancels and joins its fetch.
    defer session.accounts.deinit();
    defer {
        lab.report_open.store(true, .release);
        lab.released.set(io);
    }

    var in_buf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().reader(io, &in_buf);
    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const op = words.next() orelse continue;
        if (std.mem.eql(u8, op, "open")) {
            try session.open(try std.fmt.parseInt(u32, words.next().?, 10));
        } else if (std.mem.eql(u8, op, "close")) {
            session.accounts.close();
        } else if (std.mem.eql(u8, op, "manual")) {
            session.accounts.refresh();
        } else if (std.mem.eql(u8, op, "poll")) {
            session.accounts.tick();
        } else if (std.mem.eql(u8, op, "now")) {
            lab.now_tick.store(try std.fmt.parseInt(i64, words.next().?, 10), .release);
        } else if (std.mem.eql(u8, op, "truth")) {
            const n = try std.fmt.parseInt(usize, words.next().?, 10);
            if (n == 0 or n >= max_keys) return error.UnknownKey;
            lab.truth[n] = .{ .pass = try flag(words.next()), .window = try flag(words.next()), .left = try flag(words.next()) };
        } else if (std.mem.eql(u8, op, "credits")) {
            try session.answerCredits(std.meta.stringToEnum(CreditsAnswer, words.next().?) orelse return error.UnknownAnswer);
        } else if (std.mem.eql(u8, op, "report")) {
            try session.answerReport(std.meta.stringToEnum(ReportAnswer, words.next().?) orelse return error.UnknownAnswer);
        } else if (!std.mem.eql(u8, op, "observe")) return error.UnknownStep;
        session.settle();
        try session.report(&stdout.interface);
    }
}
