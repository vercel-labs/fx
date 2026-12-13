//! fx's side of the MCP engine in one place: the runtime that owns the
//! engine, and the catalog the model sees.

const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const elicitation = @import("../mcp/elicitation.zig");
const runtime_mod = @import("runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const model = @import("model.zig");
const control_files = @import("../control_files/control_files.zig");

const Allocator = std.mem.Allocator;

pub const Runtime = runtime_mod.Runtime;
pub const owner = @import("owner.zig");
pub const Options = runtime_mod.Options;
/// How long a server nothing used for stops (`idle_control.zig`).
pub const idleMs = @import("idle_control.zig").idleMs;
pub const Catalog = model.Catalog;
pub const Notify = runtime_mod.Notify;
pub const Notice = runtime_mod.Notice;
pub const Status = runtime_mod.Status;
pub const signalServersForExit = runtime_mod.signalServersForExit;
pub const serversLeftForExit = runtime_mod.serversLeftForExit;
pub const waitRetired = runtime_mod.waitRetired;
pub const retiredGoneWithin = runtime_mod.retiredGoneWithin;
pub const menu = @import("menu.zig");
/// How sign-ins ended in this process, for `/trace`.
pub const sign_in_events = @import("sign_in_events.zig");

pub const Extras = struct {
    /// The questions fx's UI on this surface can ask.
    questions: elicitation.Capabilities = .{},
    /// Gets sign-in notices.
    notify: ?runtime_mod.Notify = null,
    /// See `runtime.Options.slash_commands`.
    slash_commands: bool = false,
    /// The host the config changed under: it takes the new config in place
    /// (`Host.reload`) and is returned, unless no server is left.
    reuse: ?*Host = null,
    /// Called after the config was read, right before the load changes a host
    /// or builds one. A reload off the UI thread waits there until it may
    /// change the host, and fails with `error.Canceled` once fx closes; the
    /// load then returns that error and has changed no host.
    before_change: ?BeforeChange = null,
    /// Where the load writes the stamp of the config it read (`config_stamp.zig`), once it read it, also when it
    /// then fails. The caller keeps it as the stamp of what its host serves, never one it reads again later, so a
    /// change after the read reads as a change at the next check.
    read_stamp: ?*?u64 = null,
};

pub const BeforeChange = struct {
    context: *anyopaque,
    wait: *const fn (context: *anyopaque) error{Canceled}!void,
};

/// Whether a `LoadFn` may read the MCP config from disk now: false while a change to `~/.fx/mcp.json`, or to the MCP
/// approvals in `~/.fx/settings.json`, was made outside fx's steps and is held or waits for the person. A load that
/// may not read keeps the servers that run now.
pub fn configMayLoad() bool {
    control_files.checkBeforeLoad();
    const may = !configHeld();
    last_load_refused.store(!may, .release);
    return may;
}

/// Whether the last `configMayLoad` read nothing: its config was held, or a check ran on another thread right then. An
/// owner that keeps a config stamp forgets it, so its next refresh loads again. Asking `configHeld` again instead would
/// miss a refusal by a check that has ended since, and the servers would never load.
pub fn lastLoadRefused() bool {
    return last_load_refused.load(.acquire);
}

var last_load_refused = std.atomic.Value(bool).init(false);

/// Whether a change to the MCP config is held now, or a check runs right now, without waiting.
fn configHeld() bool {
    // The TUI refreshes MCP on the UI thread, so this never waits on a running check (`RULES.md` R2.1).
    return !control_files.mayLoadNow(.mcp) or !control_files.mayLoadNow(.settings);
}

/// Loads the host for a workspace, or null when there is no home folder or no
/// server is configured.
pub const LoadFn = *const fn (
    gpa: Allocator,
    workspace_root: []const u8,
    builtins: tool_dispatch.Registry,
    extras: Extras,
) anyerror!?*Host;

/// The names of the trusted servers a workspace configures, read from their
/// files without starting any. Each name and the slice are owned by `gpa`.
pub const ServerNamesFn = *const fn (gpa: Allocator, workspace_root: []const u8) anyerror![][]u8;

/// Test only: `destroy` of `host` waits on `release` after its runtime is torn down and before it frees the host, and
/// sets `reached` when it gets there. It sets `done` as its last step, so a test that owns the hold can wait for the
/// destroying thread to stop using it.
const DestroyHold = struct {
    host: *const Host,
    io: std.Io,
    reached: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
};

var destroy_hold: if (builtin.is_test) ?*DestroyHold else void = if (builtin.is_test) null else {};

pub const Host = struct {
    gpa: Allocator,
    runtime: Runtime,
    catalog: Catalog,
    /// What loading the config skipped and why, one sentence each; owned by
    /// `gpa`. A reload replaces them under `notes_mutex`, so a thread other
    /// than the reloading one reads them only through `notesCount` and
    /// `notesCopy`.
    notes: []const []const u8 = &.{},
    notes_mutex: std.Io.Mutex = .init,
    /// For an owner that replaces the host while others still use it: the
    /// uses still running, and whether it was replaced. The owner guards both.
    leases: usize = 0,
    retired: bool = false,
    /// The ACP request that named this host's servers, so a control-file re-apply can build them again from the state
    /// the guard accepts (`src/acp/sessions.zig` `reloadForControlFiles`). Owned by `gpa`; null for other hosts.
    acp_request: ?AcpRequest = null,

    pub const AcpRequest = struct {
        params: []u8,
        /// `session/load` with `resume`, whose servers parse another way.
        resumed: bool,
        workspace_root: []u8,
    };

    /// Keeps a copy of the ACP request that named this host's servers.
    pub fn rememberAcpRequest(h: *Host, params: []const u8, resumed: bool, workspace_root: []const u8) Allocator.Error!void {
        const params_copy = try h.gpa.dupe(u8, params);
        errdefer h.gpa.free(params_copy);
        const root_copy = try h.gpa.dupe(u8, workspace_root);
        h.forgetAcpRequest();
        h.acp_request = .{ .params = params_copy, .resumed = resumed, .workspace_root = root_copy };
    }

    fn forgetAcpRequest(h: *Host) void {
        const request = h.acp_request orelse return;
        h.gpa.free(request.params);
        h.gpa.free(request.workspace_root);
        h.acp_request = null;
    }

    /// Starts the runtime with `configs`; no server starts until something
    /// needs it. `gpa` must be thread-safe.
    pub fn create(
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
        builtins: tool_dispatch.Registry,
    ) !*Host {
        const h = try gpa.create(Host);
        errdefer gpa.destroy(h);
        h.gpa = gpa;
        h.notes = &.{};
        h.notes_mutex = .init;
        h.leases = 0;
        h.retired = false;
        h.acp_request = null;
        try h.runtime.start(gpa, io, configs, inherited, options);
        errdefer h.runtime.deinit();
        try h.catalog.init(gpa, io, &h.runtime, builtins);
        return h;
    }

    /// Stops every server and frees the host. A retired host's servers count as gone once they stop, so other hosts
    /// start theirs while its store cleanups still run; the host counts as gone only once it is freed, so a caller that
    /// waits for the retired hosts (`waitRetired`) never sees one whose memory is still allocated.
    pub fn destroy(h: *Host) void {
        const gpa = h.gpa;
        freeNotes(gpa, h.notes);
        h.forgetAcpRequest();
        h.catalog.deinit();
        const was_retired = h.runtime.teardown();
        const hold: ?*DestroyHold = if (builtin.is_test) if (destroy_hold) |d| if (d.host == h) d else null else null else null;
        if (hold) |d| {
            d.reached.set(d.io);
            d.release.waitUncancelable(d.io);
        }
        gpa.destroy(h);
        if (was_retired) runtime_mod.retiredHostFreed();
        if (hold) |d| d.done.set(d.io);
    }

    /// Takes a changed config in place: only a server whose config changed
    /// restarts (`Runtime.reload`), and the catalog follows. `notes` replace
    /// the host's, which it then owns, also on failure. Called by the one
    /// thread that reloads; others may use the host meanwhile.
    pub fn reload(
        h: *Host,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        notes: []const []const u8,
    ) !void {
        return h.reloadWithPins(configs, inherited, notes, if (build_options.libfx) .{} else null, if (build_options.libfx) .{} else null);
    }

    pub fn reloadWithPins(
        h: *Host,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        notes: []const []const u8,
        mod_pins: runtime_mod.ModPinsArg,
        mods_root: runtime_mod.ModsRootArg,
    ) !void {
        h.notes_mutex.lockUncancelable(h.runtime.io);
        const old = h.notes;
        h.notes = notes;
        h.notes_mutex.unlock(h.runtime.io);
        freeNotes(h.gpa, old);
        try h.catalog.reload(try h.runtime.reloadWithPins(configs, inherited, mod_pins, mods_root));
    }

    /// How many notes the host has now. Any thread may call it while a reload replaces them.
    pub fn notesCount(h: *Host) usize {
        h.notes_mutex.lockUncancelable(h.runtime.io);
        defer h.notes_mutex.unlock(h.runtime.io);
        return h.notes.len;
    }

    /// The notes the host has now, copied into `arena`, which owns them. Any thread may call it while a reload
    /// replaces them; the caller writes them out without the lock, so a slow writer never holds up a reload.
    pub fn notesCopy(h: *Host, arena: Allocator) Allocator.Error![]const []const u8 {
        h.notes_mutex.lockUncancelable(h.runtime.io);
        defer h.notes_mutex.unlock(h.runtime.io);
        const out = try arena.alloc([]const u8, h.notes.len);
        for (h.notes, out) |note, *copy| copy.* = try arena.dupe(u8, note);
        return out;
    }

    fn freeNotes(gpa: Allocator, notes: []const []const u8) void {
        for (notes) |note| gpa.free(note);
        gpa.free(notes);
    }

    /// Replaced: until this host is gone, no other host starts a server, so
    /// none runs twice. Calls that began on it still finish here.
    pub fn retire(h: *Host) void {
        h.runtime.retire();
    }

    /// Retires the host and destroys it on a thread of its own, so whoever
    /// lets it go never waits for its servers to stop. Nothing else
    /// may use `h` after this.
    pub fn stop(h: *Host) void {
        h.retire();
        // Without threads, as in the wasm builds, it is destroyed in place.
        if (comptime builtin.single_threaded) return h.destroy();
        const thread = std.Thread.spawn(.{}, destroy, .{h}) catch |err| {
            debug_trace.logf("mcp", "MCP host stopped in place err={s}", .{@errorName(err)});
            return h.destroy();
        };
        thread.detach();
    }
};

test {
    _ = model;
    _ = runtime_mod;
}

test "another thread reads the notes whole while reloads replace them" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const h = try Host.create(alloc, io, &.{}, &env, .{ .client_version = "test", .credentials = .{ .detect = "" } }, .{});
    defer {
        h.retire();
        h.destroy();
    }

    // As the `/mcp` menu and the status line read them on the terminal's thread while the reload task replaces them
    // (`app_mcp_reload_job.zig`). Each reload's notes all say how many there are, so a copy torn between two
    // reloads shows.
    const Reader = struct {
        host: *Host,
        stop: std.atomic.Value(bool) = .init(false),
        reads: usize = 0,
        torn: bool = false,

        fn run(r: *@This()) void {
            while (true) {
                r.read() catch {
                    r.torn = true;
                    return;
                };
                r.reads += 1;
                if (r.stop.load(.acquire)) return;
            }
        }

        fn read(r: *@This()) !void {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const count = r.host.notesCount();
            const notes = try r.host.notesCopy(arena.allocator());
            if (count > 3 or notes.len > 3) r.torn = true;
            for (notes) |note| if (note.len != 1 or note[0] != '0' + notes.len) {
                r.torn = true;
            };
        }

        /// Notes for one reload, in `gpa` as the host holds them: `len` of them, each the digit `len`.
        fn notesOf(gpa: Allocator, len: u8) ![]const []const u8 {
            const notes = try gpa.alloc([]const u8, len);
            var made: usize = 0;
            errdefer {
                for (notes[0..made]) |note| gpa.free(note);
                gpa.free(notes);
            }
            for (notes) |*note| {
                note.* = try gpa.dupe(u8, &.{'0' + len});
                made += 1;
            }
            return notes;
        }
    };
    var reader: Reader = .{ .host = h };
    var future = try io.concurrent(Reader.run, .{&reader});
    var stopped = false;
    defer if (!stopped) {
        reader.stop.store(true, .release);
        future.await(io);
    };

    // The host owns each reload's notes, also when it fails.
    for (0..200) |i| try h.reload(&.{}, &env, try Reader.notesOf(alloc, @intCast(i % 3 + 1)));
    reader.stop.store(true, .release);
    future.await(io);
    stopped = true;
    try std.testing.expect(!reader.torn);
    try std.testing.expect(reader.reads > 0);
    try std.testing.expectEqual(@as(usize, 2), h.notesCount());
}

test "a cancel while a host's teardown waits for a caller to leave stays requested for the task that destroys it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const h = try Host.create(alloc, io, &.{}, &env, .{ .client_version = "test", .credentials = .{ .detect = "" } }, .{});
    // A caller is still inside the runtime, as one inside `statuses` is, so the teardown waits for it to leave.
    _ = h.runtime.active.fetchAdd(1, .acq_rel);

    const Destroy = struct {
        /// Whether the cancel is still requested once the host is destroyed.
        fn run(host: *Host) bool {
            host.destroy();
            std.testing.io.checkCancel() catch return true;
            return false;
        }
    };
    const Caller = struct {
        /// Leaves the runtime once the teardown caught the cancel, or after a limit so the test ends; whether it
        /// caught one.
        fn leave(host: *Host, cancels: u32) bool {
            const caught = runtime_mod.teardownCanceledSince(cancels, 10_000);
            _ = host.runtime.active.fetchSub(1, .acq_rel);
            return caught;
        }
    };
    const cancels = runtime_mod.teardownCancels();
    var destroying = try io.concurrent(Destroy.run, .{h});
    var leaving = io.concurrent(Caller.leave, .{ h, cancels }) catch |err| {
        _ = h.runtime.active.fetchSub(1, .acq_rel);
        _ = destroying.cancel(io);
        return err;
    };
    const still_requested = destroying.cancel(io);
    try std.testing.expect(leaving.await(io));
    try std.testing.expect(still_requested);
}

test "a retired host is counted as gone only after it is freed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const h = try Host.create(alloc, io, &.{}, &env, .{ .client_version = "test", .credentials = .{ .detect = "" } }, .{});
    var hold: DestroyHold = .{ .host = h, .io = io };
    destroy_hold = &hold;
    defer destroy_hold = null;
    // Whatever way the test ends, the destroy thread is let go, and has finished with `hold` and the host, before the
    // test returns: its stack goes away and the allocator checks for a leak.
    var stopped = false;
    defer if (stopped) hold.done.waitUncancelable(io);
    var released = false;
    defer if (!released) hold.release.set(io);

    h.stop();
    stopped = true;
    // The runtime is torn down and the host is still allocated: the host is not gone.
    hold.reached.waitUncancelable(io);
    try std.testing.expect(!retiredGoneWithin(0));

    hold.release.set(io);
    released = true;
    // Gone: the count ends after the free, so the allocator sees no leak when this test returns.
    try std.testing.expect(retiredGoneWithin(30_000));
}
