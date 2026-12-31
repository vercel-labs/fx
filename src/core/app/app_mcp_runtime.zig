const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const toolbox = @import("../tooling/toolbox.zig");
const types = @import("../shared/types.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const elicitation = @import("../mcp/elicitation.zig");
const project_config = @import("../mcp/project_config.zig");
const workspace_config = @import("../mcp/workspace_config.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_reload_job = @import("app_mcp_reload_job.zig");
const mcp_sign_in_job = @import("app_mcp_sign_in_job.zig");
const builtin_mcp = @import("../../builtins/mcp.zig");
const mcp_config = @import("../mcp_host/config.zig");
const catalog_state = @import("../mcp/catalog_state.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const mcp_status_words = @import("../mcp_host/status_words.zig");
const mcp_menu = @import("../mcp_host/menu.zig");
const HostState = @import("../mcp_host/runtime.zig").State;
const login_words = @import("../mcp_host/login_words.zig");
const config_runtime = @import("../config/config_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_trust = @import("../hooks_host/trust.zig");
const editor_state = @import("../input/editor_state.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const local_time = @import("../shared/local_time.zig");
const vt_emulator = @import("../terminal/engine.zig");
const testing_pid = @import("../shared/testing_pid.zig");

const Allocator = std.mem.Allocator;

/// The server a typed `/mcp ARGS` signs in to, or null if it isn't a valid
/// `login`. Read by the verb's own parser, since `--no-browser` may come
/// before or after the name. The result points into `args`.
fn typedLoginServer(arena: Allocator, args: []const []const u8) Allocator.Error!?[]const u8 {
    return switch (try mcp_verbs.parse(arena, .shell, args)) {
        .command => |command| switch (command) {
            .login => |login| login.name,
            else => null,
        },
        .usage, .moved => null,
    };
}

/// The stamp of the MCP config files as they are now, read the way the host's
/// load reads them (`builtins/mcp.zig` `configStamp`).
const configStamp = builtin_mcp.configStamp;

/// How often a `/mcp` command that waits for a reload checks that fx is not
/// closing, between the wakes a landed reload gives it.
const reload_wait_poll_ms: i64 = 100;

/// What a report reads of the MCP servers: their statuses, owned by the
/// caller's allocator, and whether the host had read the saved logins when it
/// copied them (`State.hostStatusesForReport`).
pub const ReportStatuses = struct {
    statuses: []mcp_host.Status,
    saved_logins_read: bool,
};

/// Owns the native profile MCP runtime. All transport work and retirement happen
/// after releasing this state lock; the lock protects only pointer publication.
pub const State = struct {
    /// The MCP host. Replaced on the UI thread when `/mcp` changes the
    /// config; other threads use it through `leaseHost`.
    host: ?*mcp_host.Host = null,
    /// Guards `host` against other threads, and its leases.
    host_mutex: std.Io.Mutex = .init,
    host_load: ?mcp_host.LoadFn = null,
    host_questions: elicitation.Capabilities = .{},
    /// Where the host's owner thread and `/mcp` threads leave what they have
    /// to say. On the heap, because the app is moved after the host starts
    /// and the host keeps this address.
    host_sink: ?*HostSink = null,
    /// What `/mcp` completes, rebuilt on the UI thread from the host's status.
    host_completion: []const command_specs.ArgumentCompletion = &.{},
    host_completion_arena: ?std.heap.ArenaAllocator = null,
    host_completion_at_ms: i64 = 0,
    host_reload_requested: std.atomic.Value(bool) = .init(false),
    /// The stamp of the config the host was loaded from, as its load read
    /// it, or of the files as the check that started a reload saw them,
    /// until the reload lands (`configStamp`). A change made outside this
    /// session is noticed the next time it uses MCP.
    host_config_stamp: ?u64 = null,
    /// The reload of a changed config, which runs off the UI thread
    /// (`app_mcp_reload_job.zig`), and the host it changes, leased until the
    /// UI thread takes its outcome (`takeReload`).
    host_reload: mcp_reload_job.State = .{},
    host_reload_lease: ?HostLease = null,
    /// The sign-in `signInAfterAdd` started for the server `/mcp add` added, which runs off the UI thread
    /// (`app_mcp_sign_in_job.zig`), and the host it runs on, leased until the UI thread takes its result.
    sign_in_job: ?*mcp_sign_in_job.Job = null,
    sign_in_lease: ?HostLease = null,
    /// A change came while a reload ran: one more starts when it ends, so no
    /// change is lost and two never run at once. It changes the host when
    /// the change asked: at once, or between turns. `takeReload` moves it to
    /// `host_reload_due`, which the next pass starts.
    host_reload_again: ?mcp_reload_job.Changes = null,
    host_reload_due: ?mcp_reload_job.Changes = null,
    /// The reloads started and those whose outcome the UI thread took, so a
    /// `/mcp` command waits, on its own thread, for the ones before it.
    host_reloads_started: u32 = 0,
    host_reloads_landed: std.atomic.Value(u32) = .init(0),
    /// The `/mcp` menu; what it shows of the servers,
    /// rebuilt on the UI thread while it's open; and the open server's tools.
    host_menu: mcp_menu.State = .{},
    host_menu_rows: []const mcp_menu.Row = &.{},
    host_menu_notes: usize = 0,
    host_menu_arena: ?std.heap.ArenaAllocator = null,
    host_menu_at_ms: i64 = 0,
    host_menu_tools: mcp_menu.Tools = .loading,
    /// The UI thread's copy of the sink's waiting sign-in, for the menu.
    host_menu_sign_in: ?[]u8 = null,
    /// The status line's MCP text, which `refreshHostStatus` rebuilds.
    host_status_buf: [120]u8 = undefined,
    host_status_len: usize = 0,
    host_status_at_ms: i64 = 0,
    /// When the status line's MCP text last changed to say something, so a status note shown before it gives way
    /// (`App.statusNoteText`).
    host_status_said_ms: i64 = 0,
    /// When `startUnlistedServers` last started servers; the status line
    /// waits for them to finish starting from then.
    host_started_ms: i64 = 0,
    /// The person sent a prompt or used `/mcp` in this session: from then on a
    /// host that a reload changes starts its unlisted servers at once
    /// (`noteFirstUse`).
    used: bool = false,
    /// The first frame asked for the command check (`checkHostCommands`): from then on a host that a reload builds
    /// checks its commands too.
    commands_checked: bool = false,
    /// Once the user sends a prompt, the servers that needed attention then:
    /// the status line stops repeating them and names only new ones.
    /// Null until the first prompt.
    host_status_seen: ?mcp_menu.Seen = null,
    /// A prompt was sent: record what needs attention once servers finish
    /// starting.
    host_status_dismiss_requested: bool = false,
    host_menu_tools_arena: ?std.heap.ArenaAllocator = null,
    /// Counts tool loads, so one for a server no longer open is dropped.
    host_menu_load: usize = 0,
    /// How the open server stood when its tools last loaded; a change, such
    /// as finishing a login, loads them again.
    host_menu_loaded: ?MenuLoadedAs = null,
    /// `/mcp` commands and menu tool loads still running, and the flag that
    /// ends them on quit.
    host_verbs: std.atomic.Value(usize) = .init(0),
    host_closing: std.atomic.Value(bool) = .init(false),
    /// Set by process-exit teardown before it joins a pending reload, so the
    /// reload discards its candidate runtime without grace or session DELETEs.
    process_exiting: std.atomic.Value(bool) = .init(false),
    /// Whether the startup notice for held project MCP servers has been checked.
    trust_line_checked: bool = false,
    changed_notice_sig: u64 = 0,

    /// Loads the host at startup with `load`, which reloads use too. The host's
    /// lifecycle is modeled in `tests/tla/mcp_host/HostLifecycle.tla`.
    pub fn loadHost(
        self: *State,
        load: mcp_host.LoadFn,
        alloc: Allocator,
        home: ?[]const u8,
        workspace_root: []const u8,
        registry: tool_dispatch.Registry,
        questions: elicitation.Capabilities,
    ) !void {
        self.host_load = load;
        self.host_questions = questions;
        if (self.host_sink == null) {
            const sink = try std.heap.c_allocator.create(HostSink);
            sink.* = .{};
            self.host_sink = sink;
        }
        // Read before the load, for a load that stamps nothing, so a change
        // between the two loads again at the next check.
        self.host_config_stamp = configStamp(alloc, home, workspace_root);
        // The stamp of what the load read, also when it then failed on it.
        var read: ?u64 = null;
        defer if (read) |stamp| {
            self.host_config_stamp = stamp;
        };
        const next = try load(alloc, workspace_root, registry, .{ .questions = questions, .notify = self.host_sink.?.notify(), .slash_commands = true, .read_stamp = &read });
        self.replaceHost(next);
        self.warnChangedServers(next);
    }

    const RefreshCheck = enum {
        /// Only a change a `/mcp` command made, or the one more reload a
        /// change during the last one asked for.
        requested,
        /// Also the config files, for a change made outside this session:
        /// `fx mcp add` in a shell, an edit, or another fx. A person asked
        /// for MCP, such as with `/mcp`, so the reload changes the host at
        /// once, even while a turn runs.
        files,
        /// The config files, before a prompt while no turn runs. The prompt
        /// waits for the reload until a limit (`input_submit_runtime`), and
        /// a reload it started changes the host only while no turn runs
        /// (`gateReload`), so a prompt that stops waiting goes with the
        /// servers fx has, and the change comes after its turn.
        prompt,
    };

    /// On the UI thread: starts a reload of the config when a `/mcp` command
    /// changed it, or, with `.files` and `.prompt`, when the config files
    /// changed since the last reload started. The reload runs off this
    /// thread so the input loop never waits on disk reads, and `takeReload`
    /// takes its outcome on a later pass. A change
    /// while one runs makes one more run after it. True when a reload started
    /// or will run once more. A load that fails keeps the current servers and
    /// says so once per change, since the stamp read for it is kept.
    pub fn refreshHost(
        self: *State,
        alloc: Allocator,
        home: ?[]const u8,
        workspace_root: []const u8,
        registry: tool_dispatch.Registry,
        check: RefreshCheck,
    ) bool {
        if (self.host_load == null) return false;
        const requested = self.takeHostReload();
        const due = self.host_reload_due;
        self.host_reload_due = null;
        if (!requested and due == null and check == .requested) return false;
        const now = requested or check == .files;
        // A person asked for MCP, so a reload a prompt started may change the host now.
        if (now) self.host_reload.changeNow();
        // Read before the reload reads the files, as in `loadHost`.
        const stamp = configStamp(alloc, home, workspace_root);
        if (!requested and due == null) if (self.host_config_stamp) |last| if (last == stamp) return false;
        self.host_config_stamp = stamp;
        const changes: mcp_reload_job.Changes = if (now or due == .now) .now else .between_turns;
        if (self.host_reload.running()) {
            // The running reload may have read the files before this change.
            self.host_reload_again = if (changes == .now or self.host_reload_again == .now) .now else .between_turns;
            debug_trace.logf("mcp", "MCP config changed while it reloads; it reloads again after", .{});
            return true;
        }
        const reason = if (requested) "mcp_command" else if (due != null) "changed_during_reload" else "config_files_changed";
        debug_trace.logf("mcp", "MCP config reload started reason={s} changes={s}", .{ reason, @tagName(changes) });
        self.startReload(alloc, workspace_root, registry, changes);
        return true;
    }

    /// `wake` wakes the terminal's loop, so a reload that ends lands at its
    /// next pass, not at its next idle poll. Called on the reload's task.
    pub fn wakeLoopOnReload(self: *State, wake: *const fn () void) void {
        self.host_reload.wake = wake;
    }

    /// On the UI thread, each pass: a reload a prompt started may change
    /// the host only while no turn of any agent runs.
    pub fn gateReload(self: *State, no_turn: bool) void {
        self.host_reload.gate(no_turn);
    }

    /// Starts the reload task, leasing the current host for it. A reload that
    /// cannot start, or none once exit began, counts as one that landed at
    /// once, so no `/mcp` command waits for it.
    fn startReload(self: *State, alloc: Allocator, workspace_root: []const u8, registry: tool_dispatch.Registry, changes: mcp_reload_job.Changes) void {
        self.host_reloads_started +%= 1;
        if (self.host_reload.stopped) return self.noteReloadLanded();
        const load = self.host_load orelse return self.noteReloadLanded();
        const sink = self.host_sink orelse return self.noteReloadLanded();
        const lease = self.leaseHost();
        self.host_reload.start(alloc, .{
            .load = load,
            .workspace_root = workspace_root,
            .registry = registry,
            .extras = .{ .questions = self.host_questions, .notify = sink.notify(), .slash_commands = true, .reuse = if (lease) |l| l.host else null },
            .changes = changes,
        }) catch |err| {
            if (lease) |l| l.deinit();
            debug_trace.logf("mcp", "MCP reload not started err={t}", .{err});
            self.pushReloadFailure(err);
            return self.noteReloadLanded();
        };
        self.host_reload_lease = lease;
    }

    /// Counts a reload as landed, and wakes the `/mcp` commands that wait for it.
    fn noteReloadLanded(self: *State) void {
        _ = self.host_reloads_landed.fetchAdd(1, .acq_rel);
        io_mod.getIo().futexWake(u32, &self.host_reloads_landed.raw, std.math.maxInt(u32));
    }

    /// Whether a reload runs, for the `/mcp` menu.
    pub fn reloading(self: *const State) bool {
        return self.host_reload.running();
    }

    /// Whether a reload runs or one more is due, which a waiting prompt
    /// waits for. A prompt never starts a second reload: it waits for the
    /// one that runs, and the one more a change during it asked for.
    pub fn reloadPending(self: *const State) bool {
        return self.host_reload.running() or self.host_reload_due != null or self.host_reload_again != null;
    }

    /// Right before a prompt's turn starts while a reload runs: the reload
    /// changes the host after the turn, and its read and any change after
    /// it still load. False while it is changing the host, so the prompt
    /// waits for that.
    pub fn holdReloadPastTurn(self: *State) bool {
        return self.host_reload.closeForTurn();
    }

    /// On the UI thread, each pass of the loop: takes a reload that ended.
    /// The reload took the config in place, so only a server whose config
    /// changed restarts; a new host comes only when there was none, or the
    /// last server went, and calls still using an old one finish on it. A
    /// change that came while it ran makes the next check start one more
    /// (`host_reload_due`). True when one ended.
    pub fn takeReload(self: *State) bool {
        const outcome = self.host_reload.finished() orelse return false;
        // The stamp of what the reload read: a change since it read a file, even one back to the files as the
        // check saw them, loads at the next check. A cancelled reload changed no host, so it keeps no stamp.
        if (outcome != .cancelled) if (self.host_reload.readStamp()) |stamp| {
            self.host_config_stamp = stamp;
        };
        const finished_wait = input_loop_guard.beginFinishedWait(self.host_reload.finished() != null);
        self.host_reload.finish();
        finished_wait.end();
        self.applyReload(outcome, .start_servers);
        self.hostChanged();
        self.host_reload_due = self.host_reload_again;
        self.host_reload_again = null;
        return true;
    }

    /// The host's servers changed: every view built from them is out of
    /// date, so the next refresh of each rebuilds it at once, not after the
    /// wait between its rebuilds. The caller rebuilds them in the same
    /// pass (`refreshViews`).
    fn hostChanged(self: *State) void {
        self.host_status_at_ms = 0;
        self.host_menu_at_ms = 0;
        self.host_completion_at_ms = 0;
    }

    fn applyReload(self: *State, outcome: mcp_reload_job.Outcome, servers: enum { start_servers, at_exit }) void {
        const lease = self.host_reload_lease;
        self.host_reload_lease = null;
        defer {
            if (lease) |l| l.deinit();
            self.noteReloadLanded();
        }
        const current = if (lease) |l| l.host else null;
        debug_trace.logf("mcp", "MCP config reload applied outcome={s}", .{@tagName(outcome)});
        switch (outcome) {
            .loaded => |next| {
                // At exit a new host is still taken, so the exit stops it with the rest.
                if (next != current) self.replaceHost(next);
                if (servers == .start_servers) self.warnChangedServers(next);
                // A host reloaded in place checks its new config itself (`Runtime.checkCommands`); a new one starts
                // unchecked.
                if (servers == .start_servers and next != current and self.commands_checked) self.checkHostCommands();
                // Before the first use it starts them (`noteFirstUse`).
                if (servers == .start_servers and self.used) self.startUnlistedServers();
            },
            .failed => |err| {
                debug_trace.logf("mcp", "MCP reload failed err={t}", .{err});
                self.pushReloadFailure(err);
            },
            .cancelled => {},
        }
    }

    noinline fn warnChangedServers(self: *State, host: ?*mcp_host.Host) void {
        const servers = if (host) |h| h.runtime.servers() else &.{};
        var sig: u64 = 0;
        for (servers) |*s| if (s.approval_changed) {
            sig +%= s.fingerprint;
        };
        if (sig == self.changed_notice_sig) return;
        self.changed_notice_sig = sig;
        const sink = self.host_sink orelse return;
        for (servers) |*s| if (s.approval_changed) {
            sink.push(mcp_verbs.formatChangedServer(std.heap.c_allocator, s.name) catch continue, true);
        };
    }

    fn pushReloadFailure(self: *State, err: anyerror) void {
        const sink = self.host_sink orelse return;
        sink.push(std.heap.c_allocator.print("The MCP config changed, but fx couldn't load it: {s}. Your current servers are still active.", .{mcp_verbs.describe(err)}) catch return, true);
    }

    /// Asks a running reload to stop, without waiting for it: exit calls it
    /// first, so the reload changes no host from then on. `destroyHost`
    /// awaits it.
    pub fn cancelReload(self: *State) void {
        self.host_reload.cancel();
    }

    /// Off the UI thread: waits until the reloads started before `started`
    /// counted them have landed, so a `/mcp` command finds a server that a
    /// change outside the session added. Exit ends the wait (`host_closing`).
    fn waitForReloads(self: *State, started: u32) void {
        const io = io_mod.getIo();
        while (true) {
            const landed = self.host_reloads_landed.load(.acquire);
            if (landed -% started < 1 << 31) return;
            if (self.host_closing.load(.acquire)) return;
            io.futexWaitTimeout(u32, &self.host_reloads_landed.raw, landed, .{ .duration = .{ .raw = .fromMilliseconds(reload_wait_poll_ms), .clock = .awake } }) catch return;
        }
    }

    pub fn hostStatusText(self: *const State) []const u8 {
        return self.host_status_buf[0..self.host_status_len];
    }

    /// When the status line's MCP text last changed to say something, in milliseconds.
    pub fn hostStatusSaidMs(self: *const State) i64 {
        return self.host_status_said_ms;
    }

    /// Rebuilds the status line's MCP text, at most every 250 ms since
    /// servers change on their own, or at once when a sign-in or login notice
    /// marked it dirty; true when it changed. The text lives in
    /// the hint row, which is one row whatever it says, so a change never
    /// moves the footer (`src/ui/resize_tests.zig` "the MCP status line that
    /// names a server needing attention goes from a full screen and leaves the
    /// composer on the bottom row").
    fn refreshHostStatus(self: *State, now_ms: i64) bool {
        const dirty = if (self.host_sink) |sink| sink.status_dirty.swap(false, .acq_rel) else false;
        if (!dirty and self.host_status_at_ms != 0 and now_ms - self.host_status_at_ms < 250) return false;
        self.host_status_at_ms = now_ms;
        var next: [120]u8 = undefined;
        const text = self.hostStatusLine(&next, now_ms);
        if (std.mem.eql(u8, text, self.hostStatusText())) return false;
        @memcpy(self.host_status_buf[0..text.len], text);
        self.host_status_len = text.len;
        if (text.len > 0) self.host_status_said_ms = now_ms;
        return true;
    }

    /// The status line's MCP text, from the servers' statuses now: what
    /// needs the user. A server that only connects needs nothing, so the line
    /// says nothing of it (`tests/tla/mcp_host/HostLifecycle.tla`
    /// `RefreshQuietWhileConnecting`).
    fn hostStatusLine(self: *State, buf: []u8, now_ms: i64) []const u8 {
        const sink = self.host_sink orelse return "";
        const lease = self.leaseHost() orelse return "";
        defer lease.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // The status line never shows sign-in state, so it doesn't wait for it.
        const statuses = lease.host.runtime.statusesNow(a) catch return "";
        sink.mutex.lockUncancelable(io_mod.getIo());
        const news: ?[]const u8 = if (sink.news) |text|
            (if (now_ms - sink.news_at_ms < mcp_menu.news_ms) a.dupe(u8, text) catch null else null)
        else
            null;
        const signing_in: ?[]const u8 = if (sink.sign_in) |waiting|
            a.dupe(u8, waiting[0 .. std.mem.findScalar(u8, waiting, 0) orelse waiting.len]) catch null
        else
            null;
        sink.mutex.unlock(io_mod.getIo());
        // While servers start, what needs the user waits so the count shows
        // once, not climbing; sign-in news still shows at once.
        if (self.host_started_ms != 0 and !mcp_menu.startupSettled(statuses, now_ms - self.host_started_ms))
            return mcp_menu.statusLine(buf, &.{}, signing_in, news, 0);
        if (self.host_status_dismiss_requested) {
            var seen: mcp_menu.Seen = .{};
            seen.record(statuses);
            self.host_status_seen = seen;
            self.host_status_dismiss_requested = false;
        }
        // After a prompt, what the user already saw stays in /mcp.
        if (self.host_status_seen) |*seen| {
            const fresh = a.alloc(std.meta.Elem(@TypeOf(statuses)), statuses.len) catch return "";
            return mcp_menu.statusLine(buf, mcp_menu.unseen(statuses, seen, fresh), signing_in, news, 0);
        }
        return mcp_menu.statusLine(buf, statuses, signing_in, news, lease.host.notesCount());
    }

    /// The user sent a prompt: what needs attention now has been seen, so the
    /// status line clears it and speaks up only about new problems. It is
    /// recorded at once, before the servers this prompt starts can fail
    /// (`noteFirstUse`), so a server that fails then is a new problem.
    /// When the statuses can't be read now, the next refresh records them.
    pub fn dismissHostStatus(self: *State) void {
        // The next refresh shows the change instead of waiting its turn.
        self.host_status_at_ms = 0;
        const lease = self.leaseHost() orelse return;
        defer lease.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        const statuses = lease.host.runtime.statusesNow(arena.allocator()) catch {
            self.host_status_dismiss_requested = true;
            return;
        };
        var seen: mcp_menu.Seen = .{};
        seen.record(statuses);
        self.host_status_seen = seen;
        self.host_status_dismiss_requested = false;
    }

    /// The person's first prompt or `/mcp` command of the session: starts
    /// every server whose tool names fx holds none of, so the model gets them
    /// for the next prompt and `/mcp` shows how each stands. A launch starts
    /// no server, and a server whose names fx kept waits until something
    /// needs it (`tests/tla/mcp_host/HostLifecycle.tla` `QuietLaunch`,
    /// `UnlistedStartedAfterUse`).
    pub fn noteFirstUse(self: *State) void {
        if (self.used) return;
        self.used = true;
        self.startUnlistedServers();
    }

    /// Starts, in the background, every server whose tool names fx holds none
    /// of (`Runtime.prepareUnlisted`). Nothing waits: the host's own thread
    /// connects them, and quitting still signals them all at once.
    fn startUnlistedServers(self: *State) void {
        const lease = self.leaseHost() orelse return;
        defer lease.deinit();
        self.host_started_ms = io_mod.milliTimestamp();
        lease.host.runtime.prepareUnlisted() catch |err| {
            debug_trace.logf("mcp", "MCP servers not started in the background err={t}", .{err});
        };
    }

    /// After the first frame: the host reads, on its own thread, whether
    /// each stdio server's command names a program, so the status line names
    /// one that would fail before a prompt starts it. It reads only the file
    /// system and starts no process, and nothing here waits for it
    /// (`Runtime.checkCommands`).
    pub fn checkHostCommands(self: *State) void {
        self.commands_checked = true;
        const lease = self.leaseHost() orelse return;
        defer lease.deinit();
        lease.host.runtime.checkCommands() catch |err| {
            debug_trace.logf("mcp", "MCP commands not checked err={t}", .{err});
        };
    }

    const HostLease = struct {
        state: *State,
        host: *mcp_host.Host,

        pub fn deinit(l: HostLease) void {
            l.state.releaseHost(l.host);
        }
    };

    /// The current host, kept alive until the lease ends even if a reload
    /// replaces it.
    pub fn leaseHost(self: *State) ?HostLease {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        defer self.host_mutex.unlock(io_mod.getIo());
        const h = self.host orelse return null;
        h.leases += 1;
        return .{ .state = self, .host = h };
    }

    /// Of `names`, the ones a listed tool has as its permission name and not
    /// as its alias (`Catalog.permissionOnlyNames`), for the warning
    /// `/permissions` gives about an exact allow of one. In `alloc`, which
    /// should be an arena; empty when there is no host.
    pub fn permissionOnlyNames(self: *State, alloc: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
        const lease = self.leaseHost() orelse return &.{};
        defer lease.deinit();
        return lease.host.catalog.permissionOnlyNames(alloc, names);
    }

    /// The permission names of the tools the catalog has listed, for the
    /// warnings `/permissions` gives about rules that name an MCP tool the way
    /// an older fx did. In `alloc`, which should be an arena; empty when there
    /// is no host.
    pub fn permissionNames(self: *State, alloc: Allocator) Allocator.Error![]const []const u8 {
        const lease = self.leaseHost() orelse return &.{};
        defer lease.deinit();
        return lease.host.catalog.permissionNames(alloc);
    }

    /// Who serves the MCP tool `name` (`Catalog.toolIdentity`), copied into
    /// `alloc`; null when there is no host or no loaded list has it.
    pub fn toolIdentity(self: *State, alloc: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        const lease = self.leaseHost() orelse return null;
        defer lease.deinit();
        return lease.host.catalog.toolIdentity(alloc, name);
    }

    /// Every configured server's status, copied into `alloc`, without
    /// waiting for saved logins to be read, for the startup notice, which
    /// must not wait for the Keychain and shows no login: until they are,
    /// every server reads as signed out. Null when there is no host.
    pub fn hostStatusesNow(self: *State, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        const lease = self.leaseHost() orelse return null;
        defer lease.deinit();
        return try lease.host.runtime.statusesNow(alloc);
    }

    /// `hostStatusesNow` for `/trace` and the crash report, with whether the
    /// host had read the saved logins first: until it has, each server reads
    /// as signed out, which a report must not state as fact. Neither waits
    /// for the read. Null when there is no host.
    pub fn hostStatusesForReport(self: *State, alloc: Allocator) Allocator.Error!?ReportStatuses {
        const lease = self.leaseHost() orelse return null;
        defer lease.deinit();
        // Read before the copy, under the same lease: the owner sets it only
        // after it published the statuses with the saved logins.
        const saved_logins_read = lease.host.runtime.credentials_restored.isSet();
        return .{ .statuses = try lease.host.runtime.statusesNow(alloc), .saved_logins_read = saved_logins_read };
    }

    fn releaseHost(self: *State, h: *mcp_host.Host) void {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        h.leases -= 1;
        const last = h.retired and h.leases == 0;
        self.host_mutex.unlock(io_mod.getIo());
        if (last) h.stop();
    }

    /// Swaps in `next` on the UI thread. Calls still using the old host
    /// finish on it; it goes with its last lease, its servers stopping in the
    /// background, and until then `next` starts no server.
    fn replaceHost(self: *State, next: ?*mcp_host.Host) void {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        const old = self.host;
        // Before anyone can lease `next`.
        if (old) |h| h.retire();
        self.host = next;
        const unused = if (old) |h| unused: {
            h.retired = true;
            break :unused h.leases == 0;
        } else false;
        self.host_mutex.unlock(io_mod.getIo());
        // Its servers haven't reported in yet: the status line waits for them.
        if (next != null) self.host_started_ms = io_mod.milliTimestamp();
        if (unused) old.?.stop();
    }

    fn destroyHost(self: *State) void {
        self.host_closing.store(true, .release);
        // First, so the reload changes no host while the servers stop: the
        // cancel ends any in-flight read wait.
        if (self.host_reload.cancelAndAwait()) |outcome| self.applyReload(outcome, .at_exit);
        // The sign-in `/mcp add` started holds a lease on the host: it ends before the host goes.
        self.cancelSignIn();
        if (self.process_exiting.load(.acquire)) {
            // Nothing is waited for: the servers get
            // SIGTERM, and the host and `/mcp` threads are left to the
            // exiting process.
            mcp_host.signalServersForExit();
            return;
        }
        // `/mcp` commands still running end first, so none outlives the state.
        self.closeHostMenu();
        var waited: usize = 0;
        while (self.host_verbs.load(.acquire) > 0 and waited < 500) : (waited += 1) io_mod.sleep(10 * std.time.ns_per_ms);
        if (self.host_verbs.load(.acquire) > 0) debug_trace.logf("mcp", "MCP commands still running at exit count={d}", .{self.host_verbs.load(.acquire)});
        self.replaceHost(null);
        // The retired hosts' servers notify the sink until they're gone.
        mcp_host.waitRetired();
        if (self.host_completion_arena) |*arena| arena.deinit();
        self.host_completion_arena = null;
        self.host_completion = &.{};
        // No host is left to notify, and no `/mcp` thread to push.
        if (self.host_sink) |sink| {
            sink.deinit();
            std.heap.c_allocator.destroy(sink);
            self.host_sink = null;
        }
    }

    pub const HostNotice = struct { text: []u8, warning: bool };

    /// What the host and `/mcp` threads have to say, until the UI thread
    /// takes it. Everything in it is from `std.heap.c_allocator`.
    const HostSink = struct {
        mutex: std.Io.Mutex = .init,
        notices: std.ArrayList(HostNotice) = .empty,
        /// Servers whose sign-in was typed as `/mcp login NAME`: its outcome
        /// goes in the transcript, like other typed commands' output.
        typed: std.ArrayList([]u8) = .empty,
        /// Any other sign-in's outcome, for the status line, and when it came.
        news: ?[]u8 = null,
        news_at_ms: i64 = 0,
        /// Set on the host thread when a sign-in or login notice changes what
        /// the status line shows, so `refreshHostStatus` rebuilds on the next
        /// pass instead of waiting out its 250 ms throttle.
        status_dirty: std.atomic.Value(bool) = .init(false),
        /// The menu's tool load still running, so leaving the server cancels
        /// it, and the last one finished, until the UI thread takes it.
        menu_job: ?*MenuToolsJob = null,
        menu_tools: ?MenuTools = null,
        /// The sign-in waiting for the browser, as its server, a 0 byte, and
        /// its address, so the menu can say so. Owned; the next one replaces it.
        sign_in: ?[]u8 = null,
        /// The server `/mcp add` just added, to sign in to once the host has
        /// loaded it and it asks for a login (`State.signInAfterAdd`). Owned.
        sign_in_when_loaded: ?[]u8 = null,

        fn deinit(sink: *HostSink) void {
            if (sink.menu_tools) |*done| done.arena.deinit();
            if (sink.sign_in) |waiting| std.heap.c_allocator.free(waiting);
            if (sink.sign_in_when_loaded) |name| std.heap.c_allocator.free(name);
            for (sink.notices.items) |n| std.heap.c_allocator.free(n.text);
            sink.notices.deinit(std.heap.c_allocator);
            for (sink.typed.items) |name| std.heap.c_allocator.free(name);
            sink.typed.deinit(std.heap.c_allocator);
            if (sink.news) |text| std.heap.c_allocator.free(text);
        }

        fn notify(sink: *HostSink) mcp_host.Notify {
            return .{ .context = sink, .notice = onNotice };
        }

        /// On the host's owner thread: what a login or a call needs the user to hear.
        fn onNotice(context: *anyopaque, notice: mcp_host.Notice) void {
            const sink: *HostSink = @ptrCast(@alignCast(context));
            const a = std.heap.c_allocator;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const aa = arena.allocator();
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            switch (notice) {
                .authorize => |n| {
                    sink.waitForSignIn(n.server, n.url);
                    sink.status_dirty.store(true, .release);
                    // The menu shows the address; a typed login links it.
                    if (!sink.isTyped(n.server)) return;
                    sink.pushLocked(signInText(a, aa, n.server, n.url) catch return, false);
                },
                .signed_in => |server| {
                    sink.endSignIn(server);
                    sink.report(server, a.print("Signed in to {s}.", .{safeText(aa, server, 160)}) catch return, false);
                    sink.status_dirty.store(true, .release);
                },
                // The login is kept, but the request that checks it got no answer about the token.
                .signed_in_unchecked => |server| {
                    sink.endSignIn(server);
                    sink.report(server, a.print("Signed in to {s}, but fx couldn't check the login with it.", .{safeText(aa, server, 160)}) catch return, false);
                    sink.status_dirty.store(true, .release);
                },
                // A refusal carries the server's own error, which can run past 240.
                .sign_in_failed => |n| {
                    sink.endSignIn(n.server);
                    sink.report(n.server, a.print("Couldn't sign in to {s}: {s}.", .{ safeText(aa, n.server, 160), safeText(aa, n.reason, login_words.max_failure_bytes) }) catch return, true);
                    sink.status_dirty.store(true, .release);
                },
                // The status line says so for as long as it's true.
                .needs_login => sink.status_dirty.store(true, .release),
                // A login the shell held dropped: the transcript says so once, with the step to log
                // in again, and the status line keeps its hint until it's fixed (`mcp_menu.unseen`).
                .login_dropped => |n| {
                    sink.status_dirty.store(true, .release);
                    const at = if (n.reason.at_ms) |ms| local_time.local(ms) else null;
                    const words = (login_words.droppedNotice(aa, n.server, n.reason, at) catch return) orelse return;
                    sink.pushLocked(a.dupe(u8, words) catch return, true);
                },
                .not_saved => |n| {
                    const server = safeText(aa, n.server, 160);
                    const text = a.print("Couldn't save {s}'s new login: {s}. It keeps working here, but after a restart {s} needs a login again.", .{ server, safeText(aa, n.reason, 240), server }) catch return;
                    sink.pushLocked(text, true);
                },
                .tool_left_out => |n| {
                    const text = a.print("fx left out {s}'s tool {s}: the name fx would give it already names another tool, so the model can't use it.", .{ safeText(aa, n.server, 160), safeText(aa, n.tool, 160) }) catch return;
                    sink.pushLocked(text, true);
                },
            }
        }

        /// A sign-in's outcome: the transcript for a typed one, else the
        /// status line's news. Takes `text`; locked by the caller.
        fn report(sink: *HostSink, server: []const u8, text: []u8, warning: bool) void {
            if (sink.untype(server)) return sink.pushLocked(text, warning);
            if (sink.news) |old| std.heap.c_allocator.free(old);
            sink.news = text;
            sink.news_at_ms = io_mod.milliTimestamp();
        }

        /// On the UI thread, for `/mcp login NAME` typed in the shell.
        fn markTyped(sink: *HostSink, server: []const u8) void {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.isTyped(server)) return;
            const a = std.heap.c_allocator;
            // Out of memory, its outcome goes to the status line instead.
            const name = a.dupe(u8, server) catch return;
            sink.typed.append(a, name) catch a.free(name);
        }

        fn isTyped(sink: *const HostSink, server: []const u8) bool {
            for (sink.typed.items) |name| if (std.mem.eql(u8, name, server)) return true;
            return false;
        }

        fn untype(sink: *HostSink, server: []const u8) bool {
            for (sink.typed.items, 0..) |name, i| if (std.mem.eql(u8, name, server)) {
                std.heap.c_allocator.free(sink.typed.swapRemove(i));
                return true;
            };
            return false;
        }

        /// Locked by the caller. Out of memory, the menu just doesn't say it waits.
        fn waitForSignIn(sink: *HostSink, server: []const u8, url: []const u8) void {
            const a = std.heap.c_allocator;
            const next = std.mem.concat(a, u8, &.{ server, "\x00", url }) catch null;
            if (sink.sign_in) |old| a.free(old);
            sink.sign_in = next;
        }

        /// Locked by the caller.
        fn endSignIn(sink: *HostSink, server: []const u8) void {
            const waiting = sink.sign_in orelse return;
            const end = std.mem.findScalar(u8, waiting, 0) orelse waiting.len;
            if (!std.mem.eql(u8, waiting[0..end], server)) return;
            std.heap.c_allocator.free(waiting);
            sink.sign_in = null;
        }

        /// Test only: as `/mcp add` names the server it added to sign in to once loaded.
        fn signInWhenLoadedForTest(sink: *HostSink, name: []const u8) void {
            comptime std.debug.assert(@import("builtin").is_test);
            const copy = std.heap.c_allocator.dupe(u8, name) catch @panic("out of memory");
            sink.keepSignInWhenLoaded(copy);
        }

        /// The sign-in after `/mcp add` did not start: the transcript says so, and its outcome is no longer typed.
        fn signInNotStarted(sink: *HostSink, name: []const u8, err: anyerror) void {
            debug_trace.logf("mcp", "MCP sign-in after add failed server={s} err={t}", .{ name, err });
            sink.mutex.lockUncancelable(io_mod.getIo());
            _ = sink.untype(name);
            sink.mutex.unlock(io_mod.getIo());
            sink.push(std.heap.c_allocator.print("Couldn't start signing in to {s}. Try /mcp login {s}.", .{ name, name }) catch return, true);
        }

        /// Puts back the sign-in `State.signInAfterAdd` still waits on,
        /// unless `/mcp add` named another server meanwhile. Takes `name`.
        fn keepSignInWhenLoaded(sink: *HostSink, name: []u8) void {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.sign_in_when_loaded == null) {
                sink.sign_in_when_loaded = name;
                return;
            }
            debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=another server was added", .{name});
            std.heap.c_allocator.free(name);
        }

        /// Takes ownership of `text`.
        fn push(sink: *HostSink, text: []u8, warning: bool) void {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            sink.pushLocked(text, warning);
        }

        fn pushLocked(sink: *HostSink, text: []u8, warning: bool) void {
            sink.notices.append(std.heap.c_allocator, .{ .text = text, .warning = warning }) catch {
                debug_trace.logf("mcp", "MCP notice dropped: out of memory", .{});
                std.heap.c_allocator.free(text);
            };
        }

        /// The parameters of the typed login's link.
        const sign_in_link_params = "id=fx-mcp-sign-in";

        fn safeText(arena: Allocator, raw: []const u8, max: usize) []const u8 {
            return (text_utils.encodeTerminalSafeInline(arena, raw, max) catch return "?").bytes;
        }

        /// What a typed login says once its address comes, owned by `alloc`:
        /// a link to it, or, when it can't be a link target or its link is
        /// longer than a terminal grid reads (`vt_emulator.linkFits`), the
        /// address itself made safe, to copy.
        fn signInText(alloc: Allocator, arena: Allocator, server: []const u8, url: []const u8) ![]u8 {
            const name = safeText(arena, server, 160);
            if (text_utils.isLinkTarget(url) and vt_emulator.linkFits(sign_in_link_params, url))
                return alloc.print("Sign in to {s} in your browser. Didn't open? \x1b]8;" ++ sign_in_link_params ++ ";{s}\x1b\\" ++ mcp_menu.sign_in_link_label ++ "\x1b]8;;\x1b\\.", .{ name, url });
            return alloc.print("Sign in to {s} in your browser. If it didn't open, go to:\n  {s}", .{ name, safeText(arena, url, mcp_menu.max_sign_in_text_bytes) });
        }
    };

    /// From any thread: a warning for the UI's notice row. Copies `text`.
    pub fn addHostWarning(self: *State, text: []const u8) void {
        const sink = self.host_sink orelse {
            debug_trace.logf("mcp", "MCP warning dropped: no host sink", .{});
            return;
        };
        const copy = std.heap.c_allocator.dupe(u8, text) catch {
            debug_trace.logf("mcp", "MCP warning dropped: out of memory", .{});
            return;
        };
        sink.push(copy, true);
    }

    /// The notices waiting for the UI, owned by `std.heap.c_allocator`.
    pub fn takeHostNotices(self: *State) []HostNotice {
        const sink = self.host_sink orelse return &.{};
        sink.mutex.lockUncancelable(io_mod.getIo());
        defer sink.mutex.unlock(io_mod.getIo());
        return sink.notices.toOwnedSlice(std.heap.c_allocator) catch &.{};
    }

    const verb_completions = [_]command_specs.ArgumentCompletion{
        .{ .full = "/mcp list", .description = "configured servers" },
        .{ .full = "/mcp show", .description = "connect to a server and list its tools" },
        .{ .full = "/mcp add", .description = "add a server" },
        .{ .full = "/mcp remove", .description = "remove a server and its login" },
        .{ .full = "/mcp login", .description = "sign in to an HTTP server" },
        .{ .full = "/mcp logout", .description = "sign out of an HTTP server" },
        .{ .full = "/mcp approve", .description = "approve a project server" },
        .{ .full = "/mcp reject", .description = "reject a project server" },
    };

    /// On the UI thread: what `/mcp` completes, from the host's current
    /// status. Rebuilt at most twice a second; true when its rows changed.
    fn refreshCompletion(self: *State, now_ms: i64) bool {
        if (self.host_sink == null) return false;
        if (self.host_completion.len > 0 and self.host_completion_at_ms != 0 and now_ms - self.host_completion_at_ms < 500) return false;
        self.host_completion_at_ms = now_ms;
        var next: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        const entries = self.buildCompletion(next.allocator()) catch {
            next.deinit();
            return false;
        };
        const changed = !sameCompletions(self.host_completion, entries);
        if (self.host_completion_arena) |*old| old.deinit();
        self.host_completion_arena = next;
        self.host_completion = entries;
        return changed;
    }

    fn sameCompletions(a: []const command_specs.ArgumentCompletion, b: []const command_specs.ArgumentCompletion) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (!std.mem.eql(u8, x.full, y.full) or x.select_description != y.select_description) return false;
            if ((x.description == null) != (y.description == null)) return false;
            if (x.description) |d| if (!std.mem.eql(u8, d, y.description.?)) return false;
        }
        return true;
    }

    /// On the UI thread, each pass: rebuilds every view built from the
    /// host that is due (what `/mcp` completes, the `/mcp` menu, and the
    /// status line). True when what any of them shows changed, so the
    /// caller paints the footer once (`App.refreshMcpHostViews`). Every
    /// view of the host is rebuilt only here, so none changes without a
    /// paint.
    pub fn refreshViews(self: *State, filter: []const u8, now_ms: i64) bool {
        const completion = self.refreshCompletion(now_ms);
        const menu = self.refreshHostMenu(filter, now_ms);
        const status = self.refreshHostStatus(now_ms);
        return completion or menu or status;
    }

    fn buildCompletion(self: *State, a: Allocator) ![]const command_specs.ArgumentCompletion {
        const lease = self.leaseHost() orelse return completionsFor(a, &.{});
        defer lease.deinit();
        // Rebuilt twice a second on the UI thread, so it doesn't wait for saved credentials.
        return completionsFor(a, try lease.host.runtime.statusesNow(a));
    }

    /// The verbs, then each verb's servers, every one described by its status row, as `/mcp` and `fx mcp list` say it.
    fn completionsFor(a: Allocator, statuses: []const mcp_host.Status) ![]const command_specs.ArgumentCompletion {
        var out: std.ArrayList(command_specs.ArgumentCompletion) = .empty;
        try out.appendSlice(a, &verb_completions);
        for (statuses) |status| {
            if (!mcp_verbs.isValidServerName(status.name)) continue;
            const description = try mcp_status_words.row(a, status);
            const applies = [_]struct { verb: []const u8, ok: bool }{
                .{ .verb = "show", .ok = true },
                .{ .verb = "remove", .ok = true },
                .{ .verb = "login", .ok = status.transport != .stdio },
                .{ .verb = "logout", .ok = status.transport != .stdio },
                .{ .verb = "approve", .ok = status.source == .workspace },
                .{ .verb = "reject", .ok = status.source == .workspace },
            };
            for (applies) |verb| if (verb.ok) try out.append(a, .{
                .full = try a.print("/mcp {s} {s}", .{ verb.verb, status.name }),
                .description = description,
            });
        }
        return out.items;
    }

    /// Whether a `/mcp` command changed the config since the last call.
    pub fn takeHostReload(self: *State) bool {
        return self.host_reload_requested.swap(false, .acq_rel);
    }

    /// Runs `/mcp ARGS` off the UI thread, since `show` may wait for a
    /// server; what it prints and any reload it asks for reach the UI through
    /// `takeHostNotices` and `takeHostReload`.
    pub fn runVerbs(self: *State, home: []const u8, workspace_root: []const u8, rest: []const u8) !void {
        const a = std.heap.c_allocator;
        var argv = command_lex.tokenize_argv(a, rest) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                const sink = self.host_sink orelse return;
                sink.push(try a.dupe(u8, "/mcp: that command line has an unmatched quote or a character fx doesn't take here."), true);
                return;
            },
        };
        defer argv.deinit(a);
        const args = try a.alloc([]const u8, argv.tokens.len);
        defer a.free(args);
        for (argv.tokens, args) |t, *arg| arg.* = t.value;
        if (self.host_sink) |sink| {
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            if (try typedLoginServer(arena.allocator(), args)) |server| sink.markTyped(server);
        }
        try self.startVerbs(home, workspace_root, .{ .args = args }, .transcript);
    }

    const VerbInput = union(enum) {
        args: []const []const u8,
        menu: mcp_menu.Run,
    };

    /// Where a `/mcp` command's report goes. A command typed in the
    /// composer prints it; a choice in the menu shows its result there, so
    /// only its warnings and errors print.
    const VerbReport = enum { transcript, warnings_only };

    /// Runs `/mcp` with `input` off the UI thread, like `runVerbs`.
    fn startVerbs(self: *State, home: []const u8, workspace_root: []const u8, input: VerbInput, report: VerbReport) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        const a = std.heap.c_allocator;
        const job = try a.create(VerbJob);
        errdefer a.destroy(job);
        job.* = .{
            .state = self,
            .report = report,
            .agent_is_fx = hooks_trust.refusedForAgent(io_mod.getenv("AI_AGENT")),
            .reloads_before = self.host_reloads_started +% @intFromBool(self.host_reload_again != null or self.host_reload_due != null),
        };
        errdefer job.free();
        switch (input) {
            .args => |args| {
                const owned = try a.alloc([]const u8, args.len);
                @memset(owned, "");
                job.input = .{ .args = owned };
                for (args, owned) |arg, *copy| copy.* = try a.dupe(u8, arg);
            },
            .menu => |item| {
                const server = try a.dupe(u8, item.server);
                job.input = .{ .menu = .{ .choice = item.choice, .server = server, .source = item.source, .expected = item.expected } };
            },
        }
        job.home = try a.dupe(u8, home);
        job.workspace_root = try a.dupe(u8, workspace_root);
        _ = self.host_verbs.fetchAdd(1, .acq_rel);
        errdefer _ = self.host_verbs.fetchSub(1, .acq_rel);
        const thread = try std.Thread.spawn(.{}, VerbJob.run, .{job});
        thread.detach();
    }

    const VerbJob = struct {
        state: *State,
        report: VerbReport,
        input: VerbInput = .{ .args = &.{} },
        home: []const u8 = "",
        workspace_root: []const u8 = "",
        /// Whether the job starts inside fx's own agent (`AI_AGENT=fx`). Read on the UI thread when the job starts.
        agent_is_fx: bool = false,
        /// The reloads started before the command, or due to start right
        /// after the one that runs (`host_reload_again`, `host_reload_due`);
        /// the command waits for them.
        reloads_before: u32 = 0,

        fn free(job: *VerbJob) void {
            const a = std.heap.c_allocator;
            switch (job.input) {
                .args => |args| {
                    for (args) |arg| a.free(arg);
                    a.free(args);
                },
                .menu => |item| a.free(item.server),
            }
            a.free(job.home);
            a.free(job.workspace_root);
        }

        fn run(job: *VerbJob) void {
            const a = std.heap.c_allocator;
            const self = job.state;
            defer {
                job.free();
                a.destroy(job);
                _ = self.host_verbs.fetchSub(1, .acq_rel);
            }
            // A change outside the session loads first, so `/mcp login NAME`
            // finds a server that `fx mcp add` added in a shell. This thread
            // waits for it, not the UI thread.
            self.waitForReloads(job.reloads_before);
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var err: std.Io.Writer.Allocating = .init(a);
            defer err.deinit();
            const ctx: mcp_verbs.Context = .{
                .gpa = a,
                .out = &out.writer,
                .err = &err.writer,
                .surface = .shell,
                .home = job.home,
                .workspace_root = job.workspace_root,
                .hosts = .{ .context = self, .get = getHost, .release = putHost, .changed = configChanged, .sign_in_when_loaded = signInWhenLoaded },
                .agent_is_fx = job.agent_is_fx,
                .cancel = &self.host_closing,
            };
            _ = switch (job.input) {
                .args => |args| mcp_verbs.run(ctx, args),
                .menu => |item| mcp_verbs.runCommand(ctx, mcp_verbs.menuCommand(item)),
            };
            const sink = self.host_sink orelse return;
            for ([_]*std.Io.Writer.Allocating{ &out, &err }, [_]bool{ false, true }) |w, warning| {
                if (!warning and job.report == .warnings_only) continue;
                const text = std.mem.trimEnd(u8, w.written(), "\n");
                if (text.len == 0) continue;
                sink.push(a.dupe(u8, text) catch continue, warning);
            }
        }

        fn getHost(context: *anyopaque, _: ?mcp_host.Notify) anyerror!?*mcp_host.Host {
            const self: *State = @ptrCast(@alignCast(context));
            return if (self.leaseHost()) |l| l.host else null;
        }

        fn putHost(context: *anyopaque, h: *mcp_host.Host) void {
            const self: *State = @ptrCast(@alignCast(context));
            self.releaseHost(h);
        }

        fn configChanged(context: *anyopaque) void {
            const self: *State = @ptrCast(@alignCast(context));
            self.host_reload_requested.store(true, .release);
        }

        fn signInWhenLoaded(context: *anyopaque, name: []const u8) void {
            const self: *State = @ptrCast(@alignCast(context));
            const sink = self.host_sink orelse return;
            const copy = std.heap.c_allocator.dupe(u8, name) catch {
                debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=out of memory", .{name});
                return;
            };
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.sign_in_when_loaded) |old| {
                debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=another server was added", .{old});
                std.heap.c_allocator.free(old);
            }
            sink.sign_in_when_loaded = copy;
        }
    };

    /// On the UI thread, after each reload check: once the host has loaded
    /// the server `/mcp add` added and it asks for a login, signs in the way
    /// a typed `/mcp login` does, so the address and the outcome reach the
    /// transcript. A server that loads without asking, is held, or is gone
    /// ends the wait; one still connecting keeps it. The login starts as a
    /// task (`app_mcp_sign_in_job.zig`), so this thread never waits for the
    /// host's owner thread, and a later pass takes its result.
    pub fn signInAfterAdd(self: *State) void {
        const sink = self.host_sink orelse return;
        // The sign-in under way ends first; a server added meanwhile waits for it.
        if (self.sign_in_job) |job| {
            if (!job.finished()) return;
            self.takeSignInAfterAdd(sink);
        }
        const name = take: {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            const name = sink.sign_in_when_loaded orelse return;
            sink.sign_in_when_loaded = null;
            break :take name;
        };
        var keep = false;
        defer if (keep) sink.keepSignInWhenLoaded(name) else std.heap.c_allocator.free(name);
        // The tick that loads the change hasn't come yet, or its reload runs.
        if (self.host_reload_requested.load(.acquire) or self.host_reload.running() or self.host_reload_due != null) {
            keep = true;
            return;
        }
        const lease = self.leaseHost() orelse return debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=no MCP host", .{name});
        defer lease.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        const statuses = lease.host.runtime.statusesNow(arena.allocator()) catch return debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=out of memory", .{name});
        const status = for (statuses) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=not in the loaded config", .{name});
        if (!status.needs_login) {
            keep = status.state == .idle or status.state == .connecting or status.state == .retrying;
            if (!keep) debug_trace.logf("mcp", "MCP sign-in after add not needed server={s} state={s}", .{ name, @tagName(status.state) });
            return;
        }
        // Its address and outcome go to the transcript, as a typed login's do.
        sink.markTyped(name);
        // The job keeps a lease of its own until its result is taken.
        const job_lease = self.leaseHost() orelse return sink.signInNotStarted(name, error.NoHost);
        const job_alloc = std.heap.c_allocator;
        const job_name = job_alloc.dupe(u8, name) catch |err| {
            job_lease.deinit();
            return sink.signInNotStarted(name, err);
        };
        self.sign_in_job = mcp_sign_in_job.Job.start(job_alloc, job_lease.host, job_name, mcp_verbs.canOpenBrowser(), self.host_reloads_landed.load(.acquire), self.host_reload.wake) catch |err| {
            job_alloc.free(job_name);
            job_lease.deinit();
            return sink.signInNotStarted(name, err);
        };
        self.sign_in_lease = job_lease;
    }

    /// Takes the finished sign-in's result. A reload that landed since it
    /// started, such as the one `/mcp remove` starts, makes the result stale,
    /// and it is dropped.
    fn takeSignInAfterAdd(self: *State, sink: *HostSink) void {
        const job = self.sign_in_job orelse return;
        self.sign_in_job = null;
        const result = job.result;
        const stale = self.host_reloads_landed.load(.acquire) != job.landed;
        const finished_wait = input_loop_guard.beginFinishedWait(job.finished());
        defer {
            if (self.sign_in_lease) |lease| lease.deinit();
            self.sign_in_lease = null;
            job.finish();
            finished_wait.end();
        }
        result catch |err| {
            if (stale) {
                debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} err={t} reason=the MCP config changed since", .{ job.name, err });
                sink.mutex.lockUncancelable(io_mod.getIo());
                _ = sink.untype(job.name);
                sink.mutex.unlock(io_mod.getIo());
                return;
            }
            sink.signInNotStarted(job.name, err);
        };
    }

    /// At exit: a sign-in still queued at the owner ends without starting,
    /// and nothing of it runs after this.
    fn cancelSignIn(self: *State) void {
        const job = self.sign_in_job orelse return;
        self.sign_in_job = null;
        job.cancelAndFinish();
        if (self.sign_in_lease) |lease| lease.deinit();
        self.sign_in_lease = null;
    }

    pub fn hostMenuActive(self: *const State) bool {
        return self.host_menu.active;
    }

    /// Whether the open menu shows its server list, where Esc closes it,
    /// and not a server's screen, where Esc goes back to the list.
    pub fn hostMenuOnList(self: *const State) bool {
        return self.host_menu.screen == .list;
    }

    pub fn openHostMenu(self: *State) void {
        self.closeHostMenu();
        mcp_menu.open(&self.host_menu);
        _ = self.refreshHostMenu("", io_mod.milliTimestamp());
    }

    /// Each screen keeps its own filter in the composer: opening a server
    /// starts its tool filter empty, and going back brings the list's back.
    pub fn swapHostMenuFilter(self: *State, was: mcp_menu.Screen, alloc: Allocator, composer: *editor_state.State) Allocator.Error!void {
        if (!self.host_menu.active) return;
        if (was == .list and self.host_menu.screen == .server) {
            self.host_menu.keepListFilter(composer.input.items);
            composer.clearRetainingCapacity();
        } else if (was != .list and self.host_menu.screen == .list) {
            try composer.setText(alloc, self.host_menu.listFilter());
        }
    }

    /// The lines the menu's server screen draws below its title.
    pub fn fitHostMenuWindow(self: *State, window: usize) void {
        self.host_menu.window = window;
    }

    /// The composer changed: on a server's screen, that's its tool filter.
    pub fn hostMenuFilterChanged(self: *State, filter: []const u8) void {
        if (!self.host_menu.active or self.host_menu.screen != .server) return;
        const view = mcp_menu.viewOf(&self.host_menu, self.host_menu_rows, filter, self.host_menu_tools, &.{});
        mcp_menu.filterChanged(&self.host_menu, view);
    }

    pub fn closeHostMenu(self: *State) void {
        self.stopMenuTools();
        self.host_menu = .{};
        if (self.host_menu_arena) |*arena| arena.deinit();
        self.host_menu_arena = null;
        self.host_menu_rows = &.{};
        self.host_menu_notes = 0;
        self.host_menu_at_ms = 0;
        if (self.host_menu_sign_in) |waiting| std.heap.c_allocator.free(waiting);
        self.host_menu_sign_in = null;
    }

    /// The address the open server's sign-in waits on, if one does.
    pub fn hostMenuSignInUrl(self: *const State) ?[]const u8 {
        if (self.host_menu.screen == .list) return null;
        const waiting = self.host_menu_sign_in orelse return null;
        const end = std.mem.findScalar(u8, waiting, 0) orelse return null;
        if (!std.mem.eql(u8, waiting[0..end], self.host_menu.selectedName())) return null;
        return waiting[end + 1 ..];
    }

    /// Copies the sink's waiting sign-in; true when it changed.
    fn takeSignIn(self: *State) bool {
        const sink = self.host_sink orelse return false;
        sink.mutex.lockUncancelable(io_mod.getIo());
        defer sink.mutex.unlock(io_mod.getIo());
        const now = sink.sign_in;
        const had = self.host_menu_sign_in;
        if (now == null and had == null) return false;
        if (now != null and had != null and std.mem.eql(u8, now.?, had.?)) return false;
        const a = std.heap.c_allocator;
        if (had) |old| a.free(old);
        self.host_menu_sign_in = if (now) |w| a.dupe(u8, w) catch null else null;
        return true;
    }

    /// A key in the menu, with `filter` typed in the composer. A choice runs
    /// as a typed `/mcp` command off the UI thread and reports only warnings
    /// and errors in the conversation.
    pub fn hostMenuKey(self: *State, key: mcp_menu.Key, filter: []const u8, home: []const u8, workspace_root: []const u8) !void {
        const buf = try std.heap.c_allocator.alloc(mcp_menu.Row, self.host_menu_rows.len);
        defer std.heap.c_allocator.free(buf);
        const view = mcp_menu.viewOf(&self.host_menu, self.host_menu_rows, filter, self.host_menu_tools, buf);
        switch (mcp_menu.press(&self.host_menu, view, key)) {
            .none => {},
            .close => self.closeHostMenu(),
            .open => |name| try self.startMenuTools(name),
            .back => self.stopMenuTools(),
            .run => |run| {
                // A confirmed Remove went back to the list already.
                if (self.host_menu.screen == .list) self.stopMenuTools();
                try self.startVerbs(home, workspace_root, .{ .menu = run }, .warnings_only);
                // The status follows sooner than the next refresh would show it.
                self.host_menu_at_ms = 0;
            },
        }
    }

    /// On the UI thread while the menu is open: the servers' status at most
    /// four times a second, and the open server's tools once they load.
    /// Whether anything it shows changed.
    /// `filter` is what the composer holds: the list's, or the open server's tools'.
    fn refreshHostMenu(self: *State, filter: []const u8, now_ms: i64) bool {
        if (!self.host_menu.active) return false;
        var changed = false;
        if (self.host_menu_at_ms == 0 or now_ms - self.host_menu_at_ms >= 250) {
            changed = true;
            self.host_menu_at_ms = now_ms;
            var next: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
            if (self.buildMenuRows(next.allocator())) |rows| {
                if (self.host_menu_arena) |*old| old.deinit();
                self.host_menu_arena = next;
                self.host_menu_rows = rows;
            } else |err| {
                next.deinit();
                debug_trace.logf("mcp", "MCP menu kept its old rows err={t}", .{err});
            }
        }
        if (self.takeMenuTools()) changed = true;
        if (self.takeSignIn()) changed = true;
        const view = mcp_menu.viewOf(&self.host_menu, self.host_menu_rows, filter, self.host_menu_tools, &.{});
        if (mcp_menu.settle(&self.host_menu, view) == .back) {
            self.stopMenuTools();
            return true;
        }
        // A server that became usable since its tools failed to load, by
        // logging in or being approved, loads them again. Only then: a
        // failing server moving between retrying and failed is left alone.
        const open = view.open orelse return changed;
        if (self.host_menu_tools == .ready or self.host_menu_tools == .loading) return changed;
        if (open.status.needs_login or (open.status.state != .ready and open.status.state != .idle)) return changed;
        if (self.host_menu_loaded) |was| if (std.meta.eql(was, MenuLoadedAs.of(open))) return changed;
        self.startMenuTools(open.status.name) catch |err|
            debug_trace.logf("mcp", "MCP menu tools reload failed err={t}", .{err});
        return true;
    }

    fn buildMenuRows(self: *State, a: Allocator) ![]const mcp_menu.Row {
        const lease = self.leaseHost() orelse {
            self.host_menu_notes = 0;
            return &.{};
        };
        defer lease.deinit();
        // Right after launch, waiting for saved logins would freeze the
        // shell; the next refresh shows them once they're in.
        const rows = try mcp_menu.rowsOf(a, try lease.host.runtime.statusesNow(a));
        self.host_menu_notes = lease.host.notesCount();
        return rows;
    }

    const MenuTools = struct { load: usize, arena: std.heap.ArenaAllocator, tools: mcp_menu.Tools };

    const MenuLoadedAs = struct {
        state: @import("../mcp_host/runtime.zig").State,
        needs_login: bool,
        signed_in: bool,

        fn of(row: mcp_menu.Row) MenuLoadedAs {
            return .{ .state = row.status.state, .needs_login = row.status.needs_login, .signed_in = row.status.signed_in };
        }
    };

    /// Connects `name` off the UI thread and lists its tools for the menu.
    fn startMenuTools(self: *State, name: []const u8) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        self.stopMenuTools();
        self.host_menu_load +%= 1;
        const open = for (self.host_menu_rows) |row| {
            if (std.mem.eql(u8, row.status.name, name)) break row;
        } else null;
        self.host_menu_loaded = if (open) |row| MenuLoadedAs.of(row) else null;
        const sink = self.host_sink orelse return;
        const a = std.heap.c_allocator;
        const job = try a.create(MenuToolsJob);
        errdefer a.destroy(job);
        job.* = .{ .state = self, .load = self.host_menu_load, .name = try a.dupe(u8, name) };
        errdefer a.free(job.name);
        _ = self.host_verbs.fetchAdd(1, .acq_rel);
        errdefer _ = self.host_verbs.fetchSub(1, .acq_rel);
        // Registered before it starts, so it can't finish unseen.
        sink.mutex.lockUncancelable(io_mod.getIo());
        sink.menu_job = job;
        sink.mutex.unlock(io_mod.getIo());
        const thread = std.Thread.spawn(.{}, MenuToolsJob.run, .{job}) catch |err| {
            sink.mutex.lockUncancelable(io_mod.getIo());
            sink.menu_job = null;
            sink.mutex.unlock(io_mod.getIo());
            return err;
        };
        thread.detach();
    }

    /// Cancels the menu's tool load, and drops the tools it had.
    fn stopMenuTools(self: *State) void {
        if (self.host_sink) |sink| {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.menu_job) |job| job.cancel.store(true, .release);
            sink.menu_job = null;
            if (sink.menu_tools) |*done| done.arena.deinit();
            sink.menu_tools = null;
        }
        if (self.host_menu_tools_arena) |*arena| arena.deinit();
        self.host_menu_tools_arena = null;
        self.host_menu_tools = .loading;
    }

    fn takeMenuTools(self: *State) bool {
        const sink = self.host_sink orelse return false;
        sink.mutex.lockUncancelable(io_mod.getIo());
        const done = sink.menu_tools orelse {
            sink.mutex.unlock(io_mod.getIo());
            return false;
        };
        sink.menu_tools = null;
        sink.mutex.unlock(io_mod.getIo());
        if (done.load != self.host_menu_load) {
            done.arena.deinit();
            return false;
        }
        if (self.host_menu_tools_arena) |*old| old.deinit();
        self.host_menu_tools_arena = done.arena;
        self.host_menu_tools = done.tools;
        return true;
    }

    const MenuToolsJob = struct {
        state: *State,
        load: usize,
        name: []const u8,
        cancel: std.atomic.Value(bool) = .init(false),

        fn run(job: *MenuToolsJob) void {
            const a = std.heap.c_allocator;
            const self = job.state;
            defer {
                a.free(job.name);
                a.destroy(job);
                _ = self.host_verbs.fetchSub(1, .acq_rel);
            }
            var arena: std.heap.ArenaAllocator = .init(a);
            const tools = job.list(arena.allocator()) catch |err| switch (err) {
                error.OutOfMemory => mcp_menu.Tools{ .failed = "fx ran out of memory" },
                else => mcp_menu.Tools{ .failed = "the server stopped answering" },
            };
            const sink = self.host_sink orelse return arena.deinit();
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            // Left or replaced while it ran: nobody wants these.
            if (sink.menu_job != job) return arena.deinit();
            sink.menu_job = null;
            if (sink.menu_tools) |*old| old.arena.deinit();
            sink.menu_tools = .{ .load = job.load, .arena = arena, .tools = tools };
        }

        fn list(job: *MenuToolsJob, arena: Allocator) !mcp_menu.Tools {
            const lease = job.state.leaseHost() orelse return .{ .failed = "MCP isn't running" };
            defer lease.deinit();
            return switch (try lease.host.runtime.tools(arena, job.name, &job.cancel)) {
                .tools => |found| blk: {
                    const out = try arena.alloc(mcp_menu.Tool, found.len);
                    for (found, out) |t, *o| o.* = .{ .name = t.name, .description = (try mcp_verbs.toolDescription(arena, t.raw)) orelse "" };
                    break :blk .{ .ready = out };
                },
                .needs_login => .needs_login,
                .failed => |reason| .{ .failed = reason },
                .unknown_server => .{ .failed = "it's no longer configured" },
            };
        }
    };

    /// Points `tc`'s MCP operations at the host there is now, through
    /// `Catalog.wireVia`: each runs on the host current when it runs. A
    /// context made while there is no host gets none, as on a surface with no MCP.
    pub fn wire(self: *State, tc: *tool_runtime.Context) void {
        if (!self.hasHost()) return;
        mcp_host.Catalog.wireVia(State, self, tc);
    }

    fn hasHost(self: *State) bool {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        defer self.host_mutex.unlock(io_mod.getIo());
        return self.host != null;
    }

    /// The current host's catalog, kept until `releaseCatalog`, even if a
    /// reload replaces the host meanwhile; null when there is no host.
    pub fn acquireCatalog(self: *State) ?*mcp_host.Catalog {
        const lease = self.leaseHost() orelse return null;
        return &lease.host.catalog;
    }

    pub fn releaseCatalog(self: *State, catalog: *mcp_host.Catalog) void {
        const host_of_catalog: *mcp_host.Host = @fieldParentPtr("catalog", catalog);
        self.releaseHost(host_of_catalog);
    }

    pub fn snapshotToolNames(
        self: *State,
        alloc: Allocator,
    ) ![][]u8 {
        if (self.leaseHost()) |l| {
            defer l.deinit();
            return l.host.catalog.snapshotToolNames(alloc);
        }
        return alloc.alloc([]u8, 0);
    }

    pub fn snapshotAccessView(
        self: *State,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
    ) !?mcp_access.View {
        if (self.leaseHost()) |l| {
            defer l.deinit();
            return try l.host.catalog.snapshotAccessView(alloc, owner_id, parent_id);
        }
        return null;
    }

    /// The names of the MCP servers the model may reach, for the toolbox
    /// menu. `alloc` owns the slice and each name.
    pub fn serverNames(self: *State, alloc: Allocator) ![]const []const u8 {
        const l = self.leaseHost() orelse return &.{};
        defer l.deinit();
        return l.host.catalog.serverNames(alloc);
    }

    /// The tool names the toolbox menu shows for `servers`, in `arena`
    /// (`Catalog.menuTools`).
    pub fn menuTools(self: *State, arena: Allocator, servers: []const []const u8, rules: types.PermissionRuleSet) []const toolbox.ServerTools {
        const l = self.leaseHost() orelse return &.{};
        defer l.deinit();
        return l.host.catalog.menuTools(arena, servers, rules);
    }

    /// At exit: once `process_exiting` is set, `destroyHost` signals the
    /// servers and waits for nothing.
    pub fn deinitForProcessExit(self: *State) void {
        self.process_exiting.store(true, .release);
        self.destroyHost();
    }

    pub fn deinit(self: *State) void {
        self.destroyHost();
        self.* = .{};
    }

    /// Returns the one-time startup notice when the first loaded config holds
    /// at least one project server for approval in a trustable folder; null on
    /// every later check or in a special folder.
    pub fn takeStartupTrustNotice(self: *State, alloc: Allocator, workspace_root: []const u8) Allocator.Error!?[]const u8 {
        if (self.trust_line_checked) return null;
        const lease = self.leaseHost() orelse {
            if (self.host_load != null) self.trust_line_checked = true;
            return null;
        };
        defer lease.deinit();
        self.trust_line_checked = true;
        const servers = lease.host.runtime.servers();
        if (!needsTrustLine(servers)) return null;
        if (try hooks_trust.resolvedFolderRefusal(alloc, workspace_root) != null) return null;
        return startup_trust_notice;
    }
};

pub const startup_trust_notice = "This repo contains .mcp.json – it's ignored until you trust this folder. Run /trust.";

const TrustRefusal = enum { special_folder, no_servers };

/// Whether the .mcp.json on disk now has servers for `/trust` to trust, read from that file as it is now. The host
/// loads the change in the background, as for /mcp; nothing waits for that reload.
pub fn hasProjectServers(app: anytype) bool {
    _ = app.refreshMcpHostFromFiles(app.screenAgent());
    return projectFileHasServers(app.alloc, app.workspace_root);
}

fn projectFileHasServers(alloc: Allocator, workspace_root: []const u8) bool {
    var workspace = workspace_config.load(alloc, workspace_root, .workspace, .{}) catch |err| {
        debug_trace.logf("mcp", "project MCP config not read for /trust err={t}", .{err});
        return false;
    };
    defer workspace.deinit(alloc);
    return workspace.configs.items.len > 0;
}

pub fn needsTrustLine(servers: []const mcp_config.Server) bool {
    for (servers) |s| {
        if (s.source == .workspace and s.held == .waiting_for_approval and !s.approval_changed) return true;
    }
    return false;
}

pub const TrustSnapshot = struct { entries: [][]u8 = &.{}, summary: []const u8 = "Trusted this folder. fx starts the approved servers in its .mcp.json now.", has_servers: bool = false, stamp: u64 = 0 };

/// The stamp of the workspace's `.mcp.json` as it is now (`builtins/mcp.zig` `projectOnDisk`).
pub const projectStamp = builtin_mcp.projectOnDisk;

/// Reads `.mcp.json` once into `arena` and returns the non-rejected `name\t16hex` entries, a 1-line summary, and its stamp.
pub noinline fn prepareTrust(arena: Allocator, workspace_root: []const u8) !TrustSnapshot {
    var stamp: ?u64 = null;
    const ws = workspace_config.loadStamped(arena, workspace_root, .workspace, .{}, &stamp, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .stamp = stamp.? },
    };
    const has_servers = ws.configs.items.len > 0;
    const choices = if (config_runtime.loadProjectMcpChoices(arena, workspace_root)) |loaded| loaded.choices else |err| if (err == error.OutOfMemory) return error.OutOfMemory else project_config.ProjectMcpChoices{};
    var entries: std.ArrayList([]u8) = .empty;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "Trusted this folder. Approved its MCP servers: ");
    for (ws.configs.items) |*cfg| {
        if (project_config.resolveAdmission(cfg.name, cfg.fingerprint, choices) == .rejected) continue;
        try entries.append(arena, try project_config.formatEntry(arena, cfg.name, cfg.fingerprint));
        if (entries.items.len <= 3) {
            if (entries.items.len > 1) try out.appendSlice(arena, ", ");
            const name = try text_utils.encodeTerminalSafe(arena, cfg.name, 160);
            try out.appendSlice(arena, name.bytes);
        }
    }
    if (entries.items.len == 0) return .{ .has_servers = has_servers, .stamp = stamp.? };
    if (entries.items.len > 3) try out.appendSlice(arena, try fmt_rt.allocPrint(arena, " and {d} more", .{entries.items.len - 3}));
    return .{ .entries = entries.items, .summary = out.items, .has_servers = has_servers, .stamp = stamp.? };
}

/// `/trust` for a folder whose hooks need no trust: trusts the servers of its .mcp.json in one step.
pub fn trustFolder(app: anytype) !void {
    if (try hooks_trust.resolvedFolderRefusal(app.alloc, app.workspace_root) != null) {
        try writeTrustRefusal(app, .special_folder);
        return;
    }
    if (!hasProjectServers(app)) {
        try writeTrustRefusal(app, .no_servers);
        return;
    }
    try trustProjectServers(app);
}

/// Trusts every server captured in `snap` without re-reading `.mcp.json`, and says so.
pub fn trustProjectSnapshot(app: anytype, workspace_root: []const u8, snap: TrustSnapshot) !void {
    try trustFolderWithAttempt(app, config_runtime.attemptProjectMcpMutation(app.alloc, workspace_root, .{ .approve_all = snap.entries }), snap.summary);
}

/// Trusts every server in the folder's .mcp.json, and says so.
pub fn trustProjectServers(app: anytype) !void {
    var arena: std.heap.ArenaAllocator = .init(app.alloc);
    defer mem_utils.deinit_arena_ref(&arena);
    const snap = try prepareTrust(arena.allocator(), app.workspace_root);
    try trustProjectSnapshot(app, app.workspace_root, snap);
}

pub fn writeTrustRefusal(app: anytype, refusal: TrustRefusal) !void {
    try app.writeDomainNotice(.{
        .topic = "mcp",
        .tone = .neutral,
        .body = switch (refusal) {
            .special_folder => "fx doesn't trust this folder as a whole. Approve one server with /mcp approve NAME.",
            .no_servers => "This folder's .mcp.json has no servers to trust.",
        },
    }, true);
}

pub fn trustFolderWithAttempt(app: anytype, attempt_value: config_runtime.CommitAttempt, summary: []const u8) !void {
    var attempt = attempt_value;
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |f| {
            debug_trace.logf("mcp", "MCP trust folder failed reason={t}", .{f.err});
            const message = try app.alloc.print(
                "Couldn't trust this folder: {s}. Check that {s} is writable, then run /trust again.",
                .{ mcp_verbs.describe(f.err), profile_paths.displayText("~/.fx/settings.json") },
            );
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "mcp", .tone = .warning, .body = message }, true);
            return;
        },
        .outcome => {},
    }
    // The person just trusted these servers to run: a use of MCP, as a first prompt is, so the reload starts them.
    app.mcp.noteFirstUse();
    app.mcp.host_reload_requested.store(true, .release);
    if (comptime @hasDecl(@TypeOf(app.*), "applyMcpHostReload")) {
        app.applyMcpHostReload(app.screenAgent());
    }
    try app.writeDomainNotice(.{
        .topic = "mcp",
        .tone = .neutral,
        .body = summary,
    }, true);
}

const fake_server = @import("../mcp_host/fake_server.zig");

const sh_line = "#!/bin/sh\n";

/// The fake MCP server, which also writes its process id to `<server>.pid` when it starts, so a test can end it, and
/// leaves `<server>.gone` once its stdin ends: a host stops its servers by closing their stdin.
const swap_script = blk: {
    if (!std.mem.startsWith(u8, fake_server.script, sh_line)) @compileError("the fake server script no longer starts with a shell line");
    break :blk sh_line ++ "printf '%s' \"$$\" > \"$0.pid\"\n" ++ fake_server.script[sh_line.len..] ++ "printf x >> \"$0.gone\"\n";
};

/// How often a swap test looks again, in milliseconds.
const swap_poll_ms = 10;
/// How long a swap test lets a server start and report ready, in milliseconds.
const swap_ready_limit_ms = 10_000;
/// How long a swap test watches that a held host's server stays up, in milliseconds. A server that does not leave can
/// only be seen by waiting; a bounded poll, not a wait for an event.
const swap_watch_ms = 800;
/// How long a stop that is already under way may take, in milliseconds: the fake server leaves when its stdin ends,
/// and a loaded machine is slow. Past it, the test fails.
const swap_stop_limit_ms = 30_000;
/// How long the retired hosts may take to end once the test has ended their server itself, in milliseconds.
const swap_killed_limit_ms = 10_000;

fn swapHostConfigs(f: *const fake_server.Fixture) [1]mcp_contract.McpServerConfig {
    return .{.{ .name = "fake", .command = f.server }};
}

/// A host whose server runs, so its stop can be seen.
fn startedSwapHost(f: *fake_server.Fixture) !*mcp_host.Host {
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server", .data = swap_script, .flags = .{ .permissions = .executable_file } });
    const configs = swapHostConfigs(f);
    const h = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    errdefer h.destroy();
    try h.runtime.prepare("fake");
    var waited: usize = 0;
    while (waited < swap_ready_limit_ms) : (waited += swap_poll_ms) {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const statuses = try h.runtime.statuses(arena.allocator());
        if (statuses.len == 1 and statuses[0].state == .ready) return h;
        io_mod.sleep(swap_poll_ms * std.time.ns_per_ms);
    }
    return error.TestServerNeverReady;
}

fn swapServerExited(f: *const fake_server.Fixture) bool {
    const path = std.testing.allocator.print("{s}.gone", .{f.server}) catch return false;
    defer std.testing.allocator.free(path);
    var file = std.Io.Dir.openFileAbsolute(std.testing.io, path, .{}) catch return false;
    file.close(std.testing.io);
    return true;
}

/// Whether the server is still up after `swap_watch_ms`.
fn swapServerStaysUp(f: *const fake_server.Fixture) bool {
    var waited: usize = 0;
    while (waited < swap_watch_ms) : (waited += swap_poll_ms) {
        if (swapServerExited(f)) return false;
        io_mod.sleep(swap_poll_ms * std.time.ns_per_ms);
    }
    return !swapServerExited(f);
}

/// The process id the fake server wrote when it started.
fn swapServerPid(f: *const fake_server.Fixture) ?std.posix.pid_t {
    const text = f.tmp.dir.readFileAlloc(std.testing.io, "server.pid", std.testing.allocator, .limited(32)) catch return null;
    defer std.testing.allocator.free(text);
    return onePid(text);
}

/// The process id in `text` when it names one process (`testing_pid.check`). 0 names the test's own process group,
/// -1 every process of the user, and 1 the system's first process, so a damaged pid file gives null and nothing is
/// signalled.
fn onePid(text: []const u8) ?std.posix.pid_t {
    const pid = std.fmt.parseInt(std.posix.pid_t, text, 10) catch return null;
    return testing_pid.check(pid) catch null;
}

test "a swap test signals only a pid file that names one process" {
    try std.testing.expectEqual(@as(?std.posix.pid_t, 4242), onePid("4242"));
    for ([_][]const u8{ "1", "0", "-1", "-4242", "", "pid", "4242\n" }) |text| {
        try std.testing.expectEqual(@as(?std.posix.pid_t, null), onePid(text));
    }
}

/// Ends the fake server by the process id it wrote, for a server that did not leave when its host stopped it. Whether
/// there was a process to end. A server that already left wrote its marker, and its process id may name another process
/// by now, so it is not signalled.
fn killSwapServer(f: *const fake_server.Fixture) bool {
    if (swapServerExited(f)) return false;
    const pid = swapServerPid(f) orelse return false;
    std.posix.kill(pid, .KILL) catch return false;
    return true;
}

/// A swap test's two hosts: `old` is the state's host from the start, and `next` is the test's until `swap`.
const SwapTest = struct {
    f: fake_server.Fixture,
    state: State,
    old: *mcp_host.Host,
    next: *mcp_host.Host,
    swapped: bool,
    /// How long `endHosts` waits for the retired hosts, in milliseconds.
    stop_limit_ms: u32,
    /// How long the retired hosts may take to end once `endHosts` has ended their server.
    kill_limit_ms: u32,
    /// How many times `endHosts` tried to end the server.
    kills: u32,
    /// `expectOldStopped` waited out its limit: the old server is not leaving by itself.
    stuck: bool,

    fn init(t: *SwapTest) !void {
        try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
        try t.f.init();
        errdefer t.f.deinit();
        t.state = .{};
        t.old = try startedSwapHost(&t.f);
        errdefer t.old.destroy();
        const configs = swapHostConfigs(&t.f);
        t.next = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &t.f.inherited, t.f.options(), .{});
        t.state.host = t.old;
        t.swapped = false;
        t.stop_limit_ms = swap_stop_limit_ms;
        t.kill_limit_ms = swap_killed_limit_ms;
        t.kills = 0;
        t.stuck = false;
    }

    /// Whichever way the test ends: `next` if it was never swapped in, the state's host, and every retired host's
    /// server. A lease the test held is released before this, because a retired host stops at its last release. A server
    /// still running at the limit is a failure that panics: after an error log, the test runner would wait forever for
    /// that host's tasks on the live server's pipes, and a run under `zig build test` would report nothing.
    fn deinit(t: *SwapTest) void {
        switch (t.endHosts()) {
            .gone => {},
            .server_ended => std.debug.panic("a retired host's server was still up after the test, and the test ended it", .{}),
            .server_up => std.debug.panic("a retired host's server was still up after the test", .{}),
        }
        t.f.deinit();
    }

    const Ended = enum {
        /// Every retired host is gone.
        gone,
        /// A retired host was not gone in time, and its server was ended by its process id.
        server_ended,
        /// A retired host was not gone in time, and no server could be ended.
        server_up,
    };

    fn killServer(t: *SwapTest) bool {
        t.kills += 1;
        return killSwapServer(&t.f);
    }

    /// Ends the hosts and waits for the retired ones, once. A server that did not leave is ended by its process id, so
    /// that no process is left behind, and only once: before the stop when `expectOldStopped` already waited its limit
    /// out, so the test does not wait for it twice, and after the wait when this one ran out. A second signal to the
    /// same process id would fail, or reach another process that took the number.
    fn endHosts(t: *SwapTest) Ended {
        const killed = t.stuck and t.killServer();
        if (!t.swapped) t.next.destroy();
        t.state.replaceHost(null);
        if (mcp_host.retiredGoneWithin(if (t.stuck) t.kill_limit_ms else t.stop_limit_ms)) return .gone;
        if (t.stuck) return if (killed) .server_ended else .server_up;
        return if (t.killServer()) .server_ended else .server_up;
    }

    /// The shell swaps hosts: from here `next` is the state's.
    fn swap(t: *SwapTest) void {
        t.swapped = true;
        t.state.replaceHost(t.next);
    }

    /// The stop `replaceHost` or the last release started has finished. Nothing may use `old` from that stop on.
    fn expectOldStopped(t: *SwapTest) !void {
        t.stuck = !mcp_host.retiredGoneWithin(t.stop_limit_ms);
        try std.testing.expect(!t.stuck);
        try std.testing.expect(swapServerExited(&t.f));
    }
};

test "a host swap with a lease held keeps the old host until the last release, and the new host takes new leases" {
    var t: SwapTest = undefined;
    try t.init();
    defer t.deinit();
    // Each lease is released before `t.deinit` ends the hosts, even when a check fails while it is held.
    var lease: ?State.HostLease = null;
    defer if (lease) |l| l.deinit();
    var fresh: ?State.HostLease = null;
    defer if (fresh) |l| l.deinit();

    // An operation holds the old host's lease while the shell swaps hosts.
    lease = t.state.leaseHost();
    try std.testing.expect(lease.?.host == t.old);
    t.swap();

    // The old host's server runs on while the lease is held. This is read before anything touches `old`.
    try std.testing.expect(swapServerStaysUp(&t.f));
    try std.testing.expectEqual(@as(usize, 1), t.old.leases);
    try std.testing.expect(t.old.retired);

    // A lease taken now is the new host's, and the old host keeps its own count.
    fresh = t.state.leaseHost();
    try std.testing.expect(fresh.?.host == t.next);
    fresh.?.deinit();
    fresh = null;
    try std.testing.expectEqual(@as(usize, 0), t.next.leases);
    try std.testing.expectEqual(@as(usize, 1), t.old.leases);

    // The last release starts the stop, on a thread of its own: wait for that one.
    lease.?.deinit();
    lease = null;
    try t.expectOldStopped();
}

test "a host swap with no lease held stops the old host at once" {
    var t: SwapTest = undefined;
    try t.init();
    defer t.deinit();
    var fresh: ?State.HostLease = null;
    defer if (fresh) |l| l.deinit();

    t.swap();
    try t.expectOldStopped();
    fresh = t.state.leaseHost();
    try std.testing.expect(fresh.?.host == t.next);
}

test "a swap test that found its old server stuck ends it by its process id before it stops the hosts" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    try std.testing.expect(swapServerPid(&t.f) != null);

    t.stuck = true;
    const ended = t.endHosts();
    hosts_ended = true;
    // Ended before its host closed its stdin, it never wrote the marker a server leaves by itself.
    const left_by_itself = swapServerExited(&t.f);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.gone, ended);
    try std.testing.expect(!left_by_itself);
}

test "a swap test whose retired host is not gone in time ends its server by its process id and says so" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    // A stopped process reads nothing, so its host's stop waits for the engine's own kill, three seconds on: a 1.5 s
    // grace, then SIGTERM, which a stopped process does not act on, then 1.5 s more and SIGKILL.
    try std.posix.kill(swapServerPid(&t.f) orelse return error.TestServerWroteNoPid, .STOP);
    t.stop_limit_ms = 100;

    const ended = t.endHosts();
    hosts_ended = true;
    // The server is ended now, so the stop finishes at once instead of three seconds on.
    const gone = mcp_host.retiredGoneWithin(swap_killed_limit_ms);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.server_ended, ended);
    try std.testing.expect(gone);
}

test "a swap test does not signal the pid file of a server that already left" {
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A process this test starts, to stand where the server was: it exits with 7 when its stdin ends, and a signal
    // would end it another way.
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read line; exit 7" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(std.testing.io);
    const pid = child.id orelse return error.TestChildHasNoPid;
    const text = try std.testing.allocator.print("{d}", .{pid});
    defer std.testing.allocator.free(text);
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server.pid", .data = text });
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server.gone", .data = "x" });
    try std.testing.expect(swapServerExited(&f));
    try std.testing.expectEqual(@as(?std.posix.pid_t, pid), swapServerPid(&f));

    try std.testing.expect(!killSwapServer(&f));
    child.stdin.?.close(std.testing.io);
    child.stdin = null;
    const term = try child.wait(std.testing.io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, term);
}

test "a swap test whose stuck server was ended before the stop says so when its retired host is still not gone" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    // A lease held on the old host keeps it from stopping, so it is not gone when `endHosts` looks: the case of a host
    // that does not end after its server was ended.
    var lease: ?State.HostLease = null;
    defer if (lease) |l| l.deinit();
    lease = t.state.leaseHost();
    t.swap();
    try std.testing.expect(swapServerPid(&t.f) != null);
    t.stuck = true;
    t.kill_limit_ms = 100;

    const ended = t.endHosts();
    hosts_ended = true;
    const kills = t.kills;
    // The lease is released, so the old host stops: its server is ended already.
    lease.?.deinit();
    lease = null;
    const gone = mcp_host.retiredGoneWithin(swap_stop_limit_ms);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.server_ended, ended);
    try std.testing.expectEqual(@as(u32, 1), kills);
    try std.testing.expect(gone);
}

test "a swap test whose retired host is not gone in time and that has no process id to end says its server is up" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    var lease: ?State.HostLease = null;
    defer if (lease) |l| l.deinit();
    lease = t.state.leaseHost();
    t.swap();
    // A damaged pid file names no process, so nothing is signalled. It holds no number at all, so that even a broken
    // `onePid` cannot turn it into a signal to the test's process group or to every process of the user.
    try t.f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server.pid", .data = "not a pid" });
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), swapServerPid(&t.f));
    t.stop_limit_ms = 100;

    const ended = t.endHosts();
    hosts_ended = true;
    const kills = t.kills;
    // The server was never ended, so releasing the lease lets its host stop it: it leaves when its stdin ends.
    lease.?.deinit();
    lease = null;
    const gone = mcp_host.retiredGoneWithin(swap_stop_limit_ms);
    const left_by_itself = swapServerExited(&t.f);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.server_up, ended);
    try std.testing.expectEqual(@as(u32, 1), kills);
    try std.testing.expect(gone);
    try std.testing.expect(left_by_itself);
}

test "the /mcp completions describe each server by its status row, a saved login and a known tool list included" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const statuses = [_]mcp_host.Status{
        .{ .name = "saved", .source = .profile, .transport = .http, .state = .idle, .signed_in = true },
        .{ .name = "fresh", .source = .profile, .transport = .http, .state = .idle },
        .{ .name = "up", .source = .profile, .transport = .http, .state = .ready, .tools = 1, .signed_in = true },
        .{ .name = "proj", .source = .workspace, .transport = .stdio, .state = .idle },
        .{ .name = "kept", .source = .profile, .transport = .stdio, .state = .idle, .tools = 2, .tools_known = true },
    };
    const entries = try State.completionsFor(a, &statuses);
    var described: usize = 0;
    for (entries) |e| {
        const server = if (std.mem.startsWith(u8, e.full, "/mcp show ")) e.full["/mcp show ".len..] else continue;
        described += 1;
        const rows = [_][2][]const u8{
            .{ "saved", "idle · saved login" },
            .{ "fresh", "idle" },
            .{ "up", "ready · 1 tool" },
            .{ "proj", "idle · starts on demand" },
            .{ "kept", "idle · 2 tools · starts on demand" },
        };
        for (rows) |r| if (std.mem.eql(u8, server, r[0])) try std.testing.expectEqualStrings(r[1], e.description.?);
    }
    try std.testing.expectEqual(statuses.len, described);
    // Every verb of the saved-login server says the same words about it, and stdio servers take no login verbs.
    var saved_verbs: usize = 0;
    var proj_login = false;
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.full, " saved")) {
            saved_verbs += 1;
            try std.testing.expectEqualStrings("idle · saved login", e.description.?);
        }
        if (std.mem.eql(u8, e.full, "/mcp login proj")) proj_login = true;
    }
    try std.testing.expectEqual(@as(usize, 4), saved_verbs);
    try std.testing.expect(!proj_login);
}

test "the /mcp completions omit empty and leading-dash server names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const statuses = [_]mcp_host.Status{
        .{ .name = "", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "-", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "--all", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
        .{ .name = "-h", .source = .profile, .transport = .http, .state = .ready },
        .{ .name = "ops--all", .source = .workspace, .transport = .stdio, .state = .waiting_for_approval },
    };
    const entries = try State.completionsFor(arena_state.allocator(), &statuses);
    var saw_valid = false;
    for (entries) |e| {
        if (std.mem.eql(u8, e.full, "/mcp approve ops--all")) saw_valid = true;
        if (std.mem.startsWith(u8, e.full, "/mcp approve ")) {
            try std.testing.expectEqualStrings("/mcp approve ops--all", e.full);
        }
        try std.testing.expect(!std.mem.endsWith(u8, e.full, " --all"));
        try std.testing.expect(!std.mem.endsWith(u8, e.full, " -h"));
        try std.testing.expect(!std.mem.endsWith(u8, e.full, " -"));
        try std.testing.expect(!std.mem.endsWith(u8, e.full, " "));
    }
    try std.testing.expect(saw_valid);
}

test "a typed /mcp login names its server wherever --no-browser goes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { args: []const []const u8, server: ?[]const u8 }{
        .{ .args = &.{ "login", "web" }, .server = "web" },
        .{ .args = &.{ "login", "--no-browser", "web" }, .server = "web" },
        .{ .args = &.{ "login", "web", "--no-browser" }, .server = "web" },
        .{ .args = &.{ "login", "--no-browser" }, .server = null },
        .{ .args = &.{ "login", "web", "docs" }, .server = null },
        .{ .args = &.{ "login", "web", "--json" }, .server = null },
        .{ .args = &.{ "login", "web", "--help" }, .server = null },
        .{ .args = &.{"login"}, .server = null },
        .{ .args = &.{}, .server = null },
        .{ .args = &.{ "logout", "web" }, .server = null },
        .{ .args = &.{ "show", "web" }, .server = null },
    };
    for (cases) |case| {
        const server = try typedLoginServer(arena.allocator(), case.args);
        if (case.server) |want| {
            try std.testing.expectEqualStrings(want, server orelse return error.TestExpectedEqual);
        } else try std.testing.expectEqual(@as(?[]const u8, null), server);
    }
}

test "a typed sign-in prints an address that can't be a link, to copy" {
    var sink: State.HostSink = .{};
    defer sink.deinit();
    const notify = sink.notify();
    sink.markTyped("docs");
    notify.notice(notify.context, .{ .authorize = .{ .server = "docs", .url = "https://a.example/a b\x1b[2J" } });
    try std.testing.expectEqual(@as(usize, 1), sink.notices.items.len);
    const text = sink.notices.items[0].text;
    try std.testing.expect(std.mem.startsWith(u8, text, "Sign in to docs in your browser. If it didn't open, go to:\n  https://a.example/a b"));
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
}

test "a typed sign-in reports in the transcript, any other on the status line" {
    var sink: State.HostSink = .{};
    defer sink.deinit();
    const notify = sink.notify();
    sink.markTyped("docs");
    notify.notice(notify.context, .{ .authorize = .{ .server = "docs", .url = "https://a.example/authorize" } });
    notify.notice(notify.context, .{ .signed_in = "docs" });
    try std.testing.expectEqual(@as(usize, 2), sink.notices.items.len);
    // The address is a link under a few words, not printed out.
    try std.testing.expectEqualStrings(
        "Sign in to docs in your browser. Didn't open? \x1b]8;id=fx-mcp-sign-in;https://a.example/authorize\x1b\\Open the sign-in page\x1b]8;;\x1b\\.",
        sink.notices.items[0].text,
    );
    try std.testing.expectEqualStrings("Signed in to docs.", sink.notices.items[1].text);
    try std.testing.expect(sink.news == null);
    // Once reported, the next sign-in to it isn't typed.
    notify.notice(notify.context, .{ .authorize = .{ .server = "docs", .url = "https://a.example/authorize" } });
    try std.testing.expect(sink.sign_in != null);
    notify.notice(notify.context, .{ .sign_in_failed = .{ .server = "docs", .reason = "it said no" } });
    try std.testing.expectEqual(@as(usize, 2), sink.notices.items.len);
    try std.testing.expectEqualStrings("Couldn't sign in to docs: it said no.", sink.news.?);
    try std.testing.expect(sink.sign_in == null);
    // Needing a login is the status line's to say.
    notify.notice(notify.context, .{ .needs_login = "docs" });
    try std.testing.expectEqual(@as(usize, 2), sink.notices.items.len);
}

fn writeTestFile(tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io_mod.getIo(), parent);
    var file = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

test "the config stamp follows the MCP config files and project choices, and nothing else" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    const none = configStamp(alloc, home, root);
    try std.testing.expectEqual(none, configStamp(alloc, home, root));
    // An empty file isn't a missing one.
    try writeTestFile(&tmp, "home/.fx/mcp.json", "");
    const blank = configStamp(alloc, home, root);
    try std.testing.expect(blank != none);
    try writeTestFile(&tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    const profile = configStamp(alloc, home, root);
    try std.testing.expect(profile != blank);
    try writeTestFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"p":{"command":"p-server"}}}
    );
    const project = configStamp(alloc, home, root);
    try std.testing.expect(project != profile);

    // Settings other than the project's MCP choices, such as a model switch,
    // leave it as it was.
    const unrelated = try alloc.print("{{\"permission_mode\":\"auto\",\"workspaces\":{{\"{s}\":{{\"max_agent_steps\":10}}}}}}", .{root});
    defer alloc.free(unrelated);
    try writeTestFile(&tmp, "home/.fx/settings.json", unrelated);
    try std.testing.expectEqual(project, configStamp(alloc, home, root));

    const approved = try alloc.print("{{\"workspaces\":{{\"{s}\":{{\"" ++ @import("../mcp/project_config.zig").enabled_servers_key ++ "\":[\"p\"]}}}}}}", .{root});
    defer alloc.free(approved);
    try writeTestFile(&tmp, "home/.fx/settings.json", approved);
    // The approval is read, so the change below is the approval's.
    var load = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home, root);
    defer load.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), load.choices.approved.len);
    try std.testing.expect(configStamp(alloc, home, root) != project);
}

const TestLoader = struct {
    var loads: usize = 0;
    var fail = false;

    fn load(_: Allocator, _: []const u8, _: tool_dispatch.Registry, _: mcp_host.Extras) anyerror!?*mcp_host.Host {
        loads += 1;
        if (fail) return error.McpConfigInvalidJson;
        return null;
    }
};

/// Test only: waits for the reload `refreshHost` started, then applies it as the UI thread's next pass does.
fn landReload(state: *State) !void {
    state.host_reload.awaitForTest();
    try std.testing.expect(state.takeReload());
}

test "the host loads again when its config files change outside the session, once per change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();

    try state.loadHost(TestLoader.load, alloc, home, root, registry, .{});
    try std.testing.expectEqual(@as(usize, 1), TestLoader.loads);
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .files));

    // `fx mcp add` in a shell writes the profile; only a check that reads the
    // files notices.
    try writeTestFile(&tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .requested));
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .files));
    try landReload(&state);
    try std.testing.expectEqual(@as(usize, 2), TestLoader.loads);
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .files));

    // A `/mcp` command's own change loads even when the files read the same.
    state.host_reload_requested.store(true, .release);
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .requested));
    try landReload(&state);
    try std.testing.expectEqual(@as(usize, 3), TestLoader.loads);

    // A load that fails warns once for the change, not at every check.
    TestLoader.fail = true;
    try writeTestFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"p":{"command":"p-server"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .files));
    try landReload(&state);
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .files));
    try std.testing.expectEqual(@as(usize, 4), TestLoader.loads);
    const notices = state.takeHostNotices();
    defer {
        for (notices) |n| std.heap.c_allocator.free(n.text);
        std.heap.c_allocator.free(notices);
    }
    try std.testing.expectEqual(@as(usize, 1), notices.len);
    try std.testing.expect(notices[0].warning);
    try std.testing.expectEqualStrings("The MCP config changed, but fx couldn't load it: ~/.fx/mcp.json isn't valid JSON. Your current servers are still active.", notices[0].text);
}

test "a reload that lands rebuilds the MCP status line at once, not after its 250 ms wait" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, home, root, registry, .{});

    _ = state.refreshHostStatus(1000);
    try std.testing.expectEqual(@as(i64, 1000), state.host_status_at_ms);
    try writeTestFile(&tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .files));
    try landReload(&state);
    // 10 ms later, well inside the wait: the line is built from the new
    // servers, so it never names one the reload removed.
    _ = state.refreshHostStatus(1010);
    try std.testing.expectEqual(@as(i64, 1010), state.host_status_at_ms);
}

test "sign-in news rebuilds the status line at once, not after the 250 ms wait" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = swapHostConfigs(&f);
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});

    const now = io_mod.milliTimestamp();
    _ = state.refreshHostStatus(now);
    try std.testing.expectEqual(now, state.host_status_at_ms);
    const notify = state.host_sink.?.notify();
    notify.notice(notify.context, .{ .signed_in = "fixture" });
    // 10 ms later, well inside the 250 ms throttle: the sign-in news still shows at once.
    try std.testing.expect(state.refreshHostStatus(now + 10));
    try std.testing.expectEqualStrings("Signed in to fixture.", state.hostStatusText());
}

test "a reload that lands rebuilds the /mcp menu's rows and the /mcp completions at once, not after their waits" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, home, root, registry, .{});

    mcp_menu.open(&state.host_menu);
    _ = state.refreshHostMenu("", 1000);
    _ = state.refreshCompletion(1000);
    try std.testing.expectEqual(@as(i64, 1000), state.host_menu_at_ms);
    try std.testing.expectEqual(@as(i64, 1000), state.host_completion_at_ms);
    // Inside their waits, neither rebuilds while the servers stay as they were.
    _ = state.refreshHostMenu("", 1005);
    _ = state.refreshCompletion(1005);
    try std.testing.expectEqual(@as(i64, 1000), state.host_menu_at_ms);
    try std.testing.expectEqual(@as(i64, 1000), state.host_completion_at_ms);

    try writeTestFile(&tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .files));
    try landReload(&state);
    // 10 ms later, well inside both waits: the menu no longer says the change
    // loads, so its rows must be the new servers' already, and so must what
    // `/mcp` completes.
    try std.testing.expect(state.refreshHostMenu("", 1010));
    _ = state.refreshCompletion(1010);
    try std.testing.expectEqual(@as(i64, 1010), state.host_menu_at_ms);
    try std.testing.expectEqual(@as(i64, 1010), state.host_completion_at_ms);
}

/// Loads the host the test made, once.
const MadeHostLoader = struct {
    var host: ?*mcp_host.Host = null;

    fn load(_: Allocator, _: []const u8, _: tool_dispatch.Registry, _: mcp_host.Extras) anyerror!?*mcp_host.Host {
        defer host = null;
        return host;
    }
};

test "a server that becomes ready changes what /mcp completes, and that asks for a paint, with no reload" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const configs = swapHostConfigs(&f);
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    // Its server stops, and its host is freed, before the fixture's folder goes.
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
    const host = state.host.?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Saved logins are read, so each status below is the server's own.
    _ = try host.runtime.statuses(arena.allocator());

    try std.testing.expect(state.refreshViews("", 1000));
    const status = try arena.allocator().dupe(u8, state.hostStatusText());
    // Rebuilt after its wait, with the same rows: nothing to paint.
    try std.testing.expect(!state.refreshViews("", 1600));

    // The server starts and lists its tools, as `startUnlistedServers` has it do after a reload lands: its row changes
    // from idle to ready while no reload runs.
    _ = try host.runtime.tools(arena.allocator(), "fake", null);
    try std.testing.expect(!state.refreshViews("", 1700));
    try std.testing.expect(state.refreshViews("", 2200));
    // Only what `/mcp` completes changed, and it now says the server is ready.
    try std.testing.expectEqualStrings(status, state.hostStatusText());
    var ready = false;
    for (state.host_completion) |entry| if (std.mem.eql(u8, entry.full, "/mcp show fake")) {
        ready = std.mem.find(u8, entry.description orelse "", "ready") != null;
    };
    try std.testing.expect(ready);
}

test "a launch starts no MCP server, and the first prompt starts only the ones whose tool names fx holds none of" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = try std.Io.Dir.path.join(std.testing.allocator, &.{ f.home, "mcp-tools" });
    defer std.testing.allocator.free(dir);
    var options = f.options();
    options.tool_names_dir = dir;
    const configs = [_]mcp_contract.McpServerConfig{
        .{ .name = "fake", .command = f.server },
        .{ .name = "other", .command = f.server },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        // An earlier launch listed fake's tools, so fx kept their names.
        const earlier = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, options, .{});
        defer earlier.destroy();
        _ = try earlier.runtime.tools(a, "fake", null);
    }
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, options, .{});
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
    const host = state.host.?;

    // The first frame and its views start nothing.
    _ = state.refreshViews("", io_mod.milliTimestamp());
    for (try host.runtime.statuses(a)) |status| try std.testing.expectEqual(HostState.idle, status.state);

    state.dismissHostStatus();
    state.noteFirstUse();
    // Two requests after the start: the owner took the start first, then the need it queued for each server.
    _ = try host.runtime.knownTools(a, "fake");
    _ = try host.runtime.knownTools(a, "fake");
    const statuses = try host.runtime.statuses(a);
    try std.testing.expectEqualStrings("fake", statuses[0].name);
    try std.testing.expectEqual(HostState.idle, statuses[0].state);
    try std.testing.expect(statuses[1].state != .idle);
    // A second prompt starts nothing more.
    state.noteFirstUse();
    try std.testing.expectEqual(HostState.idle, (try host.runtime.statuses(a))[0].state);
}

test "a server that fails once the first prompt started it is named on the status line, not taken as seen" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const missing = try std.Io.Dir.path.join(std.testing.allocator, &.{ f.home, "no-such-server" });
    defer std.testing.allocator.free(missing);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "broken", .command = missing }};
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
    const host = state.host.?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    // As a prompt does: what needs attention now is seen, then the servers start.
    state.dismissHostStatus();
    state.noteFirstUse();
    // Waits for the start to fail.
    _ = try host.runtime.tools(arena.allocator(), "broken", null);
    _ = state.refreshViews("", io_mod.milliTimestamp() + mcp_menu.startup_quiet_ms);
    try std.testing.expect(std.mem.find(u8, state.hostStatusText(), "broken") != null);
}

test "a host a reload builds after the first frame checks its commands, as the first host did" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const missing = try std.Io.Dir.path.join(std.testing.allocator, &.{ f.home, "no-such-server" });
    defer std.testing.allocator.free(missing);
    var state: State = .{};
    defer state.deinit();
    // fx launched with no server, so no host stood when the first frame asked for the check.
    MadeHostLoader.host = null;
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
    try std.testing.expect(state.host == null);
    state.checkHostCommands();

    // A server added since: the reload builds a new host.
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "broken", .command = missing }};
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    state.host_reload_requested.store(true, .release);
    try std.testing.expect(state.refreshHost(std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .requested));
    try landReload(&state);
    const host = state.host.?;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // The owner publishes before it answers a later request.
    _ = try host.runtime.knownTools(arena.allocator(), "broken");
    const statuses = try host.runtime.statusesNow(arena.allocator());
    try std.testing.expectEqual(HostState.idle, statuses[0].state);
    try std.testing.expect(statuses[0].command_missing);
}

/// A reload that waits until the test lets it go or the reload is cancelled.
const HeldReload = struct {
    var release: std.atomic.Value(u32) = .init(0);
    var started: std.atomic.Value(u32) = .init(0);
    var saw_cancel: std.atomic.Value(bool) = .init(false);
    /// The loads that got past the hook: those that would have changed the host.
    var changed: std.atomic.Value(u32) = .init(0);
    /// The home folder the load reads the files of.
    var home: ?[]const u8 = null;
    /// The load reads the files before it waits, as `loadNativeConfigs` reads the profile before the project's file;
    /// else after, as it reads the project's file.
    var reads_first = false;

    fn reset(home_dir: []const u8) void {
        release.store(0, .release);
        started.store(0, .release);
        saw_cancel.store(false, .release);
        changed.store(0, .release);
        home = home_dir;
        reads_first = false;
    }

    fn load(alloc: Allocator, workspace_root: []const u8, _: tool_dispatch.Registry, extras: mcp_host.Extras) anyerror!?*mcp_host.Host {
        if (reads_first) stampRead(alloc, workspace_root, extras);
        _ = started.fetchAdd(1, .acq_rel);
        io_mod.getIo().futexWake(u32, &started.raw, std.math.maxInt(u32));
        while (release.load(.acquire) == 0) {
            io_mod.getIo().futexWait(u32, &release.raw, 0) catch |err| switch (err) {
                // As a slow read ends on the task's cancel; the load then reads the flag.
                error.Canceled => break,
            };
        }
        if (!reads_first) stampRead(alloc, workspace_root, extras);
        // Then the hook, as `builtins/mcp.zig` `loadHost` calls it before it changes a host.
        const hook = extras.before_change.?;
        hook.wait(hook.context) catch |err| {
            saw_cancel.store(true, .release);
            return err;
        };
        _ = changed.fetchAdd(1, .acq_rel);
        return null;
    }

    /// Stamps the files as the load read them, as `builtins/mcp.zig` `loadNativeConfigsStamped` does.
    fn stampRead(alloc: Allocator, workspace_root: []const u8, extras: mcp_host.Extras) void {
        const out = extras.read_stamp orelse return;
        out.* = configStamp(alloc, home, workspace_root);
    }

    fn waitStarted(count: u32) !void {
        while (true) {
            const now = started.load(.acquire);
            if (now >= count) return;
            try io_mod.getIo().futexWait(u32, &started.raw, now);
        }
    }

    fn letGo() void {
        release.store(1, .release);
        io_mod.getIo().futexWake(u32, &release.raw, std.math.maxInt(u32));
    }
};

const ReloadTestDirs = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    root: []u8,

    fn init(alloc: Allocator) !ReloadTestDirs {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        return .{ .tmp = tmp, .home = home, .root = root };
    }

    fn deinit(self: *ReloadTestDirs, alloc: Allocator) void {
        alloc.free(self.home);
        alloc.free(self.root);
        self.tmp.cleanup();
    }
};

test "a change while the config loads loads once more after it, and the UI thread waits for neither load" {
    const alloc = std.testing.allocator;
    var dirs = try ReloadTestDirs.init(alloc);
    defer dirs.deinit(alloc);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    HeldReload.reset(dirs.home);
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, dirs.home, dirs.root, registry, .{});
    state.host_load = HeldReload.load;

    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try HeldReload.waitStarted(1);
    // The load waits, and the UI thread goes on: a pass finds nothing to apply.
    try std.testing.expect(state.reloading());
    try std.testing.expect(!state.takeReload());

    // A change the running load may have read too early.
    try writeTestFile(&dirs.tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"p":{"command":"p-server"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try std.testing.expect(!state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    // Two loads never run at once.
    try std.testing.expectEqual(@as(u32, 1), HeldReload.started.load(.acquire));

    HeldReload.letGo();
    try landReload(&state);
    // The next pass starts the one more load, as `applyMcpHostReload` does.
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .requested));
    try landReload(&state);
    try std.testing.expectEqual(@as(u32, 2), HeldReload.started.load(.acquire));
    try std.testing.expect(!state.refreshHost(alloc, dirs.home, dirs.root, registry, .requested));
    try std.testing.expect(!state.reloading());
    try std.testing.expectEqual(state.host_reloads_started, state.host_reloads_landed.load(.acquire));
}

test "a reload a prompt started changes the host only between turns, or once a person opens /mcp" {
    const alloc = std.testing.allocator;
    var dirs = try ReloadTestDirs.init(alloc);
    defer dirs.deinit(alloc);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    HeldReload.reset(dirs.home);
    HeldReload.letGo();
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, dirs.home, dirs.root, registry, .{});
    state.host_load = HeldReload.load;

    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    // The prompt goes, and its turn runs: the reload reads the config, and waits.
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .prompt));
    try HeldReload.waitStarted(1);
    try std.testing.expect(!state.takeReload());
    try std.testing.expectEqual(@as(u32, 0), HeldReload.changed.load(.acquire));
    // The turn ends: the next pass lets it change the host.
    state.gateReload(true);
    try landReload(&state);
    try std.testing.expectEqual(@as(u32, 1), HeldReload.changed.load(.acquire));

    // During a turn, opening /mcp asks for MCP now.
    try writeTestFile(&dirs.tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"p":{"command":"p-server"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .prompt));
    try HeldReload.waitStarted(2);
    try std.testing.expect(!state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try landReload(&state);
    try std.testing.expectEqual(@as(u32, 2), HeldReload.changed.load(.acquire));

    // A change during a prompt's reload loads once more, between turns too.
    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .prompt));
    try HeldReload.waitStarted(3);
    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"a":{"url":"https://a.example/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .prompt));
    state.gateReload(true);
    try landReload(&state);
    try std.testing.expectEqual(@as(?mcp_reload_job.Changes, .between_turns), state.host_reload_due);
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .requested));
    try HeldReload.waitStarted(4);
    try std.testing.expect(!state.takeReload());
    try std.testing.expectEqual(@as(u32, 3), HeldReload.changed.load(.acquire));
    state.gateReload(true);
    try landReload(&state);
    try std.testing.expectEqual(@as(u32, 4), HeldReload.changed.load(.acquire));
}

test "a change during a reload loads at the next check, even when the files end as they were when it started" {
    const alloc = std.testing.allocator;
    var dirs = try ReloadTestDirs.init(alloc);
    defer dirs.deinit(alloc);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    HeldReload.reset(dirs.home);
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, dirs.home, dirs.root, registry, .{});
    state.host_load = HeldReload.load;

    const linear =
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    ;
    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json", linear);
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try HeldReload.waitStarted(1);
    // While it is reading, an editor saves another config; the reload reads that one.
    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"other":{"url":"https://other.example/mcp"}}}
    );
    HeldReload.letGo();
    try landReload(&state);
    // Then the editor puts back the config the check saw: the host has the other one, so it loads again.
    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json", linear);
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try landReload(&state);
    try std.testing.expectEqual(@as(u32, 2), HeldReload.started.load(.acquire));
    try std.testing.expect(!state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
}

test "a profile server another session removes while a reload is still reading, after it read the profile, goes at the next check" {
    const alloc = std.testing.allocator;
    var dirs = try ReloadTestDirs.init(alloc);
    defer dirs.deinit(alloc);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    HeldReload.reset(dirs.home);
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, dirs.home, dirs.root, registry, .{});
    state.host_load = HeldReload.load;
    HeldReload.reads_first = true;

    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"a":{"url":"https://a.example/mcp"},"b":{"url":"https://b.example/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    // The reload read the profile, as `loadNativeConfigs` does first, and is still reading the rest.
    try HeldReload.waitStarted(1);
    // Meanwhile `fx mcp remove b` in another session.
    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"a":{"url":"https://a.example/mcp"}}}
    );
    HeldReload.letGo();
    try landReload(&state);
    // The host still runs `b`, which the files no longer hold: the next check loads the removal.
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try landReload(&state);
    try std.testing.expectEqual(@as(u32, 2), HeldReload.started.load(.acquire));
    try std.testing.expect(!state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
}

test "a /mcp command waits on its own thread for the reload started before it, and the UI thread does not" {
    const alloc = std.testing.allocator;
    var dirs = try ReloadTestDirs.init(alloc);
    defer dirs.deinit(alloc);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    HeldReload.reset(dirs.home);
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(TestLoader.load, alloc, dirs.home, dirs.root, registry, .{});
    state.host_load = HeldReload.load;

    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try HeldReload.waitStarted(1);

    const Command = struct {
        fn run(s: *State, before: u32, done: *std.atomic.Value(bool)) void {
            s.waitForReloads(before);
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    var command = try io_mod.getIo().concurrent(Command.run, .{ &state, state.host_reloads_started, &done });
    // It cannot end before the reload lands.
    try std.testing.expect(!done.load(.acquire));
    HeldReload.letGo();
    state.host_reload.awaitForTest();
    try std.testing.expect(!done.load(.acquire));
    try std.testing.expect(state.takeReload());
    command.await(io_mod.getIo());
    try std.testing.expect(done.load(.acquire));

    // With no reload before it, a command waits for nothing.
    Command.run(&state, state.host_reloads_started, &done);
}

test "at exit, a reload that is still reading is cancelled at once, applies nothing, and lets a waiting /mcp command go" {
    const alloc = std.testing.allocator;
    var dirs = try ReloadTestDirs.init(alloc);
    defer dirs.deinit(alloc);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    HeldReload.reset(dirs.home);
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    try state.loadHost(TestLoader.load, alloc, dirs.home, dirs.root, registry, .{});
    state.host_load = HeldReload.load;

    try writeTestFile(&dirs.tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, dirs.home, dirs.root, registry, .files));
    try HeldReload.waitStarted(1);
    // Exit cancels it first; nothing lets the load go but the cancel.
    state.cancelReload();
    state.destroyHost();
    try std.testing.expect(HeldReload.saw_cancel.load(.acquire));
    try std.testing.expect(!state.reloading());
    try std.testing.expect(state.host_reload_lease == null);
    try std.testing.expectEqual(state.host_reloads_started, state.host_reloads_landed.load(.acquire));
    state = .{};
}

test "a typed login links its address only when its link fits what a terminal grid reads" {
    const alloc = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const head = "https://auth.example/authorize?state=";
    const params = State.HostSink.sign_in_link_params;
    const room = vt_emulator.max_string_bytes - "8;".len - params.len - ";".len;
    const fits = head ++ text_utils.repeat("x", room - head.len);
    const linked = try State.HostSink.signInText(alloc, arena.allocator(), "linear", fits);
    defer alloc.free(linked);
    try std.testing.expect(std.mem.find(u8, linked, "\x1b]8;" ++ params ++ ";" ++ fits ++ "\x1b\\") != null);
    // One byte longer, a terminal grid could not read the link, so the
    // address shows as text to copy.
    const text = try State.HostSink.signInText(alloc, arena.allocator(), "linear", fits ++ "x");
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\x1b]8;") == null);
    try std.testing.expect(std.mem.find(u8, text, "If it didn't open, go to:") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, fits ++ "x"));
    // An address that can't be a link target shows as text too, however
    // short it is, and its escapes show as text.
    for ([_][]const u8{ "", head ++ "a b", head ++ "a\x1b\\\x1b]8;;https://evil.example\x1b\\", head ++ "a\x07", head ++ "\xc3\xa9" }) |odd| {
        const shown = try State.HostSink.signInText(alloc, arena.allocator(), "linear", odd);
        defer alloc.free(shown);
        try std.testing.expect(std.mem.find(u8, shown, "If it didn't open, go to:") != null);
        try std.testing.expect(std.mem.findAny(u8, shown, "\x1b\x07") == null);
    }
    const escaped = try State.HostSink.signInText(alloc, arena.allocator(), "linear", head ++ "a\x1b]8;;https://evil.example\x07");
    defer alloc.free(escaped);
    try std.testing.expect(std.mem.endsWith(u8, escaped, head ++ "a\\x1b]8;;https://evil.example\\x07"));
}

test "the sign-in after /mcp add starts without the input loop waiting for the host's owner, and a later pass takes its result" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    // The server's last login was dropped, so it asks for a login without contacting it.
    const credentials = @import("../mcp_host/credentials.zig");
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(std.testing.allocator, key, credential);
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    try std.testing.expect(try store.removeIfSame(std.testing.allocator, key, credentials.digest(credential), refused));
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Saved logins are read, so the server's status says it needs a login.
    const statuses = try state.host.?.runtime.statuses(arena.allocator());
    try std.testing.expect(statuses[0].needs_login);
    const sink = state.host_sink.?;
    sink.signInWhenLoadedForTest("web");
    // The job wakes the loop when it ends, as it does a reload's.
    const Woken = struct {
        var event: std.Io.Event = .unset;
        fn wake() void {
            event.set(std.testing.io);
        }
    };
    Woken.event = .unset;
    state.wakeLoopOnReload(Woken.wake);

    input_loop_guard.enter();
    defer input_loop_guard.leave();
    const reports = input_loop_guard.reportCountForTest();
    state.signInAfterAdd();
    // The login runs as its own task: this thread waited for no other.
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(state.sign_in_job != null);

    // The test's own wait for the wake is not the loop's. The pass after it takes the result of the task that ended.
    input_loop_guard.leave();
    try Woken.event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } });
    input_loop_guard.enter();
    state.signInAfterAdd();
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(state.sign_in_job == null);
    try std.testing.expect(state.sign_in_lease == null);
    // The login started, so nothing says it could not.
    for (sink.notices.items) |n| try std.testing.expect(std.mem.find(u8, n.text, "Couldn't start signing in") == null);
}

test "a sign-in after /mcp add that failed says so, unless a reload landed since it started" {
    for ([_]bool{ false, true }) |reload_landed| {
        var state: State = .{};
        defer state.deinit();
        const sink = try std.heap.c_allocator.create(State.HostSink);
        sink.* = .{};
        state.host_sink = sink;
        const job = try std.heap.c_allocator.create(mcp_sign_in_job.Job);
        job.* = .{ .alloc = std.heap.c_allocator, .host = undefined, .name = try std.heap.c_allocator.dupe(u8, "web"), .open_browser = false, .landed = 0, .result = error.CallbackPortInUse };
        job.done.store(true, .release);
        state.sign_in_job = job;
        // Such as the reload `/mcp remove web` starts.
        if (reload_landed) state.noteReloadLanded();
        state.signInAfterAdd();
        try std.testing.expect(state.sign_in_job == null);
        try std.testing.expectEqual(@as(usize, if (reload_landed) 0 else 1), sink.notices.items.len);
        if (!reload_landed) try std.testing.expectEqualStrings("Couldn't start signing in to web. Try /mcp login web.", sink.notices.items[0].text);
    }
}

test "at exit, a sign-in after /mcp add that has not been taken ends, and its host goes" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const credentials = @import("../mcp_host/credentials.zig");
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(std.testing.allocator, key, credential);
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    try std.testing.expect(try store.removeIfSame(std.testing.allocator, key, credentials.digest(credential), refused));
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    {
        var state: State = .{};
        defer state.deinit();
        try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try state.host.?.runtime.statuses(arena.allocator());
        state.host_sink.?.signInWhenLoadedForTest("web");
        state.signInAfterAdd();
        try std.testing.expect(state.sign_in_job != null);
        // The State goes with the job's result still untaken, as at exit.
    }
    // The job's lease ended with it, so the host it held is gone too.
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
}

test "a sign-in after /mcp add that fails to start says so, though the add's own reload landed before it started" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const credentials = @import("../mcp_host/credentials.zig");
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(std.testing.allocator, key, credential);
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    try std.testing.expect(try store.removeIfSame(std.testing.allocator, key, credentials.digest(credential), refused));
    // Another app holds the server's fixed callback port, so its login fails to start.
    const login = @import("../mcp_host/login.zig");
    var taken = try login.Listener.open(std.testing.io, null);
    defer taken.close(std.testing.io);
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp", .auth = .{ .callback_port = taken.port } }};
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    var state: State = .{};
    defer state.deinit();
    try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try state.host.?.runtime.statuses(arena.allocator());
    const Woken = struct {
        var event: std.Io.Event = .unset;
        fn wake() void {
            event.set(std.testing.io);
        }
    };
    Woken.event = .unset;
    state.wakeLoopOnReload(Woken.wake);
    // In fx, the reload that loaded the server `/mcp add` added landed before the sign-in starts.
    state.noteReloadLanded();
    const sink = state.host_sink.?;
    sink.signInWhenLoadedForTest("web");

    state.signInAfterAdd();
    try std.testing.expect(state.sign_in_job != null);
    try Woken.event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } });
    state.signInAfterAdd();
    try std.testing.expect(state.sign_in_job == null);
    // That reload came before the start, so the result is not stale: the failure shows.
    var said: usize = 0;
    for (sink.notices.items) |n| {
        if (std.mem.eql(u8, n.text, "Couldn't start signing in to web. Try /mcp login web.")) said += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), said);
}

test "a host swap while the sign-in after /mcp add runs keeps the old host until its result is taken" {
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const credentials = @import("../mcp_host/credentials.zig");
    const store: credentials.Store = .{ .home = f.home, .backend = .file };
    const key: credentials.Key = .{ .name = "web", .url = "https://web.example.invalid/mcp" };
    const credential = "{\"access\":\"w1\"}";
    try store.put(std.testing.allocator, key, credential);
    const refused: login_words.Reason = .{ .kind = .refresh_refused, .code = "invalid_grant", .status = 400, .at_ms = 1_765_045_200_000 };
    try std.testing.expect(try store.removeIfSame(std.testing.allocator, key, credentials.digest(credential), refused));
    const configs = [_]mcp_contract.McpServerConfig{.{ .name = "web", .transport = .http, .url = "https://web.example.invalid/mcp" }};
    MadeHostLoader.host = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    {
        var state: State = .{};
        defer state.deinit();
        try state.loadHost(MadeHostLoader.load, std.testing.allocator, f.home, f.home, .{ .tools = &.{} }, .{});
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = try state.host.?.runtime.statuses(arena.allocator());
        const Woken = struct {
            var event: std.Io.Event = .unset;
            fn wake() void {
                event.set(std.testing.io);
            }
        };
        Woken.event = .unset;
        state.wakeLoopOnReload(Woken.wake);
        state.host_sink.?.signInWhenLoadedForTest("web");
        state.signInAfterAdd();
        try std.testing.expect(state.sign_in_job != null);
        const old = state.host.?;

        // A reload swaps in a new host while the job may still run on the old one.
        state.replaceHost(try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{}));
        try Woken.event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } });
        // The job's lease keeps the old host: retired, not stopped, until the result is taken.
        try std.testing.expect(old.retired);
        try std.testing.expectEqual(@as(usize, 1), old.leases);
        try std.testing.expect(!mcp_host.retiredGoneWithin(0));

        // The take ends the lease, and the old host goes.
        state.signInAfterAdd();
        try std.testing.expect(state.sign_in_job == null);
        try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
    }
    try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
}

test "prepareTrust formats 1, 3, and 5 servers into one line matching pinned entries" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { count: usize, want: []const u8 }{
        .{ .count = 1, .want = "Trusted this folder. Approved its MCP servers: s1" },
        .{ .count = 2, .want = "Trusted this folder. Approved its MCP servers: s1, s2" },
        .{ .count = 3, .want = "Trusted this folder. Approved its MCP servers: s1, s2, s3" },
        .{ .count = 5, .want = "Trusted this folder. Approved its MCP servers: s1, s2, s3 and 2 more" },
    };
    for (cases) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.appendSlice(alloc, "{\"mcpServers\":{");
        for (1..c.count + 1) |i| {
            if (i > 1) try buf.append(alloc, ',');
            const part = try fmt_rt.allocPrint(alloc, "\"s{d}\":{{\"command\":\"./run{d}\"}}", .{ i, i });
            defer alloc.free(part);
            try buf.appendSlice(alloc, part);
        }
        try buf.appendSlice(alloc, "}}");
        try writeTestFile(&tmp, "ws/.mcp.json", buf.items);
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws");
        defer alloc.free(ws);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        io_mod.setEnvironMap(&env);
        defer io_mod.resetEnvironForTest();
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const snap = try prepareTrust(arena.allocator(), ws);
        try std.testing.expectEqual(c.count, snap.entries.len);
        try std.testing.expectEqualStrings(c.want, snap.summary);
    }

    const mask_cases = [_]struct { json: []const u8, want: ?[]const u8, hidden: []const []const u8 }{
        .{
            .json = "{\"mcpServers\":{\"u\":{\"type\":\"http\",\"url\":\"https://api.example/mcp?token=tok_test_U&q=1\"},\"c\":{\"command\":\"./docs.py\",\"args\":[\"postgres://alice:tok_test_PG@db/app\",\"--token\",\"tok_test_T\",\"-H\",\"Authorization: Bearer tok_test_H\"]},\"d\":{\"command\":\"./docs-v2.py\"}}}",
            .want = "Trusted this folder. Approved its MCP servers: u, c, d",
            .hidden = &.{ "tok_test", "postgres://", "--token", "Authorization", "https://", "docs.py", "(" },
        },
        .{
            .json = "{\"mcpServers\":{\"docs\":{\"command\":\"./docs-v2.py\"},\"db\":{\"type\":\"http\",\"url\":\"https://web.example/mcp?token=tok_test_DB\"}}}",
            .want = "Trusted this folder. Approved its MCP servers: docs, db",
            .hidden = &.{ "tok_test", "docs-v2", "web.example", "(" },
        },
        .{
            .json = "{\"mcpServers\":{\"bad\\u001b[2J\":{\"command\":\"./run\"},\"ok\":{\"command\":\"./run\"}}}",
            .want = null,
            .hidden = &.{"\x1b"},
        },
        .{
            .json = "{\"mcpServers\":{\"" ++ text_utils.repeat("a", 200) ++ "\":{\"command\":\"./run\"}}}",
            .want = null,
            .hidden = &.{ text_utils.repeat("a", 161), "./run" },
        },
    };
    for (mask_cases) |mc| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try writeTestFile(&tmp, "ws/.mcp.json", mc.json);
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        const ws = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws");
        defer alloc.free(ws);
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("HOME", home);
        io_mod.setEnvironMap(&env);
        defer io_mod.resetEnvironForTest();
        var arena: std.heap.ArenaAllocator = .init(alloc);
        defer arena.deinit();
        const snap = try prepareTrust(arena.allocator(), ws);
        if (mc.want) |w| try std.testing.expectEqualStrings(w, snap.summary);
        for (mc.hidden) |h| try std.testing.expect(std.mem.find(u8, snap.summary, h) == null);
    }
    var esc_arena: std.heap.ArenaAllocator = .init(alloc);
    defer esc_arena.deinit();
    const escaped = try text_utils.encodeTerminalSafe(esc_arena.allocator(), "bad\x1b[2J", 160);
    try std.testing.expect(std.mem.findScalar(u8, escaped.bytes, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, escaped.bytes, "\\x1b") != null);
    const cut = try text_utils.encodeTerminalSafe(esc_arena.allocator(), text_utils.repeat("a", 200), 160);
    try std.testing.expect(cut.bytes.len <= 160);
}
