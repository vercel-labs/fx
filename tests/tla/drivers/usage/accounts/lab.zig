//! Runs the real connected-accounts reader (src/usage/accounts.zig) as one
//! process of tests/tla/usage/ConnectedAccounts.tla, for walk.ts.
//!
//!   lab <home>
//!
//! walk.ts copies this file into a scratch `src/` beside a copy of
//! src/usage/ and builds it there, because Zig imports only files under the
//! root file's folder. Two labs given the same home share one usage cache,
//! as two fx processes do.
//!
//! Each line on stdin is one step; each step prints one JSON line of what the
//! reader shows:
//!
//!   open <gw> <gk>   the host opens the reader with these sign-ins (0: none)
//!   close | manual | poll | observe
//!   now <tick>       the clock moves to model time <tick>
//!   complete <acct>  the account's fetch in flight answers
//!   fail <acct>      the account's fetch in flight fails
//!
//! The model's accounts map to providers: gw is AI Gateway with API key n,
//! gk is Grok with plan account n, and c1 is a configured connection. Each
//! report carries its sign-in in its numbers, so the walk can tell whose
//! report a row shows.
const std = @import("std");
const usage = @import("usage/usage.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Model tick 0 is 10:00 UTC on a mid-month day; one tick is longer than the
/// 60-second floor and shorter than the 15-minute timer, as in the model.
const base_ms: i64 = 20_740 * std.time.ms_per_day + 10 * std.time.ms_per_hour;
const tick_ms: i64 = 5 * std.time.ms_per_min;

const Acct = enum { gw, gk };

const Answer = enum(u8) { ok, fail };

/// One account's fake provider. A fetch waits in it until the walk answers.
const Gate = struct {
    /// Set while a fetch waits here: its sign-in, start tick and cancel.
    entered: Io.Event = .unset,
    /// Set once the walk answered, until the reader took the answer.
    released: Io.Event = .unset,
    answer: std.atomic.Value(Answer) = .init(.ok),
    n: std.atomic.Value(u32) = .init(0),
    at: std.atomic.Value(i64) = .init(0),
    cancel: std.atomic.Value(?*std.atomic.Value(bool)) = .init(null),
};

const Lab = struct {
    io: Io,
    now_tick: std.atomic.Value(i64) = .init(0),
    gates: std.EnumArray(Acct, Gate) = .initFill(.{}),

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

    fn fetch(ctx: ?*anyopaque, alloc: Allocator, request: usage.Request, cancel: *std.atomic.Value(bool)) usage.FetchError!usage.Response {
        const self: *Lab = @ptrCast(@alignCast(ctx.?));
        const acct: Acct = if (request.service == .grok) .gk else .gw;
        const n = signInOf(request);
        const gate = self.gates.getPtr(acct);
        if (!gate.released.isSet()) {
            gate.n.store(n, .release);
            gate.at.store(self.now_tick.load(.acquire), .release);
            gate.cancel.store(cancel, .release);
            gate.entered.set(self.io);
            gate.released.waitUncancelable(self.io);
        }
        if (cancel.load(.acquire)) return error.Cancelled;
        if (gate.answer.load(.acquire) == .fail) return error.Unavailable;
        return .{ .status = 200, .body = try bodyFor(alloc, request, n) };
    }
};

/// The sign-in number a request sends: the n of `key-n` or `acct-n`.
fn signInOf(request: usage.Request) u32 {
    const id = request.account_id orelse request.bearer;
    const dash = std.mem.findScalarLast(u8, id, '-') orelse return 0;
    return std.fmt.parseInt(u32, id[dash + 1 ..], 10) catch 0;
}

/// AI Gateway's spend is n dollars and Grok's used share 10n percent, so a
/// row's numbers name the sign-in they came from.
fn bodyFor(alloc: Allocator, request: usage.Request, n: u32) Allocator.Error![]u8 {
    return switch (request.service) {
        .grok => if (std.mem.eql(u8, request.path, usage.grok.settings_path))
            alloc.dupe(u8, "{\"subscription_tier_display\":\"SuperGrok\",\"on_demand_enabled\":false}")
        else
            alloc.print("{{\"config\":{{\"creditUsagePercent\":{d},\"currentPeriod\":{{\"type\":\"USAGE_PERIOD_TYPE_WEEKLY\",\"end\":\"2026-10-30T00:00:00Z\"}},\"productUsage\":[]}}}}", .{10 * n}),
        else => if (std.mem.find(u8, request.path, "start_date=") != null and isToday(request.path))
            alloc.print("{{\"results\":[{{\"model\":\"m\",\"request_count\":1,\"total_cost\":{d}}}]}}", .{n})
        else
            alloc.dupe(u8, "{\"results\":[]}"),
    };
}

fn isToday(path: []const u8) bool {
    const start = std.mem.find(u8, path, "start_date=") orelse return false;
    const end = std.mem.find(u8, path, "end_date=") orelse return false;
    return std.mem.eql(u8, path[start + 11 .. start + 21], path[end + 9 .. end + 19]);
}

const Session = struct {
    lab: *Lab,
    accounts: usage.Accounts,
    keys: [2][16]u8 = undefined,

    fn credential(self: *Session, acct: Acct, n: u32) usage.SignIn {
        if (n == 0) return .not_connected;
        const name = std.mem.print(&self.keys[@backingInt(acct)], "{s}-{d}", .{ if (acct == .gw) "key" else "acct", n }) catch unreachable;
        return .{ .credential = switch (acct) {
            .gw => .{ .scope = .api_key, .bearer = name, .team = null, .subject = name, .label = "API key" },
            .gk => .{ .scope = .grok, .bearer = "grok-token", .team = null, .subject = name, .account_id = name, .label = "grok (xAI)" },
        } };
    }

    fn open(self: *Session, gw: u32, gk: u32) !void {
        var connections: usage.Connections = .{ .configured = &.{"c1"} };
        connections.built_in.set(.gateway, self.credential(.gw, gw));
        connections.built_in.set(.grok, self.credential(.gk, gk));
        try self.accounts.open(connections);
    }

    fn providerOf(acct: Acct) usage.Provider {
        return if (acct == .gw) .gateway else .grok;
    }

    /// Lets the account's fetch answer and waits until the reader took it.
    fn answer(self: *Session, acct: Acct, with: Answer) void {
        const gate = self.lab.gates.getPtr(acct);
        gate.answer.store(with, .release);
        gate.entered.reset();
        gate.released.set(self.lab.io);
        const never: std.atomic.Value(bool) = .init(false);
        self.accounts.dashboards.getPtr(providerOf(acct)).waitForFetchUnless(&never);
        gate.released.reset();
    }

    /// Waits until every fetch the reader started waits in its gate, so the
    /// step's result does not race the fetch threads.
    fn settle(self: *Session) Allocator.Error!void {
        var overview = try self.accounts.snapshot(std.heap.page_allocator);
        defer overview.deinit();
        for (overview.rows) |row| {
            const provider = switch (row.account) {
                .built_in => |p| p,
                .configured => continue,
            };
            if (row.status != .fetching) continue;
            self.lab.gates.getPtr(if (provider == .gateway) .gw else .gk).entered.waitUncancelable(self.lab.io);
        }
    }

    fn report(self: *Session, out: *Io.Writer) !void {
        var overview = try self.accounts.snapshot(std.heap.page_allocator);
        defer overview.deinit();
        try out.print("{{\"open\":{},\"rows\":{{", .{self.accounts.is_open});
        var first = true;
        for (overview.rows) |row| {
            if (!first) try out.writeAll(",");
            first = false;
            switch (row.account) {
                .configured => |name| try out.print("\"{s}\":{{\"status\":\"{t}\"}}", .{ name, std.meta.activeTag(row.status) }),
                .built_in => |provider| {
                    const acct: Acct = if (provider == .gateway) .gw else .gk;
                    try out.print("\"{t}\":{{\"status\":\"{t}\",\"stamp\":", .{ acct, std.meta.activeTag(row.status) });
                    if (row.fetched_at_ms) |ms| {
                        try out.print("{{\"at\":{d},\"owner\":{d}}}", .{ @divExact(ms - base_ms, tick_ms), ownerOf(provider, &row.report.?) });
                    } else try out.writeAll("null");
                    try out.writeAll("}");
                },
            }
        }
        try out.writeAll("},\"fetch\":{");
        for (std.enums.values(Acct), 0..) |acct, i| {
            if (i > 0) try out.writeAll(",");
            const gate = self.lab.gates.getPtr(acct);
            if (gate.entered.isSet()) {
                const cancelled = if (gate.cancel.load(.acquire)) |c| c.load(.acquire) else false;
                try out.print("\"{t}\":[{{\"n\":{d},\"at\":{d},\"cancelled\":{}}}]", .{ acct, gate.n.load(.acquire), gate.at.load(.acquire), cancelled });
            } else try out.print("\"{t}\":[]", .{acct});
        }
        try out.writeAll("}}\n");
        try out.flush();
    }
};

fn ownerOf(provider: usage.Provider, snapshot: *const usage.Snapshot) i64 {
    return switch (provider) {
        .grok => if (snapshot.grok_usage) |g| @intFromFloat(@round((g.used_percent orelse 0) / 10)) else 0,
        else => @intFromFloat(@round(snapshot.of(.today).totals.total_cost)),
    };
}

fn acctOf(word: []const u8) !Acct {
    return std.meta.stringToEnum(Acct, word) orelse error.UnknownAccount;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.skip();
    const home = args.next() orelse return error.MissingHome;

    var lab: Lab = .{ .io = io };
    var session: Session = .{ .lab = &lab, .accounts = usage.Accounts.init(std.heap.page_allocator, lab.host(home)) };
    // A fetch still held waits for its answer, so every gate lets go before
    // the reader cancels and joins its fetches.
    defer session.accounts.deinit();
    defer for (&lab.gates.values) |*gate| gate.released.set(io);

    var in_buf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().reader(io, &in_buf);
    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const op = words.next() orelse continue;
        if (std.mem.eql(u8, op, "open")) {
            const gw = try std.fmt.parseInt(u32, words.next().?, 10);
            const gk = try std.fmt.parseInt(u32, words.next().?, 10);
            try session.open(gw, gk);
        } else if (std.mem.eql(u8, op, "close")) {
            session.accounts.close();
        } else if (std.mem.eql(u8, op, "manual")) {
            session.accounts.refresh();
        } else if (std.mem.eql(u8, op, "poll")) {
            session.accounts.tick();
        } else if (std.mem.eql(u8, op, "now")) {
            lab.now_tick.store(try std.fmt.parseInt(i64, words.next().?, 10), .release);
        } else if (std.mem.eql(u8, op, "complete")) {
            session.answer(try acctOf(words.next().?), .ok);
        } else if (std.mem.eql(u8, op, "fail")) {
            session.answer(try acctOf(words.next().?), .fail);
        } else if (!std.mem.eql(u8, op, "observe")) return error.UnknownStep;
        try session.settle();
        try session.report(&stdout.interface);
    }
}
