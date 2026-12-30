//! The isolated run's own rules (spec I1 to I2): the host key and the sandbox names, the profile's
//! network arguments, the sweep of this host's leftovers, and the `runs/` retention. The create,
//! push, exec and bring-back are in `sandbox.zig`, `sync.zig`, `exec.zig` and `bring_back.zig`, and
//! `runner_main.zig` runs them in order. Outside code imports `vercel.zig`, not this file.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const cli_flags = @import("../../cli/cli_flags.zig");
const flags = @import("../flags.zig");
const command_specs = @import("../../slash_commands/command_specs.zig");
const io_mod = @import("../../shared/io.zig");
const api = @import("api.zig");
const reply = @import("reply.zig");
const sandbox = @import("sandbox.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const transport = @import("transport.zig");
const credentials = @import("credentials.zig");
const test_server = @import("test_server.zig");

const Allocator = std.mem.Allocator;

/// The leading hex digits of the host key (I1).
const host_key_bytes: usize = 8;
/// The random bytes that end a sandbox name, as twelve hex digits (I2).
const name_random_bytes: usize = 6;
/// A leftover sandbox older than this is deleted by the sweep (I1).
const sweep_age_ms: i64 = 60 * 60 * 1000;
/// The most sandbox names the sweep reads in one run (I1).
const sweep_list_limit: usize = 200;
/// The newest `runs/` folders kept (I1).
const kept_runs: usize = 20;
/// The folder under the state folder that holds each isolated run's files (I3).
pub const runs_dir = "runs";
const max_name_bytes: usize = 256;

/// The network policy of an isolated sandbox (I2).
const Network = union(enum) {
    deny_all,
    allow_all,
    custom: []const []const u8,
};

pub const Parsed = union(enum) {
    policy: Network,
    /// The first word fx does not understand, as the user wrote it (N27).
    unknown_argument: []const u8,
};

/// The options of a profile's network arguments (I2), read through `cli_flags`.
const network_options = command_specs.packOptions(&.{
    .{ .flag = "--network <mode>", .description = "deny-all, the default, or allow-all" },
    .{ .flag = "--allow-domain <domain>", .description = "a domain the sandbox may reach; repeat for each" },
});

const NetworkFlag = enum { network, allow_domain };

const network_ids = cli_flags.idTable(NetworkFlag, network_options);

/// I2: the network arguments of a profile. Nothing given means deny-all. `--allow-domain` may repeat,
/// and it does not mix with `--network`. A word that is not one of these is the unknown argument
/// (N27), reported as the user wrote it.
pub fn parseNetwork(arena: Allocator, args: []const []const u8) Allocator.Error!Parsed {
    const words = try flags.sentinelWords(arena, args);
    var parser = cli_flags.Parser.init(network_options, words);
    var mode: ?Network = null;
    var domains: std.ArrayList([]const u8) = .empty;
    while (true) {
        const before = parser.index;
        const item = parser.next() catch return .{ .unknown_argument = args[parser.index - 1] };
        const found = item orelse break;
        switch (found) {
            .positional => |word| {
                if (parser.options_ended) return .{ .unknown_argument = "--" };
                return .{ .unknown_argument = word };
            },
            .option => |match| {
                const flag = network_ids[match.index].?;
                const name = cli_flags.flagName(network_options.flag(match.index));
                // `--flag=value` is not the form the profile takes, so the whole word is unknown.
                if (parser.index - before == 1) return .{ .unknown_argument = args[before] };
                const text = match.value.?;
                switch (flag) {
                    .network => {
                        if (mode != null or domains.items.len > 0) return .{ .unknown_argument = name };
                        mode = if (std.mem.eql(u8, text, "deny-all"))
                            Network.deny_all
                        else if (std.mem.eql(u8, text, "allow-all"))
                            Network.allow_all
                        else
                            return .{ .unknown_argument = text };
                    },
                    .allow_domain => {
                        if (mode != null or text.len == 0) return .{ .unknown_argument = name };
                        try domains.append(arena, text);
                    },
                }
            },
        }
    }
    if (parser.options_ended) return .{ .unknown_argument = "--" };
    if (domains.items.len > 0) return .{ .policy = .{ .custom = domains.items } };
    return .{ .policy = mode orelse .deny_all };
}

/// The `networkPolicy` body of the create call (I2).
pub fn body(network: Network) sandbox.NetworkBody {
    return switch (network) {
        .deny_all => .{ .mode = "deny-all" },
        .allow_all => .{ .mode = "allow-all" },
        .custom => |domains| .{ .mode = "custom", .allowedDomains = domains },
    };
}

/// I1: the host key, the first eight hex digits of SHA-256 over `{user_id}\n{hostname}`.
pub fn hostKey(arena: Allocator, user_id: []const u8, hostname: []const u8) Allocator.Error![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(user_id);
    hasher.update("\n");
    hasher.update(hostname);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return arena.dupe(u8, hex[0..host_key_bytes]);
}

/// The prefix every isolated sandbox of this host shares, `fx-iso-{host_key}-` (I1).
pub fn namePrefix(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    return fmt_rt.allocPrint(arena, "fx-iso-{s}-", .{key});
}

/// A new isolated sandbox name, `fx-iso-{host_key}-{12 hex}` (I2).
pub fn newSandboxName(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    var bytes: [name_random_bytes]u8 = undefined;
    io_mod.getIo().random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return fmt_rt.allocPrint(arena, "fx-iso-{s}-{s}", .{ key, hex[0..] });
}

pub const Listed = struct {
    name: []const u8,
    /// When the sandbox was created, in milliseconds since the epoch.
    created_ms: i64,
    /// The sandbox's status (`running` while it is live), or null when the reply omits it.
    status: ?[]const u8,
};

pub const ListPage = struct {
    items: []const Listed,
    /// The `pagination.next` cursor of the page, or null on the last page.
    next: ?[]const u8,
};

/// I1: one list reply, its sandboxes with their names and creation times, and the next cursor.
/// The page is on `arena`.
fn parseListPage(arena: Allocator, bytes: []const u8) reply.ParseError!ListPage {
    return reply.parseWiped(ListPage, arena, bytes, listPageOf);
}

fn listPageOf(scratch: Allocator, bytes: []const u8) reply.ParseError!ListPage {
    const object = try reply.objectOf(try reply.parseRoot(scratch, bytes));
    const array = switch (object.get("sandboxes") orelse return error.BadReply) {
        .array => |items| items,
        else => return error.BadReply,
    };
    var items: std.ArrayList(Listed) = .empty;
    for (array.items) |value| {
        const entry = try reply.objectOf(value);
        const name = try reply.requiredText(scratch, entry.get("name"), max_name_bytes);
        const created_ms = switch (entry.get("createdAt") orelse return error.BadReply) {
            .integer => |ms| ms,
            else => return error.BadReply,
        };
        const status: ?[]const u8 = switch (entry.get("status") orelse .null) {
            .null => null,
            else => try reply.requiredText(scratch, entry.get("status"), max_name_bytes),
        };
        try items.append(scratch, .{ .name = name, .created_ms = created_ms, .status = status });
    }
    return .{ .items = items.items, .next = try cursorOf(scratch, object.get("pagination")) };
}

/// The `next` cursor of a page, at most `api.max_cursor_bytes` (RULES D8). An empty string is no cursor: a
/// page that names no next page ends the list.
fn cursorOf(scratch: Allocator, pagination: ?std.json.Value) reply.ParseError!?[]const u8 {
    const object = try reply.objectOf(pagination orelse return null);
    const next = object.get("next") orelse return null;
    return switch (next) {
        .null => null,
        .integer => |number| try fmt_rt.allocPrint(scratch, "{d}", .{number}),
        .string => |text| if (text.len == 0) null else try reply.requiredText(scratch, next, api.max_cursor_bytes),
        else => return error.BadReply,
    };
}

/// I1: a leftover is swept only when its name has this host's prefix, its status is known and is not
/// `running`, and it was created more than an hour before `now_ms`. A sandbox that is still live is
/// never swept, even when it is old: a run whose runner died stops at its own timeout. The reply
/// names `created_ms`, so its age is held at the ends of i64 rather than overflowing (RULES S6).
fn shouldDelete(item: Listed, prefix: []const u8, now_ms: i64) bool {
    const status = item.status orelse return false;
    return std.mem.startsWith(u8, item.name, prefix) and
        !std.mem.eql(u8, status, "running") and
        now_ms -| item.created_ms > sweep_age_ms;
}

/// I1: deletes this host's leftover isolated sandboxes, reading at most `sweep_list_limit` entries. A
/// failed list or delete is not an error, and the run goes on.
pub fn sweep(arena: Allocator, ctx: *sandbox.Context, prefix: []const u8, now_ms: i64) void {
    var cursor: ?[]const u8 = null;
    var seen: usize = 0;
    while (seen < sweep_list_limit) {
        const response = sandbox.listIsolatedPage(ctx, prefix, cursor) catch |err| {
            debug_trace.logf("remote run", "event=sweep_skipped what=isolated reason=list_failed err={t}", .{err});
            return;
        };
        defer response.deinit(ctx.alloc);
        if (response.status != 200) {
            debug_trace.logf("remote run", "event=sweep_skipped what=isolated reason=list_refused status={d}", .{response.status});
            return;
        }
        const page = parseListPage(arena, response.body) catch |err| {
            debug_trace.logf("remote run", "event=sweep_skipped what=isolated reason=list_unreadable err={t}", .{err});
            return;
        };
        if (page.items.len == 0) return;
        for (page.items) |item| {
            if (seen >= sweep_list_limit) return;
            seen += 1;
            if (shouldDelete(item, prefix, now_ms)) sandbox.deleteSandboxNamed(ctx, item.name) catch |err| debug_trace.logf("remote run", "event=sweep_failed what=isolated_sandbox reason={t}", .{err});
        }
        cursor = page.next orelse return;
    }
}

test "a sweep that cannot list the sandboxes says so in the trace, and deletes nothing (I1)" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "sweep.log" });
    defer alloc.free(trace_path);
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    var server: test_server.Server = .{ .replies = &.{.{ .status = "500 Internal Server Error", .body = "{}" }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const origin = try std.mem.print(&buffer, "http://127.0.0.1:{d}", .{server.port()});
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx: sandbox.Context = .{
        .alloc = arena,
        .cancel = &cancel,
        .base = transport.resolveBaseUrl(origin),
        .token = .{ .value = "fx-test-token" },
        .trace = capture.trace(),
        .team_id = "team_1",
        .project_id = "prj_1",
        .name = "fx-test",
        .repo_root = "/w/repo",
        .state_dir = &state_dir,
    };

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "remote run");
    sweep(arena, &ctx, "fx-", 0);

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(text);
    try testing.expect(std.mem.find(u8, text, "event=sweep_skipped what=isolated reason=list_refused status=500") != null);
    try testing.expectEqual(@as(usize, 1), server.servedCount());
    try testing.expectEqualStrings("GET /v2/sandboxes?project=prj_1&sortBy=name&namePrefix=fx-&teamId=team_1 HTTP/1.1", server.line(0));
}

test "a sweep asks for the next page with cursor=, the field the sandbox list reads (I1)" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const page_one =
        \\{"pagination":{"count":1,"next":"c2"},"sandboxes":[{"name":"fx-a","createdAt":0,"status":"running"}]}
    ;
    const page_two =
        \\{"pagination":{"count":1,"next":null},"sandboxes":[{"name":"fx-b","createdAt":0,"status":"running"}]}
    ;
    var server: test_server.Server = .{ .replies = &.{ .{ .body = page_one }, .{ .body = page_two } } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const origin = try std.mem.print(&buffer, "http://127.0.0.1:{d}", .{server.port()});
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var ctx: sandbox.Context = .{
        .alloc = arena,
        .cancel = &cancel,
        .base = transport.resolveBaseUrl(origin),
        .token = .{ .value = "fx-test-token" },
        .trace = capture.trace(),
        .team_id = "team_1",
        .project_id = "prj_1",
        .name = "fx-test",
        .repo_root = "/w/repo",
        .state_dir = &state_dir,
    };

    sweep(arena, &ctx, "fx-", 0);

    try testing.expectEqual(@as(usize, 2), server.servedCount());
    try testing.expectEqualStrings("GET /v2/sandboxes?project=prj_1&sortBy=name&namePrefix=fx-&teamId=team_1 HTTP/1.1", server.line(0));
    try testing.expectEqualStrings("GET /v2/sandboxes?project=prj_1&sortBy=name&namePrefix=fx-&cursor=c2&teamId=team_1 HTTP/1.1", server.line(1));
}

const RunEntry = struct {
    name: []const u8,
    /// The folder's modification time, in milliseconds since the epoch.
    mtime_ms: i64,
};

/// I1: the `runs/` folders beyond the newest `kept_runs`, by folder mtime. It reorders `runs`, newest
/// first, and returns the old tail.
fn runsToDelete(runs: []RunEntry) []RunEntry {
    if (runs.len <= kept_runs) return runs[0..0];
    var index: usize = 1;
    while (index < runs.len) : (index += 1) {
        var at = index;
        while (at > 0 and runs[at - 1].mtime_ms < runs[at].mtime_ms) : (at -= 1) {
            std.mem.swap(RunEntry, &runs[at - 1], &runs[at]);
        }
    }
    return runs[kept_runs..];
}

/// I1: deletes the `runs/` folders beyond the newest `kept_runs`. A failure is not an error.
pub fn pruneRuns(arena: Allocator, state_dir: *io_mod.VerifiedDir) void {
    const io = io_mod.getIo();
    var runs = state_dir.dir.openDir(io, runs_dir, .{ .iterate = true }) catch return;
    defer runs.close(io);
    var found: std.ArrayList(RunEntry) = .empty;
    var entries = runs.iterate();
    while (entries.next(io) catch return) |entry| {
        if (entry.kind != .directory) continue;
        const stat = runs.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        const name = arena.dupe(u8, entry.name) catch return;
        const mtime_ms = io_mod.fileTimeMs(stat.mtime);
        found.append(arena, .{ .name = name, .mtime_ms = mtime_ms }) catch return;
    }
    // I1: a failed delete is not an error. The next run's sweep lists the folder again.
    for (runsToDelete(found.items)) |old| runs.deleteTree(io, old.name) catch {};
}

/// I3: `runs/{run_id}`, created when it is missing. An isolated run's bring-back writes there.
pub fn openRunFolder(arena: Allocator, state_dir: *io_mod.VerifiedDir, run_id: []const u8) !std.Io.Dir {
    const io = io_mod.getIo();
    const path = try arena.print("{s}/{s}", .{ runs_dir, run_id });
    try state_dir.dir.createDirPath(io, path);
    return state_dir.dir.openDir(io, path, .{ .iterate = true });
}

const testing = std.testing;

/// The list reply of the sweep (I1): one page, read as a JSON reply.
fn fuzzListPage(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try arena.alloc(u8, transport.max_response_bytes);
    const len = smith.slice(raw);
    const page = parseListPage(arena, raw[0..len]) catch |err| return switch (err) {
        error.BadReply => {},
        error.OutOfMemory => error.OutOfMemory,
    };
    for (page.items) |item| {
        try testing.expect(item.name.len > 0 and item.name.len <= max_name_bytes);
        if (item.status) |status| try testing.expect(status.len > 0 and status.len <= max_name_bytes);
        // The sweep judges each one; any creation time and clock reading gives an answer.
        for ([_]i64{ std.math.minInt(i64), 0, 1_792_257_545_742, std.math.maxInt(i64) }) |now_ms| {
            _ = shouldDelete(item, "fx-iso-", now_ms);
        }
    }
    if (page.next) |next| try testing.expect(next.len > 0 and next.len <= api.max_cursor_bytes);
}

test "a sandbox list page parses or is refused, and a parsed page has bounded names and a non-empty cursor, on fuzzed bytes" {
    try testing.fuzz({}, fuzzListPage, .{
        .corpus = &@import("fuzz_corpus").vercel_list_page.*,
    });
}

test "every saved input of the vercel_list_page fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").vercel_list_page, transport.max_response_bytes);
}

test "the profile's network arguments name one policy, and the first unknown word is named (I2)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none: []const []const u8 = &.{};
    try testing.expectEqual(Network.deny_all, (try parseNetwork(arena, none)).policy);
    try testing.expectEqual(Network.deny_all, (try parseNetwork(arena, &.{ "--network", "deny-all" })).policy);
    try testing.expectEqual(Network.allow_all, (try parseNetwork(arena, &.{ "--network", "allow-all" })).policy);
    const custom = (try parseNetwork(arena, &.{ "--allow-domain", "a.example", "--allow-domain", "b.example" })).policy;
    try testing.expectEqual(@as(usize, 2), custom.custom.len);
    try testing.expectEqualStrings("b.example", custom.custom[1]);
    try testing.expectEqualStrings("--network", (try parseNetwork(arena, &.{"--network"})).unknown_argument);
    try testing.expectEqualStrings("open", (try parseNetwork(arena, &.{ "--network", "open" })).unknown_argument);
    try testing.expectEqualStrings("--allow-domain", (try parseNetwork(arena, &.{ "--network", "allow-all", "--allow-domain", "x" })).unknown_argument);
    try testing.expectEqualStrings("--bogus", (try parseNetwork(arena, &.{"--bogus"})).unknown_argument);
}

test "the network body names the mode and the domains (I2)" {
    try testing.expectEqualStrings("deny-all", body(.deny_all).mode);
    const domains = [_][]const u8{"a.example"};
    const custom = body(.{ .custom = &domains });
    try testing.expectEqualStrings("custom", custom.mode);
    try testing.expectEqualStrings("a.example", custom.allowedDomains.?[0]);
}

test "the host key is the first eight hex digits of SHA-256 over the user id, a newline and the host name (I1)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("bd06835f", try hostKey(arena, "usr_fake", "example-host"));
    try testing.expectEqualStrings("fx-iso-bd06835f-", try namePrefix(arena, "bd06835f"));
    const name = try newSandboxName(arena, "bd06835f");
    try testing.expectEqual(@as(usize, "fx-iso-bd06835f-".len + 12), name.len);
    try testing.expect(std.mem.startsWith(u8, name, "fx-iso-bd06835f-"));
}

test "a list page reads its sandboxes, statuses and next cursor, and only this host's stopped sandboxes older than an hour go (I1)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = try parseListPage(arena, "{\"pagination\":{\"count\":4,\"next\":5},\"sandboxes\":[" ++
        "{\"name\":\"fx-iso-bd06835f-old\",\"createdAt\":1000,\"status\":\"stopped\"}," ++
        "{\"name\":\"fx-iso-bd06835f-live\",\"createdAt\":1000,\"status\":\"running\"}," ++
        "{\"name\":\"fx-iso-bd06835f-new\",\"createdAt\":9000,\"status\":\"stopped\"}," ++
        "{\"name\":\"fx-iso-bd06835f-nostatus\",\"createdAt\":1000}]}");
    try testing.expectEqual(@as(usize, 4), page.items.len);
    try testing.expectEqualStrings("5", page.next.?);
    try testing.expect(page.items[3].status == null);
    const now: i64 = 1000 + sweep_age_ms + 1;
    const prefix = "fx-iso-bd06835f-";
    try testing.expect(shouldDelete(page.items[0], prefix, now));
    try testing.expect(!shouldDelete(page.items[1], prefix, now));
    try testing.expect(!shouldDelete(page.items[2], prefix, now));
    try testing.expect(!shouldDelete(page.items[3], prefix, now));
    try testing.expect(!shouldDelete(.{ .name = "fx-iso-other-x", .created_ms = 1000, .status = "stopped" }, prefix, now));
    try testing.expect(!shouldDelete(.{ .name = "fx-iso-bd06835f-edge", .created_ms = now - sweep_age_ms, .status = "stopped" }, prefix, now));
    const last = try parseListPage(arena, "{\"sandboxes\":[]}");
    try testing.expectEqual(@as(?[]const u8, null), last.next);
}

test "a sandbox created at either end of i64 is judged by its age without an overflow: the far past is old, the far future is new (I1)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = try parseListPage(arena, "{\"sandboxes\":[" ++
        "{\"name\":\"fx-iso-bd06835f-past\",\"createdAt\":-9223372036854775808,\"status\":\"stopped\"}," ++
        "{\"name\":\"fx-iso-bd06835f-future\",\"createdAt\":9223372036854775807,\"status\":\"stopped\"}]}");
    try testing.expectEqual(std.math.minInt(i64), page.items[0].created_ms);
    try testing.expectEqual(std.math.maxInt(i64), page.items[1].created_ms);
    const prefix = "fx-iso-bd06835f-";
    for ([_]i64{ 1_792_257_545_742, 0, std.math.maxInt(i64) }) |now| {
        try testing.expect(shouldDelete(page.items[0], prefix, now));
    }
    for ([_]i64{ 1_792_257_545_742, 0, -2, std.math.minInt(i64) }) |now| {
        try testing.expect(!shouldDelete(page.items[1], prefix, now));
    }
}

test "the newest twenty runs are kept, and the older ones are returned for deletion (I1)" {
    var runs: [22]RunEntry = undefined;
    for (&runs, 0..) |*run, index| run.* = .{ .name = "run", .mtime_ms = @intCast(index) };
    const old = runsToDelete(&runs);
    try testing.expectEqual(@as(usize, 2), old.len);
    try testing.expectEqual(@as(i64, 1), old[0].mtime_ms);
    try testing.expectEqual(@as(i64, 0), old[1].mtime_ms);
    var few: [3]RunEntry = .{ .{ .name = "a", .mtime_ms = 1 }, .{ .name = "b", .mtime_ms = 2 }, .{ .name = "c", .mtime_ms = 3 } };
    try testing.expectEqual(@as(usize, 0), runsToDelete(&few).len);
}

test "a run folder with a time far in the future is kept as the newest, and one far in the past goes first (I1)" {
    const testing_tmpfs = @import("../../shared/testing_tmpfs.zig");
    const io = testing.io;
    var home = try testing_tmpfs.TmpfsDir.make(testing.allocator, io, "fx-runs-mtime");
    defer home.deinit(testing.allocator, io);
    try home.dir.createDirPath(io, runs_dir);
    var names: [kept_runs + 2][16]u8 = undefined;
    for (&names, 0..) |*name, index| {
        const path = try std.mem.print(name, runs_dir ++ "/run-{d:0>2}", .{index});
        try home.dir.createDirPath(io, path);
        const ns: i96 = switch (index) {
            0 => testing_tmpfs.far_future_ns,
            1 => testing_tmpfs.far_past_ns,
            else => (1_800_000_000 + @as(i96, @intCast(index))) * std.time.ns_per_s,
        };
        try home.setTimes(io, path, ns);
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var state_dir = io_mod.VerifiedDir{ .dir = home.dir };
    pruneRuns(arena_state.allocator(), &state_dir);

    const gone = [_][]const u8{ runs_dir ++ "/run-01", runs_dir ++ "/run-02" };
    for (gone) |path| try testing.expectError(error.FileNotFound, home.dir.statFile(io, path, .{}));
    try testing.expectEqual(std.Io.File.Kind.directory, (try home.dir.statFile(io, runs_dir ++ "/run-00", .{})).kind);
    try testing.expectEqual(std.Io.File.Kind.directory, (try home.dir.statFile(io, runs_dir ++ "/run-03", .{})).kind);
}

// --- Wiped reply parses (RULES S3) ------------------------------------------------
// The token below is JSON-escaped, so the reply's bytes never hold it: only the parse that
// decodes it does. These pin that the parse is wiped, in ReleaseFast, where a free does not
// overwrite a block.

const escaped_token = "\\u0066" ++ transport.test_token[1..];
const quoted_escaped = "invalid token " ++ escaped_token;

test "a list page that quotes the token leaves no decoded copy in the arena (I1, RULES S3)" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const page = "{\"pagination\":{\"count\":1,\"next\":null,\"note\":\"" ++ quoted_escaped ++ "\"},\"sandboxes\":[" ++
        "{\"name\":\"fx-a\",\"createdAt\":0,\"status\":\"running\",\"note\":\"" ++ quoted_escaped ++ "\"}]}";
    var server: test_server.Server = .{ .replies = &.{.{ .body = page }} };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const origin = try std.mem.print(&buffer, "http://127.0.0.1:{d}", .{server.port()});
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const arena = arena_state.allocator();
    var ctx: sandbox.Context = .{
        .alloc = arena,
        .cancel = &cancel,
        .base = transport.resolveBaseUrl(origin),
        .token = .{ .value = "vca_iso_fake" },
        .trace = capture.trace(),
        .team_id = "team_1",
        .project_id = "prj_1",
        .name = "fx-test",
        .repo_root = "/w/repo",
        .state_dir = &state_dir,
    };
    sweep(arena, &ctx, "fx-", 0);
    arena_state.deinit();

    server.close();
    try testing.expectEqual(@as(usize, 1), server.servedCount());
    try scan.expectWiped();
}

test "a list page or a list refusal that quotes the token plain leaves no copy in the arena (I1, RULES S3)" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var state_dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer state_dir.close();

    const quoted_plain = "invalid token " ++ transport.test_token;
    const page = "{\"pagination\":{\"count\":1,\"next\":null,\"note\":\"" ++ quoted_plain ++ "\"},\"sandboxes\":[" ++
        "{\"name\":\"fx-a\",\"createdAt\":0,\"status\":\"running\",\"note\":\"" ++ quoted_plain ++ "\"}]}";
    var server: test_server.Server = .{ .replies = &.{
        .{ .body = page },
        .{ .status = "403 Forbidden", .body = "{\"error\":{\"code\":\"forbidden\",\"message\":\"" ++ quoted_plain ++ "\"}}" },
    } };
    try server.listen();
    try server.start();
    defer server.close();
    var buffer: [64]u8 = undefined;
    const origin = try std.mem.print(&buffer, "http://127.0.0.1:{d}", .{server.port()});
    var cancel = std.atomic.Value(bool).init(false);
    var capture: credentials.CaptureTrace = .{};
    var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
    var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
    const arena = arena_state.allocator();
    var ctx: sandbox.Context = .{
        .alloc = arena,
        .cancel = &cancel,
        .base = transport.resolveBaseUrl(origin),
        .token = .{ .value = "vca_iso_fake" },
        .trace = capture.trace(),
        .team_id = "team_1",
        .project_id = "prj_1",
        .name = "fx-test",
        .repo_root = "/w/repo",
        .state_dir = &state_dir,
    };
    sweep(arena, &ctx, "fx-", 0);
    sweep(arena, &ctx, "fx-", 0);
    arena_state.deinit();

    server.close();
    try testing.expectEqual(@as(usize, 2), server.servedCount());
    try scan.expectWiped();
}

test "a list page refused for a later field leaves no copy of an earlier name or status in the arena (I1, RULES S3)" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    inline for (.{ transport.test_token, escaped_token }) |token| {
        const entry = "{\"name\":\"invalid token " ++ token ++ "\",\"createdAt\":1,\"status\":\"invalid token " ++ token ++ "\"}";
        const pages = [_][]const u8{
            "{\"sandboxes\":[{\"name\":\"invalid token " ++ token ++ "\",\"createdAt\":\"1\"}]}",
            "{\"sandboxes\":[{\"name\":\"fx-a\",\"createdAt\":1,\"status\":\"invalid token " ++ token ++ "\",\"note\":1},{\"name\":\"fx-b\"}]}",
            "{\"sandboxes\":[" ++ entry ++ ",{\"name\":\"fx-b\",\"createdAt\":1,\"status\":7}]}",
            "{\"sandboxes\":[" ++ entry ++ "],\"pagination\":{\"next\":true}}",
            "{\"sandboxes\":[" ++ entry ++ "],\"pagination\":\"next\"}",
        };
        for (pages) |page| {
            var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
            var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
            const parsed = parseListPage(arena_state.allocator(), page);
            const refused = if (parsed) |_| false else |err| err == error.BadReply;
            arena_state.deinit();

            try scan.expectWiped();
            try testing.expect(refused);
        }
    }
}

test "a list page's string cursor is at most max_cursor_bytes, and a longer one is refused and leaves no copy in the arena (I1, RULES D8, RULES S3)" {
    const testing_allocator = @import("../../shared/testing_allocator.zig");
    const filler: [api.max_cursor_bytes]u8 = @splat('x');
    inline for (.{ transport.test_token, escaped_token }) |token| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = transport.test_token };
        var arena_state = std.heap.ArenaAllocator.init(scan.allocator());
        const parsed = parseListPage(arena_state.allocator(), "{\"sandboxes\":[],\"pagination\":{\"next\":\"invalid token " ++ token ++ filler ++ "\"}}");
        const refused = if (parsed) |_| false else |err| err == error.BadReply;
        arena_state.deinit();

        try scan.expectWiped();
        try testing.expect(refused);
    }

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const longest = try parseListPage(arena_state.allocator(), "{\"sandboxes\":[],\"pagination\":{\"next\":\"" ++ filler ++ "\"}}");
    try testing.expectEqualStrings(&filler, longest.next orelse return error.TestUnexpectedResult);
}

test "every field a list page gives stays readable after its parse is wiped (I1, RULES S3)" {
    // Each value is JSON-escaped, so the parse decodes it into its own memory: a result that
    // still pointed there would read as wiped bytes.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = try parseListPage(arena, "{\"pagination\":{\"next\":\"c\\u0032\"},\"sandboxes\":[" ++
        "{\"name\":\"fx-\\u0061\",\"createdAt\":7,\"status\":\"st\\u006fpped\"}]}");

    try testing.expectEqual(@as(usize, 1), page.items.len);
    try testing.expectEqualStrings("fx-a", page.items[0].name);
    try testing.expectEqual(@as(i64, 7), page.items[0].created_ms);
    try testing.expectEqualStrings("stopped", page.items[0].status orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("c2", page.next orelse return error.TestUnexpectedResult);
}
