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
    /// `gpa`. A reload replaces them under `notes_mutex`, which a thread other
    /// than the reloading one holds while it reads them.
    notes: []const []const u8 = &.{},
    notes_mutex: std.Io.Mutex = .init,
    /// For an owner that replaces the host while others still use it: the
    /// uses still running, and whether it was replaced. The owner guards both.
    leases: usize = 0,
    retired: bool = false,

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
        try h.runtime.start(gpa, io, configs, inherited, options);
        errdefer h.runtime.deinit();
        try h.catalog.init(gpa, io, &h.runtime, builtins);
        return h;
    }

    /// Stops every server and frees the host. A retired host counts as gone only once it is freed, so a caller that
    /// waits for the retired hosts (`waitRetired`) never sees one whose memory is still allocated.
    pub fn destroy(h: *Host) void {
        const gpa = h.gpa;
        freeNotes(gpa, h.notes);
        h.catalog.deinit();
        const was_retired = h.runtime.teardown();
        const hold: ?*DestroyHold = if (builtin.is_test) if (destroy_hold) |d| if (d.host == h) d else null else null else null;
        if (hold) |d| {
            d.reached.set(d.io);
            d.release.waitUncancelable(d.io);
        }
        gpa.destroy(h);
        if (was_retired) runtime_mod.retireEnded();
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
