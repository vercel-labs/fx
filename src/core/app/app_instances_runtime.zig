//! The host's instances. Every top-level fx instance the host
//! runs is launched the same way, with its own session, worker, transcript,
//! and profile, from the settings the host started with. The first instance
//! is only the first one launched. Subagents are not instances: an instance
//! or another subagent starts them.

const std = @import("std");
const agents = @import("../agents/agents.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_profile_runtime = @import("app_profile_runtime.zig");
const host_record = @import("host_record.zig");
const profiles = @import("../profiles/profiles.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const config_runtime = @import("../config/config_runtime.zig");
const model_provider = @import("../config/model_provider.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const session_codec = @import("../session/session_codec.zig");
const status_note = @import("../output/status_note.zig");

const Allocator = std.mem.Allocator;

/// What every instance starts from: the per-agent settings the first one
/// started with, including the launch profile and the process's flags, as a
/// second fx started the same way would read them. Owned.
pub const Seed = struct {
    captured: bool = false,
    provider: model_provider.ProviderId = .gateway,
    configured_model: []u8 = &.{},
    model_source: config_runtime.ModelSource = .compiled_default,
    selected_model: []u8 = &.{},
    effort: types.ReasoningEffort = .auto,
    fast_mode: bool = false,
    fast_mode_model_bound: bool = false,
    configured_ultrafast_mode: bool = false,
    ultrafast_process_override: ?bool = null,
    effort_process_override: ?types.ReasoningEffort = null,
    fast_process_override: ?bool = null,
    provider_process_override: ?model_provider.ProviderId = null,
    permission_mode: types.PermissionMode = .ask,
    /// The first instance's turn settings, a copy that owns its lists.
    turn_settings: worker_runtime.AgentTurnSettings = .{},
    agent_effort: types.ReasoningEffort = .auto,
    /// `experimental.workspace_capture`, read once at startup (D98).
    workspace_capture: bool = false,
    profile_name: ?[]u8 = null,
    /// What the launch's flags chose, which each instance's sessions save as
    /// the first's do. Owns its model.
    launch_choices: session_codec.RunChoices = .{},

    pub fn deinit(self: *Seed, alloc: Allocator) void {
        alloc.free(self.configured_model);
        alloc.free(self.selected_model);
        if (self.launch_choices.pair) |pair| alloc.free(pair.model);
        self.turn_settings.deinit(alloc);
        if (self.profile_name) |name| alloc.free(name);
        self.* = .{};
    }

    /// The preferences the first instance was configured with, as the
    /// bootstrap passed them. Copies every slice.
    pub fn capturePreferences(
        self: *Seed,
        alloc: Allocator,
        provider: model_provider.ProviderId,
        configured_model: []const u8,
        model_source: config_runtime.ModelSource,
        selected_model: []const u8,
        effort: types.ReasoningEffort,
        fast_mode: bool,
        fast_mode_model_bound: bool,
        configured_ultrafast_mode: bool,
        ultrafast_process_override: ?bool,
        effort_process_override: ?types.ReasoningEffort,
        fast_process_override: ?bool,
        provider_process_override: ?model_provider.ProviderId,
    ) !void {
        const configured = try alloc.dupe(u8, configured_model);
        errdefer alloc.free(configured);
        const selected = try alloc.dupe(u8, selected_model);
        alloc.free(self.configured_model);
        alloc.free(self.selected_model);
        self.configured_model = configured;
        self.selected_model = selected;
        self.provider = provider;
        self.model_source = model_source;
        self.effort = effort;
        self.fast_mode = fast_mode;
        self.fast_mode_model_bound = fast_mode_model_bound;
        self.configured_ultrafast_mode = configured_ultrafast_mode;
        self.ultrafast_process_override = ultrafast_process_override;
        self.effort_process_override = effort_process_override;
        self.fast_process_override = fast_process_override;
        self.provider_process_override = provider_process_override;
    }

    /// Keeps a copy of what the launch's flags chose, in place of the one
    /// before.
    pub fn captureLaunchChoices(self: *Seed, alloc: Allocator, choices: session_codec.RunChoices) !void {
        const pair: ?session_codec.ProviderModel = if (choices.pair) |value| .{ .provider = value.provider, .model = try alloc.dupe(u8, value.model) } else null;
        if (self.launch_choices.pair) |old| alloc.free(old.model);
        self.launch_choices = choices;
        self.launch_choices.pair = pair;
        // The note borrows the flag's text and is shown once, at startup.
        self.launch_choices.model_not_kept = null;
    }

    /// The first instance's turn settings, permission mode, and effort once
    /// the bootstrap set them. Keeps its own copy of the settings' lists.
    pub fn captureAgent(self: *Seed, alloc: Allocator, agent: *agents.Agent, mode: types.PermissionMode) !void {
        var settings = try agent.worker.turnSettingsCopy(alloc);
        // The first instance's mark names its own effort without the launch
        // flag; each instance marks its own launch effort (`launchWith`).
        settings.effort_if_unlisted = null;
        self.turn_settings.deinit(alloc);
        self.turn_settings = settings;
        self.agent_effort = agent.effort;
        self.workspace_capture = agent.session_persistence.workspace_capture;
        self.permission_mode = mode;
        self.captured = true;
    }

    /// What `/launch` shows an instance would start with besides its
    /// profile, as `launchWith` applies the seed: `--model`, `--provider`,
    /// or `FX_MODEL` pins the model as `initializePersistence` does, and
    /// `--effort` wins over the profile's. Borrows the seed's slices.
    pub fn launchDefaults(self: *const Seed) app_profile_runtime.LaunchCompletion.Defaults {
        return .{
            .model = self.selected_model,
            .effort = self.agent_effort,
            .model_override = if (self.model_source == .process_override or self.provider_process_override != null) self.selected_model else null,
            .effort_override = self.effort_process_override,
            .profile_name = self.profile_name orelse profiles.main_name,
        };
    }

    pub fn captureProfile(self: *Seed, alloc: Allocator, name: ?[]const u8) !void {
        const owned = if (name) |value| try alloc.dupe(u8, value) else null;
        if (self.profile_name) |old| alloc.free(old);
        self.profile_name = owned;
    }
};

/// A session the host record lists and the profile its instance runs in.
const Written = struct {
    id: []u8,
    profile: []u8,
};

pub const State = struct {
    seed: Seed = .{},
    /// Instances launched since the host started, the first one included.
    launched: usize = 0,
    /// How many instances startup opens: `--instances`, the test hook, or 1.
    startup_count: usize = 1,
    /// Backs the footer's agent indicator, which can hold a subagent's label.
    label_buf: [192]u8 = undefined,
    /// Backs the "Waiting on ..." activity row for subagents and monitors.
    subagent_wait_buf: [160]u8 = undefined,
    /// Whether the first instance, kept in `App.main_agent`, still runs. It
    /// closes like any other and stays closed.
    first_open: bool = true,
    /// The resume command a launched instance's teardown made at exit, for
    /// when the user quit from its screen. Owned.
    exit_handoff: ?app_session_runtime.ResumeHandoff = null,
    /// This host's group id, named by its record file once two instances
    /// are open, or the restored group's.
    group_id: [host_record.group_id_len]u8 = undefined,
    has_group: bool = false,
    /// The sessions the record file lists now, in launch order, each with
    /// its instance's profile, or none while there is no file. Owned.
    written: std.ArrayList(Written) = .empty,
    /// Startup resumed the first instance's session, so its group comes
    /// back with the startup instances.
    restore_pending: bool = false,
    /// The instance list `/agents` and Alt+↑ open.
    agents_menu: app_agents_runtime.AgentsMenu = .{},
    /// Startup opened the session picker, so the group of the session
    /// picked comes back then; a later in-app `/resume` brings back only
    /// that session.
    restore_on_pick: bool = false,

    /// Initializes every field to its declared default in place without
    /// materializing a full `State` aggregate or copying `agents_menu` or the
    /// undefined scratch buffers.
    pub fn initInto(self: *State) void {
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "agents_menu") or
                std.mem.eql(u8, field_name, "label_buf") or
                std.mem.eql(u8, field_name, "subagent_wait_buf") or
                std.mem.eql(u8, field_name, "group_id")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.agents_menu.initInto();
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.seed.deinit(alloc);
        if (self.exit_handoff) |*handoff| handoff.deinit(alloc);
        self.exit_handoff = null;
        self.clearWritten(alloc);
        self.written.deinit(alloc);
        self.agents_menu.deinit(alloc);
    }

    fn clearWritten(self: *State, alloc: Allocator) void {
        for (self.written.items) |entry| {
            alloc.free(entry.id);
            alloc.free(entry.profile);
        }
        self.written.clearRetainingCapacity();
    }

    /// Takes the stashed exit resume command, if any. The caller owns it.
    pub fn takeExitHandoff(self: *State) ?app_session_runtime.ResumeHandoff {
        const handoff = self.exit_handoff;
        self.exit_handoff = null;
        return handoff;
    }
};

/// How many instances the E2E test hook asks startup to open, or 1. The
/// hook is `FX_TEST_INSTANCES`, like the other `FX_TEST_*` test overrides.
pub fn testHookCount() usize {
    const raw = io_mod.getenv("FX_TEST_INSTANCES") orelse return 1;
    const count = std.fmt.parseUnsigned(usize, std.mem.trim(u8, raw, " \t\r\n"), 10) catch return 1;
    return @max(count, 1);
}

/// Why an instance couldn't start or come back, as words for the user. The
/// error's name stays in the debug trace.
fn failureText(err: anyerror) []const u8 {
    return switch (err) {
        error.SessionNotFound => "its saved session is gone",
        error.SessionBusy => "another fx is using that session; close it there and try again",
        error.SessionStoreUnavailable, error.SessionPersistenceUnavailable => "fx can't open its saved sessions right now",
        error.OutOfMemory => "fx ran out of memory",
        error.SystemResources,
        error.ThreadQuotaExceeded,
        error.LockedMemoryLimitExceeded,
        => "the system won't start another thread; close an instance and try again",
        else => "something unexpected went wrong; run fx with FX_TRACE=1 to log why",
    };
}

test "instance failures read as sentences, not error names" {
    try std.testing.expectEqualStrings("its saved session is gone", failureText(error.SessionNotFound));
    try std.testing.expect(std.mem.find(u8, failureText(error.SessionBusy), "another fx") != null);
    try std.testing.expect(std.mem.find(u8, failureText(error.Unexpected), "FX_TRACE=1") != null);
    try std.testing.expect(std.mem.find(u8, failureText(error.ThreadQuotaExceeded), "Thread") == null);
}

/// Who starts an instance. The launch's own are the ones `--instances` asks
/// for, a resumed host's group, and a `/launch` with no profile name, which
/// starts the launch profile: a mode the launch named wins over their
/// profile's. A `/launch <name>` starts one in that profile's own mode.
pub const Starter = enum { startup, later_launch };

pub fn Runtime(comptime App: type) type {
    return struct {
        const AgentsRuntime = app_agents_runtime.Runtime(App);
        const SessionRuntime = app_session_runtime.Runtime(App);
        const ChildAgent = app_agents_runtime.ChildAgent;

        /// Launches a new instance with a fresh session of its own, from the
        /// host's seed and `profile_name`, or the launch profile when null.
        /// Its worker starts now, as the first instance's does;
        /// it shows its welcome when it is first on screen. Returns it,
        /// listed last among the instances.
        pub fn launch(app: *App, profile_name: ?[]const u8, starter: Starter) !*ChildAgent {
            return launchWith(app, profile_name, null, starter);
        }

        /// Launches an instance that resumes saved session `session_id`, for
        /// a resumed host's group, in `profile_name`, the profile it ran in,
        /// or the launch profile when its record names none. Its
        /// conversation is drawn into its own transcript now, in its own
        /// screen context. Only startup brings a group back.
        fn launchResumed(app: *App, session_id: []const u8, profile_name: ?[]const u8) !*ChildAgent {
            return launchWith(app, profile_name, .{ .session_id = session_id }, .startup);
        }

        /// Launches an instance that shows fork `fork_id` of session
        /// `source_id`, in `profile_name` or the launch profile, with the
        /// fork's notice, for a `/fork` that leaves its source's turn waiting
        /// for a sign-in (`forkAtSelection` in
        /// `app_session_runtime.zig`).
        /// It runs as `source` runs, as an in-place fork would: in its
        /// permission mode and its run's choices and turn settings, never the
        /// launch's.
        pub fn launchFork(app: *App, source: *agents.Agent, fork_id: []const u8, source_id: []const u8, profile_name: ?[]const u8) !*ChildAgent {
            return launchWith(app, profile_name, .{ .session_id = fork_id, .fork = .{ .source_id = source_id, .source = source } }, .startup);
        }

        /// The saved session an instance opens: one it resumes, or a fork.
        const Opening = struct { session_id: []const u8, fork: ?Fork = null };

        /// A fork of session `source_id`, which agent `source` holds.
        const Fork = struct { source_id: []const u8, source: *agents.Agent };

        /// The saved session a resumed instance loads.
        const ResumeInContext = struct { opening: Opening };

        fn resumeInContext(resumed: ResumeInContext, app: *App, agent: *agents.Agent) anyerror!void {
            if (resumed.opening.fork) |fork| return SessionRuntime.resumeForkById(app, agent, resumed.opening.session_id, fork.source_id);
            try SessionRuntime.resumeSessionById(app, agent, resumed.opening.session_id);
        }

        fn launchWith(app: *App, profile_name: ?[]const u8, opening: ?Opening, starter: Starter) !*ChildAgent {
            const seed = &app.instances.seed;
            if (!seed.captured) return error.HostNotStarted;
            const child = try AgentsRuntime.addInstance(app);
            errdefer _ = AgentsRuntime.dropHosted(app, child);
            const agent = &child.agent;
            app_session_runtime.initPersistence(&agent.session_persistence);
            agent.session_persistence.workspace_capture = seed.workspace_capture;
            const name = profile_name orelse seed.profile_name;
            if (name) |value| try app.applyInstanceProfile(agent, value);
            try SessionRuntime.configureStartupPreferences(
                app,
                agent,
                seed.provider,
                seed.configured_model,
                seed.model_source,
                seed.selected_model,
                seed.effort,
                seed.fast_mode,
                seed.fast_mode_model_bound,
                seed.configured_ultrafast_mode,
                seed.ultrafast_process_override,
                seed.effort_process_override,
                seed.fast_process_override,
                seed.provider_process_override,
            );
            try SessionRuntime.adoptLaunchChoices(app, agent, seed.launch_choices);
            const fork_source: ?*agents.Agent = if (opening) |value| if (value.fork) |fork| fork.source else null else null;
            if (fork_source) |source| try SessionRuntime.carryForkRunChoices(app, source, agent);
            // Worker-owned memory uses the C allocator, matching worker deinit.
            const turn_settings = if (fork_source) |source|
                try source.worker.turnSettingsCopy(std.heap.c_allocator)
            else
                try seed.turn_settings.clone(std.heap.c_allocator);
            agent.worker.adoptTurnSettings(std.heap.c_allocator, turn_settings);
            // Its screen starts in its worker's fast mode, so a change made on
            // it reaches the worker.
            child.screen.fast_mode = agent.worker.fastMode();
            // `--effort` wins over the profile's, as it does for the first.
            agent.effort = if (seed.effort_process_override) |effort|
                effort
            else if (name != null)
                agent.profile.profile.effort orelse seed.agent_effort
            else
                seed.agent_effort;
            if (seed.effort_process_override) |launch_effort| {
                // Its first turn checks the run's --effort against its model,
                // and runs at the instance's own effort, its profile's or the
                // saved one, when the model does not list it.
                const own = (if (name != null) agent.profile.profile.effort else null) orelse seed.effort;
                agent.worker.syncQueuedPromptLaunchEffort(launch_effort, own);
            } else agent.worker.syncQueuedPromptEffort(agent.effort);
            agent.permission_mode = app.instanceProfileMode(agent, seed.permission_mode, starter);
            if (fork_source) |source| app_permission_runtime.Runtime(App).carryForkMode(app, source, agent);
            try SessionRuntime.initializePersistence(app, agent, opening != null);
            if (opening) |value| {
                try AgentsRuntime.visit(app, child, ResumeInContext{ .opening = value }, resumeInContext);
                child.view_built = true;
            } else {
                try SessionRuntime.beginInstanceSession(app, agent);
                SessionRuntime.enableSessionStores(app, agent);
                // A fresh session starts in its profile's model; `--model`,
                // `--provider`, or `FX_MODEL` still wins for this run, and the
                // session keeps a flag's (`launch_choices`).
                try SessionRuntime.applyProcessModelOverride(app, agent);
            }
            try AgentsRuntime.nameInstance(app, child, SessionRuntime.activeSessionId(agent));
            child.session_attached = true;
            // Its worker thread starts with its first work
            // (`app_process_runtime.startWorkerForWork`). A resumed instance
            // sends again the request its session left unfinished, as
            // `fx --resume` does for the first one.
            if (opening != null) SessionRuntime.startPendingResume(app, agent);
            app.instances.launched += 1;
            debug_trace.eventf("host", "instance_launched", .{}, "agent={s} profile={s} instances={d} resumed={s}", .{
                child.id,
                name orelse "default",
                app.instances.launched,
                if (opening == null) "false" else if (opening.?.fork != null) "fork" else "true",
            });
            return child;
        }

        /// Keeps the host record in step with the open instances' saved
        /// sessions: a file listing them and their profiles while two or
        /// more are saved, or one runs in a profile other than `main`, so
        /// resuming it brings that profile back; none otherwise. An instance
        /// that holds no turn yet has nothing to resume, so it joins the
        /// record when its first turn saves its session. Runs on the main
        /// loop and touches the disk only when the list changes, so a
        /// launch, a close, a first turn, `/new`, and an in-app `/resume`
        /// all count alike.
        pub fn syncRecord(app: *App) void {
            const state = &app.instances;
            var count: usize = 0;
            var same = true;
            var profiled = false;
            if (AgentsRuntime.firstOpen(app)) noteMember(state, &app.main_agent, &count, &same, &profiled);
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) noteMember(state, &child.agent, &count, &same, &profiled);
            }
            if (same and count == state.written.items.len) return;
            if (count < 2 and !profiled) {
                state.clearWritten(app.alloc);
                if (state.has_group) {
                    withHostsDir(app, removeRecord);
                    state.has_group = false;
                }
                return;
            }
            state.clearWritten(app.alloc);
            if (AgentsRuntime.firstOpen(app)) appendWritten(app, &app.main_agent) catch |err| return dropRecordUpdate(app, err);
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                appendWritten(app, &child.agent) catch |err| return dropRecordUpdate(app, err);
            }
            if (!state.has_group) {
                state.group_id = host_record.newGroupId();
                state.has_group = true;
                withHostsDir(app, pruneRecords);
            }
            withHostsDir(app, writeRecord);
        }

        /// Counts instance `agent` toward the record when its session is
        /// saved, noting whether it still matches the written entry.
        fn noteMember(state: *const State, agent: *agents.Agent, count: *usize, same: *bool, profiled: *bool) void {
            const id = SessionRuntime.savedSessionId(agent) orelse return;
            const profile = profileName(agent);
            same.* = same.* and matchesWritten(state, count.*, id, profile);
            profiled.* = profiled.* or !std.mem.eql(u8, profile, profiles.main_name);
            count.* += 1;
        }

        /// Leaves the record as it was on disk when listing the instances
        /// failed; the next pass of the main loop tries again.
        fn dropRecordUpdate(app: *App, err: anyerror) void {
            app.instances.clearWritten(app.alloc);
            debug_trace.logf("host", "host_record_update_dropped err={s}", .{@errorName(err)});
        }

        /// The profile instance `agent` runs in: `main` unless one was applied.
        fn profileName(agent: *const agents.Agent) []const u8 {
            return agent.profile.profile.name;
        }

        fn matchesWritten(state: *const State, index: usize, id: []const u8, profile: []const u8) bool {
            if (index >= state.written.items.len) return false;
            const entry = state.written.items[index];
            return std.mem.eql(u8, entry.id, id) and std.mem.eql(u8, entry.profile, profile);
        }

        /// Lists `agent` with its profile when its session is saved.
        fn appendWritten(app: *App, agent: *agents.Agent) !void {
            const saved = SessionRuntime.savedSessionId(agent) orelse return;
            const id = try app.alloc.dupe(u8, saved);
            errdefer app.alloc.free(id);
            const profile = try app.alloc.dupe(u8, profileName(agent));
            errdefer app.alloc.free(profile);
            try app.instances.written.append(app.alloc, .{ .id = id, .profile = profile });
        }

        fn withHostsDir(app: *App, comptime body: fn (*App, []const u8) anyerror!void) void {
            const home = io_mod.homeDir() orelse {
                debug_trace.logf("host", "host_record_skipped reason=no_home", .{});
                return;
            };
            const dir = profile_paths.hostsDir(app.alloc, home) catch |err| {
                debug_trace.logf("host", "host_record_skipped reason=hosts_dir err={s}", .{@errorName(err)});
                return;
            };
            defer app.alloc.free(dir);
            body(app, dir) catch |err| {
                debug_trace.logf("host", "host_record_failed err={s}", .{@errorName(err)});
            };
        }

        fn writeRecord(app: *App, dir: []const u8) anyerror!void {
            const state = &app.instances;
            const sessions = try app.alloc.alloc([]const u8, state.written.items.len);
            defer app.alloc.free(sessions);
            const names = try app.alloc.alloc(?[]const u8, state.written.items.len);
            defer app.alloc.free(names);
            for (state.written.items, sessions, names) |entry, *id, *name| {
                id.* = entry.id;
                name.* = entry.profile;
            }
            try host_record.write(app.alloc, dir, .{
                .group_id = &state.group_id,
                .updated_ms = io_mod.milliTimestamp(),
                .sessions = sessions,
                .profiles = names,
            });
            debug_trace.eventf("host", "host_record_written", .{}, "group={s} sessions={d}", .{ &state.group_id, state.written.items.len });
        }

        fn removeRecord(app: *App, dir: []const u8) anyerror!void {
            try host_record.remove(app.alloc, dir, &app.instances.group_id);
            debug_trace.eventf("host", "host_record_removed", .{}, "group={s}", .{&app.instances.group_id});
        }

        /// Keeps the folder to the newest records when a new group starts.
        fn pruneRecords(app: *App, dir: []const u8) anyerror!void {
            var loaded = try host_record.loadAll(app.alloc, dir);
            defer loaded.deinit();
            _ = try host_record.pruneOldest(app.alloc, dir, loaded.records, &app.instances.group_id);
        }

        /// Brings back the group of the session the first instance resumed
        /// at startup. The first instance runs in the profile its session
        /// ran in, unless `--profile` named one. Every other session its
        /// record lists comes back as an instance in its own profile with
        /// its saved conversation, after the first and in their saved order,
        /// and the host keeps the group's id. A session that is gone, such
        /// as one deleted since, is left out, and the record follows; any
        /// other that can't load is skipped with a notice. The first
        /// instance stays on screen. Runs before the first instance takes a
        /// turn: startup and the startup picker call it before the main loop
        /// reads input. Records past the newest `host_record.max_records`
        /// are removed on the way.
        pub fn restoreGroup(app: *App) void {
            const resumed = SessionRuntime.activeSessionId(&app.main_agent) orelse return;
            const home = io_mod.homeDir() orelse {
                debug_trace.logf("host", "host_restore_skipped reason=no_home", .{});
                return;
            };
            const dir = profile_paths.hostsDir(app.alloc, home) catch |err| {
                debug_trace.logf("host", "host_restore_failed err={s}", .{@errorName(err)});
                return;
            };
            defer app.alloc.free(dir);
            var loaded = host_record.loadAll(app.alloc, dir) catch |err| {
                debug_trace.logf("host", "host_restore_failed err={s}", .{@errorName(err)});
                return;
            };
            defer loaded.deinit();
            const chosen = host_record.chooseRestore(app.alloc, loaded.records, resumed) catch |err| {
                debug_trace.logf("host", "host_restore_failed session={s} err={s}", .{ resumed, @errorName(err) });
                return;
            };
            _ = host_record.pruneOldest(app.alloc, dir, loaded.records, if (chosen) |value| value.group_id else null) catch |err| {
                debug_trace.logf("host", "host_record_prune_failed err={s}", .{@errorName(err)});
            };
            var restore = chosen orelse return;
            defer restore.deinit(app.alloc);
            if (restore.group_id.len == host_record.group_id_len) {
                @memcpy(&app.instances.group_id, restore.group_id);
                app.instances.has_group = true;
            }
            debug_trace.eventf("host", "host_restore", .{}, "group={s} sessions={d} profile={s}", .{
                restore.group_id,
                restore.others.len,
                restore.profile orelse "none",
            });
            if (restore.profile) |name| if (app.instances.seed.profile_name == null) restoreFirstProfile(app, name);
            for (restore.others) |member| {
                _ = launchResumed(app, member.id, member.profile) catch |err| {
                    debug_trace.logf("host", "host_restore_skipped session={s} err={s}", .{ member.id, @errorName(err) });
                    if (err == error.SessionNotFound) continue;
                    var prefix_buf: [192]u8 = undefined;
                    const prefix = std.mem.print(&prefix_buf, "Couldn't bring back session {s} with this one", .{member.id}) catch "Couldn't bring back a session with this one";
                    writeFailure(app, .neutral, prefix, member.profile, err);
                    continue;
                };
            }
        }

        /// Launches another instance on the host and shows it. A failure
        /// leaves the host as it was and says why.
        pub fn launchAndShow(app: *App, profile_name: ?[]const u8) !void {
            // With no name, `/launch` starts the launch's own profile, so the
            // launch's mode wins. A name chooses that profile and its mode,
            // even the launch profile's.
            const starter: Starter = if (profile_name == null) .startup else .later_launch;
            const child = launch(app, profile_name, starter) catch |err| {
                debug_trace.logf("host", "instance launch failed profile={s} err={s}", .{ profile_name orelse "default", @errorName(err) });
                writeFailure(app, .@"error", "Couldn't start another fx instance", profile_name, err);
                return;
            };
            try AgentsRuntime.show(app, child);
        }

        /// Opens the instances startup was asked for after the first one: the
        /// resumed session's group first, then fresh ones up to
        /// `--instances` or the test hook. The first stays on screen. One
        /// that fails to start stops the rest and says how many are open.
        pub fn launchStartupInstances(app: *App) void {
            if (app.instances.restore_pending) {
                app.instances.restore_pending = false;
                restoreGroup(app);
            }
            while (app.instances.launched < app.instances.startup_count) {
                _ = launch(app, null, .startup) catch |err| {
                    debug_trace.logf("host", "startup instance launch failed index={d} err={s}", .{ app.instances.launched, @errorName(err) });
                    var prefix_buf: [128]u8 = undefined;
                    const prefix = std.mem.print(&prefix_buf, "Started {d} of {d} fx instances", .{
                        AgentsRuntime.openInstanceCount(app),
                        app.instances.startup_count + 1,
                    }) catch "Couldn't start every fx instance";
                    writeFailure(app, .@"error", prefix, null, err);
                    return;
                };
            }
        }

        /// `/close`: closes the instance on screen and every subagent in its
        /// tree. The agent on the row above it in the agent list takes over,
        /// or the next instance when it is the first row, and the host keeps
        /// running, the first instance included. Closing the only open
        /// instance ends the host, as `/exit` does.
        pub fn closeOnScreen(app: *App) !void {
            if (app.agent_on_screen) |child| if (child.agent.role == .subagent) {
                try status_note.showOn(app, .{ .topic = "instances", .tone = .neutral, .body = "/close closes an fx instance. This screen is a subagent's." });
                return;
            };
            if (AgentsRuntime.openInstanceCount(app) <= 1) {
                AgentsRuntime.decideExit(app, agents.screenAgentOf(app));
                return;
            }
            if (app.agent_on_screen) |child| {
                try AgentsRuntime.closeInstance(app, child);
                return;
            }
            try AgentsRuntime.closeFirstInstance(app);
        }

        /// Writes `prefix`, then why it failed: what a profile that won't
        /// load says, as `fx --profile` does, or `failureText`'s sentence.
        fn writeFailure(app: *App, tone: types.NoticeTone, prefix: []const u8, profile_name: ?[]const u8, err: anyerror) void {
            const reason = if (profile_name) |name| app_profile_runtime.failureReason(app.alloc, name) catch null else null;
            defer if (reason) |text| app.alloc.free(text);
            const body = if (reason) |text|
                app.alloc.print("{s}: {s}", .{ prefix, text }) catch return
            else
                app.alloc.print("{s}: {s}.", .{ prefix, failureText(err) }) catch return;
            defer app.alloc.free(body);
            app.writeDomainNotice(.{ .topic = "instances", .tone = tone, .body = body }, true) catch |write_err| {
                debug_trace.logf("host", "instance_notice_dropped err={s}", .{@errorName(write_err)});
            };
        }

        /// Puts the first instance back in profile `name`, the one its
        /// resumed session ran in. One that can't load leaves it in the
        /// launch profile, with a notice saying why.
        fn restoreFirstProfile(app: *App, name: []const u8) void {
            if (std.mem.eql(u8, name, profileName(&app.main_agent))) return;
            app.applyFirstInstanceProfile(name) catch |err| {
                debug_trace.logf("host", "host_restore_profile_failed name={s} err={s}", .{ name, @errorName(err) });
                const reason = app_profile_runtime.failureReason(app.alloc, name) catch null;
                defer if (reason) |text| app.alloc.free(text);
                const body = if (reason) |text|
                    app.alloc.print("Couldn't use profile '{s}', which this session ran in: {s}", .{ name, text }) catch return
                else
                    app.alloc.print("Couldn't use profile '{s}', which this session ran in: {s}.", .{ name, failureText(err) }) catch return;
                defer app.alloc.free(body);
                // Best-effort notice on an already-failing profile restore path.
                app.writeDomainNotice(.{ .topic = "instances", .tone = .@"error", .body = body }, true) catch {};
            };
        }
    };
}
