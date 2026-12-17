//! Intercom discovery in the terminal app: while `experimental.intercom` is
//! on, each chat this process has open, the first instance and every other
//! one, is offered in the profile's contacts folder, so another fx of the
//! same profile on this computer finds it before it holds a turn
//! (`src/core/intercom/intercom.zig`).
//!
//! `sync` runs on the main loop after the first frame, never before it
//! (`tests/tla/intercom/IntercomDiscovery.tla` PaintFirst). It brings the
//! records in line with what is open: a chat that closed, as `/new` or
//! `/resume` leave one, has its record withdrawn; a chat that opened has one
//! written; a rename, a mode change, or a turn's start or end rewrites it.
//! It touches the disk, or encodes a record, only when one of those changed.
//! A chat another process still offers, as right after it let the chat go,
//! is tried again once a second, and so is a record whose write failed;
//! each chat waits on its own, so one never holds up another. `withdrawAll`
//! removes every record at exit, before the sessions close.
//!
//! Nothing here saves a chat, starts a turn, or reads another process's
//! record; with Intercom off, nothing here runs at all.

const std = @import("std");
const intercom = @import("../intercom/intercom.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// How long a chat waits before it tries again to take a record that
/// another process holds, or after a write failed.
const retry_after_ms = 1000;

/// Owned by this runtime; `App.intercom` holds it.
pub const State = struct {
    /// `experimental.intercom`, read once at startup.
    enabled: bool = false,
    folder: Folder = .unopened,
    host_buf: [intercom.max_host_bytes]u8 = undefined,
    host_len: usize = 0,
    started_ms: i64 = 0,
    offers: std.ArrayList(Offered) = .empty,
    /// The open chats whose record could not be taken, each with its own
    /// time to try again, so one never holds up another.
    waiting: std.ArrayList(Waiting) = .empty,

    fn host(self: *const State) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

const Folder = union(enum) {
    unopened,
    open: std.Io.Dir,
    /// The folder could not be made or opened; nothing is offered this run.
    failed,
};

/// One chat this process offers, and what its record says.
const Offered = struct {
    offer: intercom.Offer,
    title: std.ArrayList(u8) = .empty,
    mode: []const u8,
    state: intercom.State,
    activity_ms: i64,
    record: RecordState = .behind,

    fn deinit(self: *Offered, alloc: Allocator, dir: std.Io.Dir) void {
        self.offer.withdraw(alloc, io_mod.getIo(), dir);
        self.title.deinit(alloc);
    }
};

/// Whether a chat's record on disk says what the fields of its `Offered` say.
const RecordState = union(enum) {
    current,
    /// They changed since; the next pass writes it.
    behind,
    /// A write failed; the first pass at or after this time writes it again.
    retry_at_ms: i64,

    fn due(self: RecordState, now: i64) bool {
        return switch (self) {
            .current => false,
            .behind => true,
            .retry_at_ms => |retry_at_ms| now >= retry_at_ms,
        };
    }
};

/// An open chat whose record another process held, or that could not be
/// taken, and when to try again.
const Waiting = struct {
    id_buf: [intercom.max_id_bytes]u8,
    id_len: usize,
    retry_at_ms: i64,

    fn chatId(self: *const Waiting) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

/// A chat as it is now on this process's screen.
const Chat = struct {
    id: []const u8,
    title: []const u8,
    mode: []const u8,
    state: intercom.State,
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const AgentsRuntime = app_agents_runtime.Runtime(App);
        const SessionRuntime = app_session_runtime.Runtime(App);

        /// One main loop pass. See the file comment.
        pub fn sync(app: *App) void {
            const state = &app.intercom;
            if (!state.enabled) return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            const dir = folder(app) orelse return;
            var chats_buf: [max_chats]Chat = undefined;
            const launch: Launch = .{ .folder = app.workspace_root, .pid = processId(), .started_ms = state.started_ms, .host = state.host() };
            syncChats(state, app.alloc, dir, openChats(app, &chats_buf), launch, io_mod.milliTimestamp());
        }

        /// Removes every record this process wrote. At exit, before the
        /// sessions close, so no record outlives its chat's writer lock.
        pub fn withdrawAll(app: *App) void {
            withdrawEvery(&app.intercom, app.alloc);
        }

        /// The open chats: the first instance while it is open, and every
        /// other instance, never a subagent. A chat whose id no record can
        /// name is left out.
        fn openChats(app: *App, buf: *[max_chats]Chat) []const Chat {
            var count: usize = 0;
            if (AgentsRuntime.firstOpen(app)) addChat(app, buf, &count, &app.main_agent, null);
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                addChat(app, buf, &count, &child.agent, child);
            }
            return buf[0..count];
        }

        fn addChat(app: *App, buf: *[max_chats]Chat, count: *usize, agent: anytype, child: anytype) void {
            if (count.* == buf.len) return;
            const id = SessionRuntime.activeSessionId(agent) orelse return;
            if (!intercom.validId(id)) return;
            const mode: types.PermissionMode = agent.permission_mode orelse .ask;
            buf[count.*] = .{
                .id = id,
                .title = SessionRuntime.cachedSessionTitle(agent) orelse "",
                .mode = mode.label(),
                .state = if (AgentsRuntime.instanceBusy(app, child)) .working else .idle,
            };
            count.* += 1;
        }

        fn folder(app: *App) ?std.Io.Dir {
            const state = &app.intercom;
            switch (state.folder) {
                .open => |dir| return dir,
                .failed => return null,
                .unopened => {},
            }
            state.folder = .failed;
            const dir = openFolder(app.alloc) catch |err| {
                debug_trace.logf("intercom", "event=folder_failed err={s}", .{@errorName(err)});
                return null;
            };
            state.host_len = intercom.hostName(&state.host_buf).len;
            state.started_ms = io_mod.milliTimestamp();
            state.folder = .{ .open = dir };
            return dir;
        }
    };
}

/// The most chats one process offers. A host runs a handful of instances;
/// past this, the rest are not offered.
const max_chats = 64;

/// Removes every record `state` wrote and closes its folder; nothing is
/// offered after it.
fn withdrawEvery(state: *State, alloc: Allocator) void {
    state.waiting.clearAndFree(alloc);
    const dir = switch (state.folder) {
        .open => |dir| dir,
        .unopened, .failed => return,
    };
    for (state.offers.items) |*offered| {
        debug_trace.logf("intercom", "event=withdrawn session={s} by=exit", .{offered.offer.chatId()});
        offered.deinit(alloc, dir);
    }
    state.offers.clearAndFree(alloc);
    dir.close(io_mod.getIo());
    state.folder = .failed;
}

/// Opens `dir` as `state`'s folder and offers chat `id` in it, as a pass
/// does, for tests of the teardown of the app that holds `state`.
pub fn offerForTest(state: *State, alloc: Allocator, dir: std.Io.Dir, id: []const u8) void {
    state.folder = .{ .open = dir };
    syncChats(state, alloc, dir, &.{.{ .id = id, .title = "", .mode = "ask", .state = .idle }}, test_launch, 0);
}

const test_launch: Launch = .{ .folder = "/Users/example/shop", .pid = 4242, .started_ms = 7, .host = "studio" };

/// What every record of this process says besides its chat.
const Launch = struct {
    folder: []const u8,
    pid: i32,
    started_ms: i64,
    host: []const u8,
};

/// Brings the records in `dir` in line with `chats`, the chats open now.
fn syncChats(state: *State, alloc: Allocator, dir: std.Io.Dir, chats: []const Chat, launch: Launch, now: i64) void {
    var index: usize = 0;
    while (index < state.offers.items.len) {
        if (findChat(chats, state.offers.items[index].offer.chatId()) != null) {
            index += 1;
            continue;
        }
        var gone = state.offers.orderedRemove(index);
        debug_trace.logf("intercom", "event=withdrawn session={s}", .{gone.offer.chatId()});
        gone.deinit(alloc, dir);
    }
    index = 0;
    while (index < state.waiting.items.len) {
        if (findChat(chats, state.waiting.items[index].chatId()) != null) {
            index += 1;
            continue;
        }
        _ = state.waiting.swapRemove(index);
    }
    for (chats) |chat| {
        const offered = offeredFor(state, alloc, dir, chat, now) orelse continue;
        if (changed(offered, chat)) {
            offered.title.clearRetainingCapacity();
            offered.title.appendSlice(alloc, chat.title) catch |err| {
                offered.record = .{ .retry_at_ms = now + retry_after_ms };
                traceFailure(chat.id, err);
                continue;
            };
            offered.mode = chat.mode;
            offered.state = chat.state;
            offered.activity_ms = now;
            // After a failed write, the change waits for its retry like the
            // rest of the record.
            if (offered.record == .current) offered.record = .behind;
        }
        if (!offered.record.due(now)) continue;
        var title_buf: [intercom.max_title_bytes]u8 = undefined;
        offered.offer.write(alloc, io_mod.getIo(), dir, .{
            .id = chat.id,
            .title = intercom.recordTitle(offered.title.items, &title_buf),
            .folder = launch.folder,
            .mode = offered.mode,
            .state = offered.state,
            .activity_ms = offered.activity_ms,
            .pid = launch.pid,
            .started_ms = launch.started_ms,
            .host = launch.host,
        }) catch |err| {
            offered.record = .{ .retry_at_ms = now + retry_after_ms };
            traceFailure(chat.id, err);
            continue;
        };
        offered.record = .current;
    }
}

/// The record of `chat`, taken now if it is new; null while another
/// process holds it, or when it could not be taken.
fn offeredFor(state: *State, alloc: Allocator, dir: std.Io.Dir, chat: Chat, now: i64) ?*Offered {
    if (findOffered(state.offers.items, chat.id)) |found| return found;
    if (waitingIndex(state.waiting.items, chat.id)) |waiting| {
        if (now < state.waiting.items[waiting].retry_at_ms) return null;
    }
    const offer = intercom.Offer.take(io_mod.getIo(), dir, chat.id) catch |err| {
        waitToTake(state, alloc, chat.id, now);
        traceFailure(chat.id, err);
        return null;
    };
    // Its fields differ from the chat's, so the pass fills them in.
    state.offers.append(alloc, .{ .offer = offer, .mode = "", .state = chat.state, .activity_ms = now }) catch |err| {
        var dropped = offer;
        dropped.withdraw(alloc, io_mod.getIo(), dir);
        waitToTake(state, alloc, chat.id, now);
        traceFailure(chat.id, err);
        return null;
    };
    if (waitingIndex(state.waiting.items, chat.id)) |waiting| _ = state.waiting.swapRemove(waiting);
    const offered = &state.offers.items[state.offers.items.len - 1];
    debug_trace.logf("intercom", "event=offered session={s}", .{chat.id});
    return offered;
}

/// Makes chat `id` wait `retry_after_ms` before the next try to take it.
fn waitToTake(state: *State, alloc: Allocator, id: []const u8, now: i64) void {
    const retry_at_ms = now + retry_after_ms;
    if (waitingIndex(state.waiting.items, id)) |waiting| {
        state.waiting.items[waiting].retry_at_ms = retry_at_ms;
        return;
    }
    var waiting: Waiting = .{ .id_buf = undefined, .id_len = id.len, .retry_at_ms = retry_at_ms };
    @memcpy(waiting.id_buf[0..id.len], id);
    // Out of memory, the chat is tried again on the next pass instead.
    state.waiting.append(alloc, waiting) catch |err| traceFailure(id, err);
}

fn openFolder(alloc: Allocator) !std.Io.Dir {
    const home = io_mod.homeDir() orelse return error.NoHome;
    const root_path = try profile_paths.rootDir(alloc, home);
    defer alloc.free(root_path);
    const io = io_mod.getIo();
    var root = try std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{ .permissions = .fromMode(0o700) });
    defer root.close(io);
    return intercom.openFolder(io, root);
}

fn traceFailure(id: []const u8, err: anyerror) void {
    debug_trace.logf("intercom", "event=offer_failed session={s} err={s}", .{ id, @errorName(err) });
}

fn changed(offered: *const Offered, chat: Chat) bool {
    return offered.state != chat.state or
        !std.mem.eql(u8, offered.mode, chat.mode) or
        !std.mem.eql(u8, offered.title.items, chat.title);
}

fn processId() i32 {
    return @intCast(std.c.getpid());
}

fn findOffered(items: []Offered, id: []const u8) ?*Offered {
    for (items) |*item| if (std.mem.eql(u8, item.offer.chatId(), id)) return item;
    return null;
}

fn waitingIndex(items: []const Waiting, id: []const u8) ?usize {
    for (items, 0..) |*item, index| if (std.mem.eql(u8, item.chatId(), id)) return index;
    return null;
}

fn findChat(chats: []const Chat, id: []const u8) ?Chat {
    for (chats) |chat| if (std.mem.eql(u8, chat.id, id)) return chat;
    return null;
}

const testing = std.testing;

fn chatOf(id: []const u8, title: []const u8) Chat {
    return .{ .id = id, .title = title, .mode = "ask", .state = .idle };
}

/// A state whose folder is a second handle on `dir`, which `withdrawEvery`
/// closes.
fn stateIn(dir: std.Io.Dir) !State {
    return .{ .enabled = true, .folder = .{ .open = try dir.openDir(testing.io, ".", .{}) } };
}

fn expectTitle(dir: std.Io.Dir, id: []const u8, title: []const u8) !void {
    var name_buf: [intercom.max_id_bytes + 5]u8 = undefined;
    const name = try std.mem.print(&name_buf, "{s}.json", .{id});
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try dir.readFileAlloc(testing.io, name, arena.allocator(), .limited(64 * 1024));
    const Record = struct { title: []const u8 };
    const record = try std.json.parseFromSliceLeaky(Record, arena.allocator(), bytes, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(title, record.title);
}

test "a chat another process holds never keeps this process from offering its other chats" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var other_process = try intercom.Offer.take(testing.io, tmp.dir, "held");
    defer other_process.withdraw(testing.allocator, testing.io, tmp.dir);
    var state = try stateIn(tmp.dir);
    defer withdrawEvery(&state, testing.allocator);
    const dir = state.folder.open;

    syncChats(&state, testing.allocator, dir, &.{ chatOf("held", ""), chatOf("free", "one") }, test_launch, 0);
    try expectTitle(tmp.dir, "free", "one");
    syncChats(&state, testing.allocator, dir, &.{ chatOf("held", ""), chatOf("free", "two") }, test_launch, retry_after_ms);
    try expectTitle(tmp.dir, "free", "two");
    syncChats(&state, testing.allocator, dir, &.{ chatOf("held", ""), chatOf("free", "three") }, test_launch, retry_after_ms + 1);
    try expectTitle(tmp.dir, "free", "three");
}

test "a chat whose record cannot be written never keeps this process from writing its other chats" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // A folder where the write's temporary file belongs makes each write of
    // "broken" fail.
    try tmp.dir.createDir(testing.io, "broken.json.tmp", .default_dir);
    var state = try stateIn(tmp.dir);
    defer withdrawEvery(&state, testing.allocator);
    const dir = state.folder.open;

    syncChats(&state, testing.allocator, dir, &.{ chatOf("broken", ""), chatOf("fine", "one") }, test_launch, 0);
    try expectTitle(tmp.dir, "fine", "one");
    syncChats(&state, testing.allocator, dir, &.{ chatOf("broken", ""), chatOf("fine", "two") }, test_launch, 1);
    try expectTitle(tmp.dir, "fine", "two");

    // Once the write can succeed, the broken chat's record is written on
    // its next try.
    try tmp.dir.deleteDir(testing.io, "broken.json.tmp");
    syncChats(&state, testing.allocator, dir, &.{ chatOf("broken", "fixed"), chatOf("fine", "two") }, test_launch, retry_after_ms);
    try expectTitle(tmp.dir, "broken", "fixed");
}

test "a pass over chats that did not change allocates nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = counting.allocator();
    var state = try stateIn(tmp.dir);
    defer withdrawEvery(&state, alloc);
    const dir = state.folder.open;
    const chats = [_]Chat{ chatOf("c1", "backend"), chatOf("c2", "") };

    syncChats(&state, alloc, dir, &chats, test_launch, 0);
    try expectTitle(tmp.dir, "c1", "backend");
    const allocations = counting.allocations;
    syncChats(&state, alloc, dir, &chats, test_launch, 10);
    try testing.expectEqual(allocations, counting.allocations);
    syncChats(&state, alloc, dir, &.{ chatOf("c1", "renamed"), chats[1] }, test_launch, 20);
    try expectTitle(tmp.dir, "c1", "renamed");
}
