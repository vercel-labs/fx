//! A live run tells a run that starts beside it what the person accepted, from memory, over a Unix socket of its own
//! (`tests/tla/control_files/AskLiveRun.tla`). The asking run takes the answer only from that run's process: the kernel
//! names the peer's pid and uid, and the pid must still have the start time it had in the OS's list after the answer
//! is read. A process that replaced the socket, or bound its own at the name, is not that process, so its answer is
//! never taken (ask-mutant-b-trusts-any-peer). Any process of the person's can read the answer: it holds only what the
//! control files already show it.
//!
//! The socket's name: on Linux an abstract name, `fx-control-files/<uid>/<pid>-<start>`, which no file names and no
//! process can remove; on macOS `<the user's temp folder>/fx-cf-<pid>-<start>`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const record = @import("record.zig");
const run_id = @import("run_id.zig");

/// The longest a start waits for an answer, from its first try to the answer's last byte (`RULES.md` R2.3).
pub const ask_deadline_ms: i64 = 1000;
/// The longest the server gives one asking run to take the answer: a run that stalls is closed.
const serve_deadline_ms: i64 = 1000;
/// The most bytes an answer may hold: a record can hold this much, so a bigger answer is broken.
const max_answer_bytes: usize = 16 * 1024 * 1024 + 4096;
/// A bounded retry while the peer lives and has not bound its socket or published yet: there is no event to wait on
/// in another process (R2.3).
const retry_ms = 10;
/// The longest wait of the accept loop's poll when nothing wakes it.
const accept_poll_ms = 1000;

/// macOS's `sockaddr_un` holds at most 104 bytes with the closing NUL.
const max_socket_path = 103;

/// The answer the guard publishes after each look, read by the server without the guard's own lock (`RULES.md` R2.1).
pub const Published = struct {
    mutex: std.Io.Mutex = .init,
    bytes: ?[]u8 = null,

    /// Takes `bytes`, which `gpa` owns, in place of the last answer.
    pub fn set(self: *Published, gpa: std.mem.Allocator, bytes: []u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const old = self.bytes;
        self.bytes = bytes;
        self.mutex.unlock(io);
        if (old) |value| gpa.free(value);
    }

    fn copy(self: *Published, alloc: std.mem.Allocator) !?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const bytes = self.bytes orelse return null;
        return try alloc.dupe(u8, bytes);
    }

    pub fn deinit(self: *Published, gpa: std.mem.Allocator) void {
        if (self.bytes) |value| gpa.free(value);
        self.bytes = null;
    }
};

/// The socket's name for run `id`, in `buffer`.
fn socketName(buffer: []u8, id: run_id.RunId) ![]const u8 {
    if (comptime builtin.target.os.tag == .linux) {
        return std.mem.print(buffer, "\x00fx-control-files/{d}/{d}-{d}", .{ std.c.getuid(), id.pid, id.start });
    }
    if (comptime builtin.target.os.tag.isDarwin()) {
        var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const folder = darwinTempFolder(&folder_buffer) orelse return error.NoSocketFolder;
        const name = try std.mem.print(buffer, "{s}/fx-cf-{d}-{d}", .{ std.mem.trimEnd(u8, folder, "/"), id.pid, id.start });
        if (name.len > max_socket_path) return error.NameTooLong;
        return name;
    }
    return error.Unsupported;
}

const Darwin = struct {
    /// `_CS_DARWIN_USER_TEMP_DIR`: the user's own temp folder, which does not depend on the environment.
    const cs_user_temp_dir: c_int = 65537;
    const sol_local: i32 = 0;
    const local_peerpid: u32 = 0x002;
    extern "c" fn confstr(name: c_int, buf: ?[*]u8, len: usize) usize;
    extern "c" fn getpeereid(fd: c_int, uid: *std.c.uid_t, gid: *std.c.gid_t) c_int;
};

fn darwinTempFolder(buffer: []u8) ?[]const u8 {
    if (comptime !builtin.target.os.tag.isDarwin()) return null;
    const len = Darwin.confstr(Darwin.cs_user_temp_dir, buffer.ptr, buffer.len);
    if (len == 0 or len > buffer.len) return null;
    return buffer[0 .. len - 1];
}

/// The pid and uid of the process at the other end of `fd`, as the kernel gives them.
const Peer = struct { pid: std.posix.pid_t, uid: std.c.uid_t };

fn peerOf(fd: posix.socket_t) ?Peer {
    if (comptime builtin.target.os.tag == .linux) {
        const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
        var cred: Cred = undefined;
        var len: std.c.socklen_t = @sizeOf(Cred);
        if (std.c.getsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.PEERCRED, &cred, &len) != 0) return null;
        if (len != @sizeOf(Cred)) return null;
        return .{ .pid = cred.pid, .uid = cred.uid };
    }
    if (comptime builtin.target.os.tag.isDarwin()) {
        var pid: std.posix.pid_t = 0;
        var len: std.c.socklen_t = @sizeOf(std.posix.pid_t);
        if (std.c.getsockopt(fd, Darwin.sol_local, Darwin.local_peerpid, &pid, &len) != 0) return null;
        var uid: std.c.uid_t = undefined;
        var gid: std.c.gid_t = undefined;
        if (Darwin.getpeereid(fd, &uid, &gid) != 0) return null;
        return .{ .pid = pid, .uid = uid };
    }
    return null;
}

/// Why a start did not take an answer.
pub const Unsure = enum {
    /// No answer came in time.
    no_answer,
    /// The process at the socket is not that run.
    other_process,
    /// The run's pid names another process now, or the run ended while it answered.
    changed,
    /// The answer is not a record, or names another profile.
    broken,
};

pub const Asked = union(enum) {
    answer: record.Accepted,
    unsure: Unsure,
};

/// Asks run `peer` what the person accepted on the profile at `profile_root` (a real path). Waits at most until
/// `deadline_ms` (the awake clock). Memory belongs to `arena`.
pub fn ask(arena: std.mem.Allocator, peer: run_id.RunId, profile_root: []const u8, deadline_ms: i64) !Asked {
    const io = io_mod.getIo();
    var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = socketName(&name_buffer, peer) catch return .{ .unsure = .no_answer };
    const address = std.Io.net.UnixAddress.init(name) catch return .{ .unsure = .no_answer };
    while (true) {
        // A run this start listed as alive that ends before its answer is read leaves the start unsure, never
        // without a peer: on macOS its socket can end with no error, as an answer not ready yet does
        // (`tests/tla/control_files/AskLiveRun.tla` ask-mutant-dead-peer-reads-record).
        if (!run_id.lives(peer)) return .{ .unsure = .changed };
        if (nowMs() >= deadline_ms) return .{ .unsure = .no_answer };
        const stream = address.connect(io) catch {
            // Not bound yet: the run is still at its first look.
            io_mod.sleep(retry_ms * std.time.ns_per_ms);
            continue;
        };
        defer stream.close(io);
        const who = peerOf(stream.socket.handle) orelse return .{ .unsure = .other_process };
        if (who.pid != peer.pid or who.uid != std.c.getuid()) {
            debug_trace.logf("control_files", "live run pid={d} socket answered by pid={d} uid={d}: not taken", .{ peer.pid, who.pid, who.uid });
            return .{ .unsure = .other_process };
        }
        const bytes = readAll(arena, stream.socket.handle, deadline_ms) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .unsure = .changed },
        };
        // The run had nothing to say yet: its first look has not ended.
        if (bytes.len == 0) {
            io_mod.sleep(retry_ms * std.time.ns_per_ms);
            continue;
        }
        // A pid that died and came back as another process after the check above is not the run.
        if (!run_id.lives(peer)) return .{ .unsure = .changed };
        const parsed = (try record.parseAccepted(arena, bytes)) orelse return .{ .unsure = .broken };
        const named = parsed.profile orelse return .{ .unsure = .broken };
        if (!std.mem.eql(u8, named, profile_root)) return .{ .unsure = .broken };
        return .{ .answer = parsed.accepted };
    }
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds();
}

/// Reads until the other end closes, by `deadline_ms`.
fn readAll(arena: std.mem.Allocator, fd: posix.socket_t, deadline_ms: i64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        const remaining = deadline_ms - nowMs();
        if (remaining <= 0) return error.Timeout;
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = try posix.poll(&fds, @intCast(@min(remaining, std.math.maxInt(i32))));
        if (ready == 0) continue;
        const got = std.c.read(fd, &chunk, chunk.len);
        if (got < 0) {
            if (posix.errno(got) == .INTR or posix.errno(got) == .AGAIN) continue;
            return error.ReadFailed;
        }
        if (got == 0) return out.items;
        if (out.items.len + @as(usize, @intCast(got)) > max_answer_bytes) return error.TooLarge;
        try out.appendSlice(arena, chunk[0..@intCast(got)]);
    }
}

/// The run's own socket and the task that answers on it.
pub const Server = struct {
    gpa: std.mem.Allocator,
    listener: std.Io.net.Server,
    /// The pipe that ends the accept loop's wait: read end, then write end.
    wake: [2]posix.fd_t,
    task: std.Io.Future(void),
    /// macOS: the socket's file, removed at the stop. Owned.
    path: ?[]u8,
    published: *Published,
    /// The only uid the server answers: the person's own. A Linux abstract name has no file permissions, so another
    /// user can connect; the answer holds the person's control files, which only the person may read.
    uid: std.c.uid_t,
    stop_flag: std.atomic.Value(bool) = .init(false),

    /// Binds run `id`'s socket and starts answering with what `published` holds. The caller stops it with `stop`.
    pub fn start(gpa: std.mem.Allocator, id: run_id.RunId, published: *Published) !*Server {
        return startFor(gpa, id, published, std.c.getuid());
    }

    fn startFor(gpa: std.mem.Allocator, id: run_id.RunId, published: *Published, uid: std.c.uid_t) !*Server {
        const io = io_mod.getIo();
        var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const name = try socketName(&name_buffer, id);
        const address = try std.Io.net.UnixAddress.init(name);
        const is_file = !address.isAbstract();
        // A socket file left by an earlier process with this pid and start time cannot be a live run's.
        if (is_file) std.Io.Dir.cwd().deleteFile(io, name) catch {};
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        const path: ?[]u8 = if (is_file) try gpa.dupe(u8, name) else null;
        errdefer if (path) |value| gpa.free(value);
        if (path) |value| try std.Io.Dir.cwd().setFilePermissions(io, value, std.Io.File.Permissions.fromMode(0o600), .{});
        const wake = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        errdefer closeWake(wake);
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .listener = listener, .wake = wake, .task = undefined, .path = path, .published = published, .uid = uid };
        self.task = try std.Io.concurrent(io, acceptLoop, .{self});
        return self;
    }

    /// Ends the accept loop and removes the socket.
    pub fn stop(self: *Server) void {
        const io = io_mod.getIo();
        self.stop_flag.store(true, .release);
        const byte = [1]u8{0};
        _ = std.c.write(self.wake[1], &byte, 1);
        self.task.await(io);
        self.listener.deinit(io);
        closeWake(self.wake);
        if (self.path) |path| {
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| debug_trace.logf("control_files", "live run socket not removed err={s}", .{@errorName(err)});
            self.gpa.free(path);
        }
        self.gpa.destroy(self);
    }
};

fn closeWake(wake: [2]posix.fd_t) void {
    _ = std.c.close(wake[0]);
    _ = std.c.close(wake[1]);
}

fn acceptLoop(server: *Server) void {
    const io = io_mod.getIo();
    while (!server.stop_flag.load(.acquire)) {
        var fds = [_]posix.pollfd{
            .{ .fd = server.listener.socket.handle, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = server.wake[0], .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, accept_poll_ms) catch |err| {
            debug_trace.logf("control_files", "live run socket loop ended err={s}", .{@errorName(err)});
            return;
        };
        if (fds[1].revents != 0) return;
        if (ready == 0) continue;
        const stream = server.listener.accept(io) catch |err| {
            debug_trace.logf("control_files", "live run socket accept failed err={s}", .{@errorName(err)});
            continue;
        };
        defer stream.close(io);
        answer(server, stream.socket.handle);
    }
}

/// Writes the published answer and closes. One asking run at a time; each gets at most `serve_deadline_ms`.
fn answer(server: *Server, fd: posix.socket_t) void {
    // The kernel names the asking process's uid; any other user's process gets nothing.
    const who = peerOf(fd) orelse return;
    if (who.uid != server.uid) {
        debug_trace.logf("control_files", "live run answer refused: asked by uid={d}, not the person's", .{who.uid});
        return;
    }
    const bytes = (server.published.copy(server.gpa) catch null) orelse return;
    defer server.gpa.free(bytes);
    noSigpipe(fd);
    const flags = std.c.fcntl(fd, posix.F.GETFL);
    if (flags >= 0) _ = std.c.fcntl(fd, posix.F.SETFL, flags | @as(c_int, @bitCast(posix.O{ .NONBLOCK = true })));
    const deadline = nowMs() + serve_deadline_ms;
    var sent: usize = 0;
    while (sent < bytes.len) {
        const remaining = deadline - nowMs();
        if (remaining <= 0) {
            debug_trace.logf("control_files", "live run answer not sent: the asking run took too long", .{});
            return;
        }
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        const ready = posix.poll(&fds, @intCast(remaining)) catch return;
        if (ready == 0) continue;
        const wrote = std.c.sendto(fd, bytes[sent..].ptr, bytes.len - sent, sendFlags(), null, 0);
        if (wrote < 0) {
            if (posix.errno(wrote) == .INTR or posix.errno(wrote) == .AGAIN) continue;
            return;
        }
        sent += @intCast(wrote);
    }
}

fn sendFlags() u32 {
    if (comptime builtin.target.os.tag == .linux) return std.os.linux.MSG.NOSIGNAL;
    return 0;
}

/// macOS has no flag for one send: the socket is set not to raise SIGPIPE when the asking run went away.
fn noSigpipe(fd: posix.socket_t) void {
    if (comptime !builtin.target.os.tag.isDarwin()) return;
    const on: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
}

fn testAccepted(arena: std.mem.Allocator, profile: []const u8, bytes: []const u8) ![]u8 {
    const items = @import("items.zig");
    const observe = @import("observe.zig");
    const stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .file };
    const entries = try arena.dupe(observe.Entry, &.{.{ .rel = "", .kind = .file, .bytes = bytes, .stat = stat }});
    var accepted: [items.all.len]?[]const observe.Entry = @splat(null);
    accepted[@backingInt(items.Item.settings)] = entries;
    return record.encodeAccepted(arena, &accepted, profile);
}

test "a run answers what it published, and only to the run that asks it by its own pid and start time" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self = run_id.current();
    var published: Published = .{};
    defer published.deinit(alloc);
    published.set(alloc, try alloc.dupe(u8, try testAccepted(arena, "/Users/example/.fx", "{\"permission_mode\":\"auto\"}")));
    const server = try Server.start(alloc, self, &published);
    defer server.stop();

    const asked = try ask(arena, self, "/Users/example/.fx", nowMs() + ask_deadline_ms);
    const items = @import("items.zig");
    try std.testing.expectEqualStrings("{\"permission_mode\":\"auto\"}", asked.answer[@backingInt(items.Item.settings)].?[0].bytes);
    // An answer that names another profile is not this profile's.
    try std.testing.expectEqual(Unsure.broken, (try ask(arena, self, "/Users/example/other", nowMs() + ask_deadline_ms)).unsure);
}

test "a socket that another process answers is never taken, and a run that ended leaves the start unsure" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // This process binds the name of its parent, as a process the agent started could bind the name of the run that
    // started it: the kernel says the peer is this process, so the answer is not the parent's.
    const parent_pid = std.c.getppid();
    const parent: run_id.RunId = .{ .pid = parent_pid, .start = run_id.startOf(parent_pid) orelse return error.SkipZigTest };
    var published: Published = .{};
    defer published.deinit(alloc);
    published.set(alloc, try alloc.dupe(u8, try testAccepted(arena, "/Users/example/.fx", "{\"permission_mode\":\"full-access\"}")));
    const server = Server.start(alloc, parent, &published) catch |err| switch (err) {
        // The parent fx test runner may serve that name itself.
        error.AddressInUse => return error.SkipZigTest,
        else => return err,
    };
    defer server.stop();
    try std.testing.expectEqual(Unsure.other_process, (try ask(arena, parent, "/Users/example/.fx", nowMs() + ask_deadline_ms)).unsure);
    // A run that was listed and then ended is not "no run": the start is unsure.
    try std.testing.expectEqual(Unsure.changed, (try ask(arena, .{ .pid = 999_999_999, .start = 1 }, "/Users/example/.fx", nowMs() + ask_deadline_ms)).unsure);
}

test "a run answers no process of another user, so the person's control files stay theirs" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self = run_id.current();
    var published: Published = .{};
    defer published.deinit(alloc);
    published.set(alloc, try alloc.dupe(u8, try testAccepted(arena, "/Users/example/.fx", "{\"permission_mode\":\"auto\"}")));
    // The server answers only uid + 1, so this process is another user to it.
    const server = try Server.startFor(alloc, self, &published, std.c.getuid() +% 1);
    defer server.stop();
    try std.testing.expectEqual(Unsure.no_answer, (try ask(arena, self, "/Users/example/.fx", nowMs() + 100)).unsure);
}

test "a run that has published nothing yet makes the asking run wait, then be unsure at the deadline" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const self = run_id.current();
    var published: Published = .{};
    defer published.deinit(alloc);
    const server = try Server.start(alloc, self, &published);
    defer server.stop();
    try std.testing.expectEqual(Unsure.no_answer, (try ask(arena, self, "/Users/example/.fx", nowMs() + 50)).unsure);
}
