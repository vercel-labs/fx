const std = @import("std");
const collections = @import("../shared/collections.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const types = @import("../shared/types.zig");
const profiles = @import("../profiles/profiles.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const tool_placement = @import("../config/tool_placement.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const toolbox = @import("../tooling/toolbox.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");

const Allocator = std.mem.Allocator;

fn permissionRank(mode: types.PermissionMode) u2 {
    return switch (mode) {
        .ask => 0,
        .auto => 1,
        .yolo => 2,
    };
}

/// The mode a child that asks for `requested` runs in: never above `parent`, the mode of the session it works
/// for, whoever wrote the profile that asks (`RULES.md` S7).
fn capChildMode(parent: types.PermissionMode, requested: types.PermissionMode) types.PermissionMode {
    return if (permissionRank(requested) > permissionRank(parent)) parent else requested;
}

pub const Error = error{
    OutOfMemory,
    ChildNotAttached,
    InvalidControlRecord,
    StoreUnavailable,
    HostAuthorityUnavailable,
};

pub const HostAuthority = struct {
    generation: u64,
    tools: [][]u8,
    integrations: [][]u8,
    rules: types.PermissionRuleSet,
    grants: []types.PermissionGrant,
    permission_state: session_permission_state.State = .{},
    mcp_view: ?mcp_access.View = null,

    pub fn capture(
        alloc: Allocator,
        tools: []const []const u8,
        integrations: []const []const u8,
        rules: types.PermissionRuleSet,
        grants: []const types.PermissionGrant,
    ) !HostAuthority {
        return captureWithPermissionStateAndMcpView(
            alloc,
            tools,
            integrations,
            rules,
            grants,
            .{},
            null,
        );
    }

    pub fn captureWithPermissionStateAndMcpView(
        alloc: Allocator,
        tools: []const []const u8,
        integrations: []const []const u8,
        rules: types.PermissionRuleSet,
        grants: []const types.PermissionGrant,
        permission_state: session_permission_state.State,
        mcp_view: ?*const mcp_access.View,
    ) !HostAuthority {
        const owned_tools = try child_state.cloneStrings(alloc, tools);
        errdefer freeStrings(alloc, owned_tools);
        const owned_integrations = try child_state.cloneStrings(alloc, integrations);
        errdefer freeStrings(alloc, owned_integrations);
        var owned_rules = try types.dupePermissionRuleSet(alloc, rules);
        errdefer owned_rules.deinit(alloc);
        const owned_permission_state = try session_permission_state.projectForChild(
            alloc,
            permission_state,
            &.{},
        );
        errdefer {
            var value = owned_permission_state;
            value.deinit(alloc);
        }
        var owned_mcp_view = if (mcp_view) |view| try view.clone(alloc) else null;
        errdefer if (owned_mcp_view) |*view| view.deinit(alloc);
        return .{
            .generation = hostGeneration(
                tools,
                integrations,
                rules,
                grants,
                owned_permission_state,
                mcp_view,
            ),
            .tools = owned_tools,
            .integrations = owned_integrations,
            .rules = owned_rules,
            .grants = try types.dupePermissionGrantSlice(alloc, grants),
            .permission_state = owned_permission_state,
            .mcp_view = owned_mcp_view,
        };
    }

    pub fn deinit(self: *HostAuthority, alloc: Allocator) void {
        freeStrings(alloc, self.tools);
        freeStrings(alloc, self.integrations);
        self.rules.deinit(alloc);
        types.freePermissionGrantSlice(alloc, self.grants);
        self.permission_state.deinit(alloc);
        if (self.mcp_view) |*mcp_view| mcp_view.deinit(alloc);
        self.* = undefined;
    }
};

pub const HostResolver = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (
        ?*anyopaque,
        Allocator,
        []const u8,
    ) HostResolveError!HostAuthority,
    /// The permission mode the user chose on a child's own screen, if any.
    /// It wins over the child's profile and the work's mode, as main's
    /// choice wins over its launch profile.
    child_permission_mode_fn: ?*const fn (?*anyopaque, []const u8) ?types.PermissionMode = null,
    /// Saved-session permission state on a child's own screen, if any.
    /// Only `.deny` rules are merged; read errors fail closed.
    child_permission_state_fn: ?*const fn (?*anyopaque, Allocator, []const u8) HostResolveError!session_permission_state.State = null,
    /// The permission mode agent `parent_id` works in now: an instance's
    /// own, or a subagent's as the host that started it resolves it. A
    /// child with no mode of its own follows it on each tool call, or its
    /// profile's mode where that is stricter. Without it, or when it returns
    /// null, a child keeps the mode its work was sent under.
    parent_permission_mode_fn: ?*const fn (?*anyopaque, Allocator, []const u8) ?types.PermissionMode = null,
    /// fx's own tools, MCP integrations, and MCP view for root `root_id`,
    /// before any profile: what a profile that sets tools or MCP servers
    /// chooses from, even past its parent's. Without it, such a profile
    /// narrows its parent's instead.
    base_fn: ?*const fn (?*anyopaque, Allocator, []const u8) HostResolveError!HostAuthority = null,

    fn resolveBase(self: HostResolver, alloc: Allocator, root_id: []const u8) Error!?HostAuthority {
        const base_fn = self.base_fn orelse return null;
        return try base_fn(self.context, alloc, root_id);
    }

    fn childPermissionMode(self: HostResolver, child_id: []const u8) ?types.PermissionMode {
        const mode_fn = self.child_permission_mode_fn orelse return null;
        return mode_fn(self.context, child_id);
    }

    fn parentPermissionMode(self: HostResolver, alloc: Allocator, parent_id: []const u8) ?types.PermissionMode {
        const mode_fn = self.parent_permission_mode_fn orelse return null;
        return mode_fn(self.context, alloc, parent_id);
    }

    fn resolve(
        self: HostResolver,
        alloc: Allocator,
        root_id: []const u8,
    ) Error!HostAuthority {
        return self.resolve_fn(self.context, alloc, root_id);
    }
};

pub const HostResolveError = error{
    OutOfMemory,
    HostAuthorityUnavailable,
};

const LiveAuthority = struct {
    generation: u64,
    root_id: []const u8,
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_mode: types.PermissionMode,
    /// The child's view of MCP tools, which names each tool's permission name
    /// and identity for its rules and grants (`decideToolAuthority`).
    mcp_view: ?*const mcp_access.View = null,
};

pub const Snapshot = struct {
    child_id: []u8,
    root_id: []u8,
    generation: u64,
    tools: [][]u8,
    integrations: [][]u8,
    rules: types.PermissionRuleSet,
    grants: []types.PermissionGrant,
    permission_state: session_permission_state.State = .{},
    permission_mode: types.PermissionMode,
    mcp_view: ?mcp_access.View = null,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.root_id);
        freeStrings(alloc, self.tools);
        freeStrings(alloc, self.integrations);
        self.rules.deinit(alloc);
        types.freePermissionGrantSlice(alloc, self.grants);
        self.permission_state.deinit(alloc);
        if (self.mcp_view) |*mcp_view| mcp_view.deinit(alloc);
        self.* = undefined;
    }

    pub fn view(self: *const Snapshot) LiveAuthority {
        return .{
            .generation = self.generation,
            .root_id = self.root_id,
            .tools = self.tools,
            .integrations = self.integrations,
            .rules = self.rules,
            .grants = self.grants,
            .permission_mode = self.permission_mode,
            .mcp_view = if (self.mcp_view) |*mcp_view| mcp_view else null,
        };
    }
};

/// The profile each child started in, kept for the life of the process, so a
/// running child keeps it whatever is saved later. A child saved with what its
/// profile set (`started_with`) takes that, whatever the profile files say now;
/// only the profile's prompt is read again, by name. A child saved with only a
/// name loads it the first time its authority is resolved, from the fx home
/// and the session's workspace root, as `fx --profile` does in the directory
/// it runs in.
pub const ProfileCache = struct {
    /// Where profiles load from: the fx home, and the workspace root of the
    /// session whose children these are, which the child registry holds
    /// (`child_state.V2Children.workspace`). Both borrowed.
    pub const LoadRoots = struct { home: ?[]const u8, workspace_root: ?[]const u8 };

    alloc: Allocator,
    roots: LoadRoots,
    mutex: std.Io.Mutex = .init,
    /// Keyed by child id, owned. Entries live until `deinit`.
    entries: collections.StringArrayMap(*profiles.Held) = .empty,
    /// Why the profile of a child could not be loaded the last time it was
    /// tried, keyed by child id, owned. A later load that works removes it.
    failures: collections.StringArrayMap([]u8) = .empty,

    /// The profile `child_id` runs in, taking `saved` or else loading `name`
    /// the first time. A profile that cannot be loaded fails closed: the child
    /// gets no authority at all rather than more than its profile gives.
    pub fn get(self: *ProfileCache, child_id: []const u8, name: []const u8, saved: ?started_with_mod.StartedWith) Error!*const profiles.Profile {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.entries.get(child_id)) |held| return &held.profile;
        const held = try self.alloc.create(profiles.Held);
        errdefer self.alloc.destroy(held);
        held.* = .{};
        if (saved) |facts| {
            try self.restore(held, child_id, self.roots.home, self.roots.workspace_root, name, facts);
        } else {
            var failure: ?[]u8 = null;
            defer if (failure) |message| self.alloc.free(message);
            held.replace(self.alloc, self.roots.home, self.roots.workspace_root, name, "", &failure) catch |err| {
                const reason = failure orelse @errorName(err);
                debug_trace.eventf("profile", "profile_failed", .{}, "child={s} name={s} reason={s}", .{ child_id, name, reason });
                if (err == error.OutOfMemory) return error.OutOfMemory;
                self.noteFailure(child_id, reason);
                return error.HostAuthorityUnavailable;
            };
            debug_trace.eventf("profile", "profile_reloaded", .{}, "child={s} name={s} source={s} reason=no_saved_copy", .{ child_id, name, @tagName(held.profile.source) });
            self.clearFailure(child_id);
        }
        errdefer held.deinit();
        const key = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(key);
        try self.entries.put(self.alloc, key, held);
        return &held.profile;
    }

    /// Builds into `held` the profile `saved` describes for `name`. Its prompt
    /// is not saved: it is read again by name from the folder of the saved
    /// source alone, the fx home for a profile of the user's own and the
    /// session's workspace root for a repository's, so a profile of the same
    /// name in the other can neither take the prompt away nor supply its own.
    /// Without the file there, or for a built-in profile, the child has no
    /// profile prompt.
    fn restore(
        self: *ProfileCache,
        held: *profiles.Held,
        child_id: []const u8,
        home: ?[]const u8,
        workspace_root: ?[]const u8,
        name: []const u8,
        saved: started_with_mod.StartedWith,
    ) Allocator.Error!void {
        var next = std.heap.ArenaAllocator.init(self.alloc);
        errdefer next.deinit();
        const arena = next.allocator();
        const facts = try started_with_mod.dupe(arena, saved);
        var profile = started_with_mod.toProfile(facts, try arena.dupe(u8, name));
        var prompt: []const u8 = "none";
        switch (saved.source) {
            .builtin => {},
            .home, .project => {
                const roots = try profiles.Roots.init(
                    arena,
                    if (saved.source == .home) home else null,
                    if (saved.source == .project) workspace_root else null,
                );
                var failure: ?[]const u8 = null;
                if (profiles.load(arena, roots, name, &failure)) |loaded| {
                    // With one folder to look in, only a built-in of the same name can answer instead.
                    if (loaded.source == saved.source) {
                        profile.prompt = loaded.prompt;
                        profile.prompt_mode = loaded.prompt_mode;
                        prompt = "read";
                    } else prompt = "not_in_source";
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => prompt = "not_loaded",
                }
            },
        }
        held.* = .{ .arena = next, .profile = profile };
        self.clearFailure(child_id);
        debug_trace.eventf("profile", "profile_restored", .{}, "child={s} name={s} source={s} prompt={s}", .{ child_id, name, @tagName(saved.source), prompt });
    }

    /// Under the mutex.
    fn noteFailure(self: *ProfileCache, child_id: []const u8, message: []const u8) void {
        const text = self.alloc.dupe(u8, message) catch return self.failureNoteDropped(child_id);
        if (self.failures.getPtr(child_id)) |known| {
            self.alloc.free(known.*);
            known.* = text;
            return;
        }
        const key = self.alloc.dupe(u8, child_id) catch {
            self.alloc.free(text);
            return self.failureNoteDropped(child_id);
        };
        self.failures.put(self.alloc, key, text) catch {
            self.alloc.free(key);
            self.alloc.free(text);
            self.failureNoteDropped(child_id);
        };
    }

    /// The parent then sees the failure without the profile's name.
    fn failureNoteDropped(_: *ProfileCache, child_id: []const u8) void {
        debug_trace.logf("profile", "profile failure note dropped child={s} reason=out_of_memory", .{child_id});
    }

    /// Under the mutex.
    fn clearFailure(self: *ProfileCache, child_id: []const u8) void {
        const removed = self.failures.fetchSwapRemove(child_id) orelse return;
        self.alloc.free(removed.key);
        self.alloc.free(removed.value);
    }

    /// Why the profile of `child_id` could not be loaded, if the last try
    /// failed, in `alloc`, which names the profile.
    pub fn failureOf(self: *ProfileCache, alloc: Allocator, child_id: []const u8) Allocator.Error!?[]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const message = self.failures.get(child_id) orelse return null;
        return try alloc.dupe(u8, message);
    }

    /// The profile `child_id` was given, if its authority was resolved.
    pub fn find(self: *ProfileCache, child_id: []const u8) ?*const profiles.Profile {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const held = self.entries.get(child_id) orelse return null;
        return &held.profile;
    }

    pub fn deinit(self: *ProfileCache) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.alloc.destroy(entry.value_ptr.*);
        }
        self.entries.deinit(self.alloc);
        var failed = self.failures.iterator();
        while (failed.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.failures.deinit(self.alloc);
        self.* = undefined;
    }
};

pub const Resolver = struct {
    children: *child_state.V2Children,
    root_id: []const u8 = "",
    host: HostResolver,

    /// Where a child's stored profile is loaded. A child with a profile and
    /// no cache gets no authority.
    profiles: ?*ProfileCache = null,

    /// Whether these children may start subagents of their own. fx nests
    /// two levels, an agent's subagents and theirs, so a subagent's own
    /// host clears it and its children are never given `subagent`.
    children_nest: bool = true,

    /// The host's tools behind toolbox, read when a child's tools are
    /// decided, so a profile that lists one keeps toolbox to reach it.
    /// Unset, they are toolbox's defaults.
    toolbox_behind: ?*const tool_placement.Behind = null,

    /// The authority of the work main started on child `child_id`, which
    /// must still be active.
    pub fn resolve(
        self: *Resolver,
        alloc: Allocator,
        child_id: []const u8,
    ) Error!Snapshot {
        return self.resolveWith(alloc, child_id, .work);
    }

    /// The authority of a turn on child `child_id` that no work of main's
    /// started, such as one the user typed on its screen: the same as
    /// a run's, with `permission_mode` in place of the work's where the host
    /// can't say the parent's current mode. The child's profile still
    /// narrows its tools, and its own mode still wins.
    pub fn resolveForUser(
        self: *Resolver,
        alloc: Allocator,
        child_id: []const u8,
        permission_mode: types.PermissionMode,
    ) Error!Snapshot {
        return self.resolveWith(alloc, child_id, .{ .user = permission_mode });
    }

    const Basis = union(enum) { work, user: types.PermissionMode };

    /// The permission mode child `child_id` works in now, whatever its work
    /// was sent under: the mode chosen on its own screen, else its
    /// profile's, never above the one its parent works in now, else the
    /// parent's. Its tool calls are
    /// decided in this mode, and the host that started it asks here for
    /// the mode its own subagents follow. Reads the registry without the
    /// store lock, so the main loop can call it while a save runs.
    pub fn currentMode(self: *Resolver, alloc: Allocator, child_id: []const u8) Error!types.PermissionMode {
        return self.liveMode(alloc, child_id, null);
    }

    /// `currentMode`, but a turn the user typed (`user_mode`) stands in for
    /// the mode its work was sent under, as `resolveForUser` decides it. It
    /// reads only the registry and the hosts' modes and frees its own copies
    /// in a short-lived arena before returning, so its hooks can ask it at
    /// every event. The allocator argument is kept for callers and is unused.
    pub fn liveMode(
        self: *Resolver,
        _: Allocator,
        child_id: []const u8,
        user_mode: ?types.PermissionMode,
    ) Error!types.PermissionMode {
        domain.validateId(child_id) catch return error.ChildNotAttached;
        domain.validateId(self.root_id) catch return error.ChildNotAttached;
        var scratch = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const own_mode = self.host.childPermissionMode(child_id);
        const parent_mode = if (own_mode == null) self.host.parentPermissionMode(alloc, self.root_id) else null;
        const store = child_state.Store{ .children = self.children, .parent_id = self.root_id };
        var registry = store.load(alloc) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
        defer registry.deinit(alloc);
        const child = registry.findById(child_id) orelse return error.ChildNotAttached;
        // Without its parent's mode it keeps the one its work was sent
        // under, or ask with no work.
        const sent: types.PermissionMode = user_mode orelse if (child.active) |work| work.permission_mode else .ask;
        // A read for the screen and the tool checks: it traces nothing (`RULES.md` A4), so a frame that asks for
        // the mode writes no line; the resolve that works the mode out does (`resolveWith`).
        return modeFor(own_mode, try self.profileOf(child_id, child.*), parent_mode orelse sent).mode;
    }

    /// The profile child `child` runs in, from what it saved or else loaded by
    /// its name the first time. A child with a profile and no cache gets no
    /// authority.
    fn profileOf(self: *Resolver, child_id: []const u8, child: child_state.Child) Error!?*const profiles.Profile {
        const name = child.profile orelse return null;
        const cache = self.profiles orelse return error.HostAuthorityUnavailable;
        return try cache.get(child_id, name, child.started_with);
    }

    /// Why the profile of child `child_id` could not be loaded the last time
    /// its authority was resolved, in `alloc`, or null when it could, or the
    /// child has none. The message names the profile.
    pub fn profileFailure(self: *Resolver, alloc: Allocator, child_id: []const u8) Allocator.Error!?[]u8 {
        const cache = self.profiles orelse return null;
        return cache.failureOf(alloc, child_id);
    }

    /// A child's mode, and the mode its profile asked for when the session's capped it.
    const ModeDecision = struct {
        mode: types.PermissionMode,
        /// The profile's mode, when it was looser than the session's and so did not apply.
        capped_from: ?types.PermissionMode = null,
    };

    /// A child's mode, given `own_mode` (the mode chosen on its own screen,
    /// read before the parent's) and `inherited`, the mode of the session it
    /// works for: `own_mode` if set, else the stricter of its profile's and
    /// `inherited`, else `inherited`. It writes nothing, so every read of the
    /// mode may call it.
    fn modeFor(
        own_mode: ?types.PermissionMode,
        profile: ?*const profiles.Profile,
        inherited: types.PermissionMode,
    ) ModeDecision {
        if (own_mode) |own| return .{ .mode = own };
        const value = profile orelse return .{ .mode = inherited };
        const requested = profiles.permissionMode(value, inherited);
        const mode = capChildMode(inherited, requested);
        return .{ .mode = mode, .capped_from = if (mode != requested) requested else null };
    }

    fn resolveWith(
        self: *Resolver,
        alloc: Allocator,
        child_id: []const u8,
        basis: Basis,
    ) Error!Snapshot {
        domain.validateId(child_id) catch return error.ChildNotAttached;
        domain.validateId(self.root_id) catch return error.ChildNotAttached;
        const store = child_state.Store{ .children = self.children, .parent_id = self.root_id };
        const work_generation = blk: {
            var lock = store.acquireLock();
            defer lock.release();
            var registry = store.load(alloc) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.StoreUnavailable,
            };
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildNotAttached;
            if (basis == .work and child.active == null) return error.ChildNotAttached;
            break :blk child.work_generation;
        };

        // Host resolution may connect MCP servers; parent state observation must remain available.
        var host = try self.host.resolve(alloc, self.root_id);
        defer host.deinit(alloc);
        // Read the child's own screen mode before its parent's, both outside
        // the store lock, so an atomic reset clearing the child and lowering
        // the parent cannot pair an old looser parent with a cleared child.
        const own_mode = self.host.childPermissionMode(child_id);
        const parent_mode = if (own_mode == null) self.host.parentPermissionMode(alloc, self.root_id) else null;

        const current = blk: {
            var lock = store.acquireLock();
            defer lock.release();
            var registry = store.load(alloc) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.StoreUnavailable,
            };
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildNotAttached;
            const sent = switch (basis) {
                .work => (child.active orelse return error.ChildNotAttached).permission_mode,
                .user => |value| value,
            };
            // Work replaced since the first read is no longer this run's. A
            // user's turn belongs to no work.
            if (basis == .work and child.work_generation != work_generation) return error.ChildNotAttached;
            const profile = try self.profileOf(child_id, child.*);
            // It follows its parent's current mode, and keeps the one its
            // work was sent under only where the host can't say it.
            const inherited = parent_mode orelse sent;
            break :blk .{
                .inherited = inherited,
                .decision = modeFor(own_mode, profile, inherited),
                .profile = profile,
            };
        };
        // Traced here, where fx works out the mode for a run or a typed turn, never on a read for the screen.
        if (current.decision.capped_from) |asked| {
            debug_trace.eventf("profile", "profile_mode_capped", .{}, "child={s} name={s} parent={s} asked={s}", .{
                child_id,
                current.profile.?.name,
                @tagName(current.inherited),
                @tagName(asked),
            });
        }

        // A profile that sets tools or MCP servers decides them from fx's
        // own, even past what the parent has; what it leaves unset is the
        // parent's.
        const sets_tools = if (current.profile) |profile| profiles.setsTools(profile) else false;
        const sets_mcp = if (current.profile) |profile| profiles.setsMcpServers(profile) else false;
        var base: ?HostAuthority = if (sets_tools or sets_mcp) try self.host.resolveBase(alloc, self.root_id) else null;
        defer if (base) |*value| value.deinit(alloc);
        const tool_source = if (sets_tools) if (base) |*value| value.tools else host.tools else host.tools;
        const integration_source = if (sets_mcp) if (base) |*value| value.integrations else host.integrations else host.integrations;
        const view_source: ?*const mcp_access.View = view: {
            if (sets_mcp) if (base) |*value| break :view if (value.mcp_view) |*view| view else null;
            break :view if (host.mcp_view) |*view| view else null;
        };
        const host_generation = if (base) |value| host.generation ^ std.math.rotl(u64, value.generation, 1) else host.generation;

        const owned_child_id = try alloc.dupe(u8, child_id);
        errdefer alloc.free(owned_child_id);
        const owned_root_id = try alloc.dupe(u8, self.root_id);
        errdefer alloc.free(owned_root_id);
        const behind = if (self.toolbox_behind) |value| value.slice() else &toolbox.default_behind;
        const tools = try cloneKeptTools(alloc, tool_source, current.profile, self.children_nest, behind);
        errdefer freeStrings(alloc, tools);
        // The profile's server scope first, then the host's deny rules in the
        // mode the child runs in (its profile may set one apart from its
        // host's): full access ignores them, as it does on every MCP path.
        const scoped = try cloneIntegrations(alloc, integration_source, current.profile, view_source);
        defer freeStrings(alloc, scoped);
        const integrations = try cloneWithoutDeniedMcp(alloc, scoped, view_source, current.decision.mode, host.rules);
        errdefer freeStrings(alloc, integrations);
        var rules = try types.dupePermissionRuleSet(alloc, host.rules);
        errdefer rules.deinit(alloc);
        var permission_state = session_permission_state.dupe(
            alloc,
            host.permission_state,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidControlRecord,
        };
        errdefer permission_state.deinit(alloc);
        if (self.host.child_permission_state_fn) |state_fn| {
            var child_rules = try state_fn(self.host.context, alloc, child_id);
            defer child_rules.deinit(alloc);
            session_permission_state.mergeDenied(alloc, &permission_state, child_rules) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
        }
        var mcp_view = if (view_source) |view| try view.clone(alloc) else null;
        errdefer if (mcp_view) |*view| view.deinit(alloc);
        if (mcp_view) |*view| {
            try rebindMcpViewOwnership(alloc, view, child_id, self.root_id);
            if (current.profile) |profile| try narrowMcpView(alloc, view, profile);
        }
        return .{
            .child_id = owned_child_id,
            .root_id = owned_root_id,
            .generation = authorityGeneration(
                child_id,
                self.root_id,
                host_generation,
                current.decision.mode,
                tools,
                integrations,
                permission_state,
                mcp_view,
            ),
            .tools = tools,
            .integrations = integrations,
            .rules = rules,
            .grants = try types.dupePermissionGrantSlice(alloc, host.grants),
            .permission_state = permission_state,
            .permission_mode = current.decision.mode,
            .mcp_view = mcp_view,
        };
    }
};

const ToolAuthorityDecision = enum { allow, ask, deny, unavailable };

pub fn decideToolAuthority(
    alloc: Allocator,
    live: LiveAuthority,
    workspace_root: []const u8,
    tool_name: []const u8,
    target: []const u8,
    target_kind: permissions.PermissionTargetKind,
) !ToolAuthorityDecision {
    if (!contains(live.tools, tool_name) and
        !contains(live.integrations, tool_name))
    {
        return .unavailable;
    }
    if (live.permission_mode == .yolo) return .allow;
    if (mcpCheckOf(live, tool_name, target)) |mcp| {
        return switch (permissions.mcpRuleDecision(live.rules, mcp.select, mcp.names)) {
            // A tool the child's view does not list has no known permission
            // name, so an allow can't be checked against it and asks.
            .allow => if (mcp.listed) .allow else .ask,
            .deny => .deny,
            .ask, .none => if (permissions.mcpGrantMatch(live.grants, mcp.grant_name, mcp.grant_target) != null) .allow else .ask,
        };
    }
    const permission_name = tool_admission.permissionNameForTool(tool_name, target_kind);
    return switch (try permissions.ruleDecisionFor(
        alloc,
        live.rules,
        workspace_root,
        permission_name,
        target,
        target_kind,
    )) {
        .allow => .allow,
        .deny => .deny,
        .ask, .none => if (permissions.sessionGrantAllowed(
            live.grants,
            permission_name,
            target,
        )) .allow else .ask,
    };
}

/// What a live check reads for an MCP tool, the way admission reads it: the
/// rules by both of its names (`permissions.mcpRuleDecision`, which also holds
/// a deny or ask by an older fx's alias), and a grant by its exact identity
/// (`permissions.mcpGrantMatch`). A call of the tool comes as its alias; an
/// open of it as `mcp_select_tool` with the alias as its target. A tool the
/// child's view does not list keeps its alias for every name, and an allow
/// of it asks. Null for any other call, and for an open of a server.
const McpCheck = struct {
    select: ?[]const u8,
    names: permissions.McpNames,
    grant_name: []const u8,
    grant_target: []const u8,
    /// Whether the child's view lists the tool, so its names are known.
    listed: bool,
};

fn mcpCheckOf(live: LiveAuthority, tool_name: []const u8, target: []const u8) ?McpCheck {
    const open = std.mem.eql(u8, tool_name, "mcp_select_tool");
    const alias = if (open) target else tool_name;
    if (!types.isMcpToolName(alias)) return null;
    const known: ?mcp_access.ToolIdentity = if (live.mcp_view) |view| view.tool(alias) else null;
    if (open and known == null) if (live.mcp_view) |view| {
        for (view.servers) |server| if (std.mem.eql(u8, server.name, alias)) return null;
    };
    const permission_name = if (known) |tool| tool.permissionName() else alias;
    return .{
        .select = if (open) "mcp_select_tool" else null,
        .names = .{ .alias = alias, .permission = permission_name },
        .grant_name = if (open) "mcp_select_tool" else permission_name,
        .grant_target = if (known) |tool| tool.identity orelse alias else alias,
        .listed = known != null,
    };
}

fn rebindMcpViewOwnership(
    alloc: Allocator,
    view: *mcp_access.View,
    child_id: []const u8,
    parent_id: []const u8,
) !void {
    const owner = try alloc.dupe(u8, child_id);
    errdefer alloc.free(owner);
    const parent = try alloc.dupe(u8, parent_id);
    alloc.free(view.owner_id);
    alloc.free(view.parent_id);
    view.owner_id = owner;
    view.parent_id = parent;
}

fn hashOptionalString(hash: *std.crypto.hash.sha2.Sha256, value: ?[]const u8) void {
    if (value) |text| {
        hash.update(&.{1});
        hashString(hash, text);
    } else {
        hash.update(&.{0});
    }
}

fn hashMcpView(hash: *std.crypto.hash.sha2.Sha256, mcp_view: ?*const mcp_access.View) void {
    if (mcp_view) |view| {
        hash.update(&.{1});
        hashU64(hash, view.runtime_generation);
        hashString(hash, view.owner_id);
        hashString(hash, view.parent_id);
        hashU64(hash, view.servers.len);
        for (view.servers) |server| hashString(hash, server.name);
        hashU64(hash, view.tools.len);
        for (view.tools) |tool| {
            hashString(hash, tool.server_name);
            hashString(hash, tool.name);
            hashOptionalString(hash, tool.permission_name);
            hashOptionalString(hash, tool.identity);
        }
    } else {
        hash.update(&.{0});
    }
}

fn hashPermissionState(hash: *std.crypto.hash.sha2.Sha256, permission_state: session_permission_state.State) void {
    hashU64(hash, permission_state.version);
    hashU64(hash, permission_state.next_generation);
    hashU64(hash, permission_state.rules.items.len);
    for (permission_state.rules.items) |rule| {
        hashU64(hash, rule.id.value);
        hashU64(hash, rule.generation);
        hashString(hash, @tagName(rule.key.kind));
        hashString(hash, rule.key.canonical);
        hashString(hash, @tagName(rule.decision));
    }
}

fn hostGeneration(
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.host-authority.v6\x00");
    hashU64(&hash, tools.len);
    for (tools) |tool| hashString(&hash, tool);
    hashU64(&hash, integrations.len);
    for (integrations) |integration| hashString(&hash, integration);
    hashU64(&hash, rules.rules.len);
    for (rules.rules) |rule| {
        hashString(&hash, rule.permission);
        hashString(&hash, rule.pattern);
        hashString(&hash, @tagName(rule.action));
        hashU64(&hash, @intFromBool(rule.inherited));
    }
    hashU64(&hash, grants.len);
    for (grants) |grant| {
        hashString(&hash, grant.tool_name);
        hashString(&hash, grant.target_path);
        hashU64(&hash, grant.shell_epoch);
    }
    hashPermissionState(&hash, permission_state);
    hashMcpView(&hash, mcp_view);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .little);
}

fn authorityGeneration(
    child_id: []const u8,
    root_id: []const u8,
    host_generation: u64,
    permission_mode: types.PermissionMode,
    tools: []const []const u8,
    integrations: []const []const u8,
    permission_state: session_permission_state.State,
    mcp_view: ?mcp_access.View,
) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.live-authority.v5\x00");
    hashString(&hash, child_id);
    hashString(&hash, root_id);
    hashU64(&hash, host_generation);
    hashString(&hash, @tagName(permission_mode));
    hashU64(&hash, tools.len);
    for (tools) |tool| hashString(&hash, tool);
    hashU64(&hash, integrations.len);
    for (integrations) |integration| hashString(&hash, integration);
    hashPermissionState(&hash, permission_state);
    hashMcpView(&hash, if (mcp_view) |*view| view else null);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const value = std.mem.readInt(u64, digest[0..8], .little);
    return if (value == 0) 1 else value;
}

fn contains(values: []const []const u8, value: []const u8) bool {
    for (values) |candidate| {
        if (std.mem.eql(u8, candidate, value)) return true;
    }
    return false;
}

/// The host's tools a child may use: all of them, or with a profile only
/// those it allows, `behind` naming the ones the run keeps behind toolbox.
/// `subagent` is among them only when the child `nests`.
fn cloneKeptTools(
    alloc: Allocator,
    values: []const []const u8,
    profile: ?*const profiles.Profile,
    nests: bool,
    behind: []const []const u8,
) ![][]u8 {
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        if (!nests and std.mem.eql(u8, name, "subagent")) continue;
        if (profile) |value| if (!profiles.allowsTool(value, name, behind)) continue;
        try kept.append(alloc, name);
    }
    return child_state.cloneStrings(alloc, kept.items);
}

/// The host's MCP integrations a child may use: with a profile, only the
/// servers it allows.
/// Keeps only the MCP servers `profile` allows, and their tools, so a
/// profiled child cannot even find the others, as its integrations cannot
/// name them.
/// Narrows `host`'s MCP integrations and view to the servers `profile` sets,
/// as an instance's own profile narrows what its tree starts from. A profile
/// that sets none leaves them.
pub fn narrowHostToMcpServers(alloc: Allocator, host: *HostAuthority, profile: *const profiles.Profile) !void {
    if (!profiles.setsMcpServers(profile)) return;
    const integrations = try cloneIntegrations(alloc, host.integrations, profile, if (host.mcp_view) |*view| view else null);
    freeStrings(alloc, host.integrations);
    host.integrations = integrations;
    if (host.mcp_view) |*view| try narrowMcpView(alloc, view, profile);
}

fn narrowMcpView(alloc: Allocator, view: *mcp_access.View, profile: *const profiles.Profile) !void {
    // Both kept lists are allocated before anything in `view` moves or is
    // freed, so a failed allocation leaves `view` whole for its owner to free.
    var server_count: usize = 0;
    for (view.servers) |server| {
        if (profiles.allowsMcpServer(profile, server.name)) server_count += 1;
    }
    var tool_count: usize = 0;
    for (view.tools) |tool| {
        if (profiles.allowsMcpServer(profile, tool.server_name)) tool_count += 1;
    }
    const servers = try alloc.alloc(mcp_access.ServerIdentity, server_count);
    errdefer alloc.free(servers);
    const tools = try alloc.alloc(mcp_access.ToolIdentity, tool_count);

    var kept: usize = 0;
    for (view.servers) |*server| {
        if (profiles.allowsMcpServer(profile, server.name)) {
            servers[kept] = server.*;
            kept += 1;
        } else server.deinit(alloc);
    }
    kept = 0;
    for (view.tools) |*tool| {
        if (profiles.allowsMcpServer(profile, tool.server_name)) {
            tools[kept] = tool.*;
            kept += 1;
        } else tool.deinit(alloc);
    }
    alloc.free(view.servers);
    alloc.free(view.tools);
    view.servers = servers;
    view.tools = tools;
}

/// The MCP integrations in `values` that `profile` keeps. Each is an MCP
/// tool's name, kept when its server, as `view` names it, is one the profile
/// allows; a name `view` doesn't know is taken as a server's own name.
fn cloneIntegrations(
    alloc: Allocator,
    values: []const []const u8,
    profile: ?*const profiles.Profile,
    view: ?*const mcp_access.View,
) ![][]u8 {
    const value = profile orelse return child_state.cloneStrings(alloc, values);
    if (!profiles.setsMcpServers(value)) return child_state.cloneStrings(alloc, values);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        const server = if (view) |known| if (known.tool(name)) |tool| tool.server_name else name else name;
        if (profiles.allowsMcpServer(value, server)) try kept.append(alloc, name);
    }
    return child_state.cloneStrings(alloc, kept.items);
}

/// `values`, MCP tool names, without the ones a deny rule names by the
/// alias or by the tool's permission name in `view`, except for an agent in full access
/// (`permissions.mcpRules`). The hosts list every loaded tool, so this is the
/// one place the rules cut a subagent's integrations.
fn cloneWithoutDeniedMcp(
    alloc: Allocator,
    values: []const []const u8,
    view: ?*const mcp_access.View,
    mode: types.PermissionMode,
    rules: types.PermissionRuleSet,
) ![][]u8 {
    const used = permissions.mcpRules(mode, rules);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        const permission_name = if (view) |known| if (known.tool(name)) |tool| tool.permissionName() else name else name;
        if (permissions.mcpRulesHide(used, .{ .alias = name, .permission = permission_name })) continue;
        try kept.append(alloc, name);
    }
    return child_state.cloneStrings(alloc, kept.items);
}

fn freeStrings(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

fn hashString(hash: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    hashU64(hash, value.len);
    hash.update(value);
}

fn hashU64(hash: *std.crypto.hash.sha2.Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    hash.update(&bytes);
}

test "a child's mode is the stricter of its parent's and the one it asks for, for every pair" {
    const Case = struct { parent: types.PermissionMode, requested: types.PermissionMode, expected: types.PermissionMode };
    const cases = [_]Case{
        .{ .parent = .ask, .requested = .ask, .expected = .ask },
        .{ .parent = .ask, .requested = .auto, .expected = .ask },
        .{ .parent = .ask, .requested = .yolo, .expected = .ask },
        .{ .parent = .auto, .requested = .ask, .expected = .ask },
        .{ .parent = .auto, .requested = .auto, .expected = .auto },
        .{ .parent = .auto, .requested = .yolo, .expected = .auto },
        .{ .parent = .yolo, .requested = .ask, .expected = .ask },
        .{ .parent = .yolo, .requested = .auto, .expected = .auto },
        .{ .parent = .yolo, .requested = .yolo, .expected = .yolo },
    };
    const mode_count = std.enums.values(types.PermissionMode).len;
    try std.testing.expectEqual(mode_count * mode_count, cases.len);
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, capChildMode(case.parent, case.requested));
    }
}

test "tool authority refuses a tool the host lacks" {
    const alloc = std.testing.allocator;
    const decision = try decideToolAuthority(alloc, .{
        .generation = 1,
        .root_id = "root",
        .tools = &.{"read_file"},
        .integrations = &.{},
        .rules = .{},
        .grants = &.{},
        .permission_mode = .yolo,
    }, "/tmp", "subagent", "subagent", .none);
    try std.testing.expectEqual(ToolAuthorityDecision.unavailable, decision);
}

test "a subagent's live check reads an MCP tool's rules by both names and its grants by exact identity" {
    const alloc = std.testing.allocator;
    // `read.page` on `files`: a hashed alias, the permission name `read_page` would have too.
    const alias = "mcp_files_read_page_1ab767d02ee36b6a";
    var servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("files") }};
    var tools = [_]mcp_access.ToolIdentity{.{
        .name = @constCast(alias),
        .server_name = @constCast("files"),
        .permission_name = @constCast("mcp_files_read_page"),
        .identity = @constCast("5:filesread.page"),
    }};
    const view = mcp_access.View{
        .runtime_generation = 1,
        .owner_id = @constCast("child"),
        .parent_id = @constCast("root"),
        .servers = &servers,
        .tools = &tools,
    };
    const rule = struct {
        fn of(permission: []const u8, pattern: []const u8, action: types.PermissionAction) types.PermissionRule {
            return .{ .permission = @constCast(permission), .pattern = @constCast(pattern), .action = action };
        }
    }.of;
    const unlisted = "mcp_files_write_page_0123456789abcdef";
    const Case = struct { rules: []const types.PermissionRule, grants: []const types.PermissionGrant = &.{}, tool: []const u8 = alias, target: []const u8 = "mcp_files_read_page", expected: ToolAuthorityDecision };
    for ([_]Case{
        // A deny of every MCP tool and an ask by the permission name: the later ask holds, so the child asks.
        .{ .rules = &.{ rule("mcp_*", "*", .deny), rule("mcp_files_read_page", "*", .ask) }, .expected = .ask },
        // An allow by the alias runs it; an allow by the permission name alone asks.
        .{ .rules = &.{ rule("mcp_*", "*", .deny), rule(alias, "*", .allow) }, .expected = .allow },
        .{ .rules = &.{rule("mcp_files_read_page", "*", .allow)}, .expected = .ask },
        // A deny by the permission name stops it beside a broad allow.
        .{ .rules = &.{ rule("mcp_*", "*", .allow), rule("mcp_files_read_page", "*", .deny) }, .expected = .deny },
        // A grant covers only the exact identity, never as a pattern.
        .{ .rules = &.{rule("mcp_files_read_page", "*", .ask)}, .grants = &.{.{ .tool_name = @constCast("mcp_files_read_page"), .target_path = @constCast("5:filesread.page"), .shell_epoch = 0 }}, .expected = .allow },
        .{ .rules = &.{rule("mcp_files_read_page", "*", .ask)}, .grants = &.{.{ .tool_name = @constCast("mcp_files_read_page"), .target_path = @constCast("5:filesread*"), .shell_epoch = 0 }}, .expected = .ask },
        // An open is decided as mcp_select_tool on either name; a server's open is not an MCP tool's.
        .{ .rules = &.{rule("mcp_select_tool", "mcp_files_read_page", .deny)}, .tool = "mcp_select_tool", .target = alias, .expected = .deny },
        .{ .rules = &.{ rule("mcp_select_tool", "*", .deny), rule("mcp_select_tool", "mcp_files_read_page", .ask) }, .tool = "mcp_select_tool", .target = alias, .expected = .ask },
        .{ .rules = &.{rule("mcp_select_tool", "mcp_files_read_page", .deny)}, .tool = "mcp_select_tool", .target = "files", .expected = .ask },
        // A tool the view does not list, such as one whose server's list fx could not read: its names are unknown, so
        // an allow asks, by its alias or a wildcard, for a call or an open; a deny by its alias still denies.
        .{ .rules = &.{rule(unlisted, "*", .allow)}, .tool = unlisted, .target = unlisted, .expected = .ask },
        .{ .rules = &.{rule("mcp_*", "*", .allow)}, .tool = unlisted, .target = unlisted, .expected = .ask },
        .{ .rules = &.{rule("mcp_select_tool", unlisted, .allow)}, .tool = "mcp_select_tool", .target = unlisted, .expected = .ask },
        .{ .rules = &.{ rule("mcp_*", "*", .allow), rule(unlisted, "*", .deny) }, .tool = unlisted, .target = unlisted, .expected = .deny },
    }, 0..) |case, index| {
        const live = LiveAuthority{
            .generation = 1,
            .root_id = "root",
            .tools = &.{"mcp_select_tool"},
            .integrations = &.{ alias, unlisted },
            .rules = .{ .rules = @constCast(case.rules) },
            .grants = case.grants,
            .permission_mode = .ask,
            .mcp_view = &view,
        };
        const decided = try decideToolAuthority(alloc, live, "/tmp/workspace", case.tool, case.target, .none);
        if (decided != case.expected) std.debug.print("case {d}: {t}\n", .{ index, decided });
        try std.testing.expectEqual(case.expected, decided);
    }
}

test "a session approval lets an asked action run, and never a tool the child lacks or a denied one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = "/tmp/workspace/app/page.tsx";
    // The grants a file change's approval offers: the workspace tree.
    const approved = try permissions.suggestedSessionGrants(arena, "/tmp/workspace", "write_file", target, .path_create_parent, 0);
    const asking = LiveAuthority{
        .generation = 1,
        .root_id = "root",
        .tools = &.{"write_file"},
        .integrations = &.{},
        .rules = .{},
        .grants = &.{},
        .permission_mode = .ask,
    };

    try std.testing.expectEqual(
        ToolAuthorityDecision.ask,
        try decideToolAuthority(alloc, asking, "/tmp/workspace", "write_file", target, .path_create_parent),
    );

    var approved_authority = asking;
    approved_authority.grants = approved;
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, approved_authority, "/tmp/workspace", "write_file", target, .path_create_parent),
    );
    // Another subagent of the same instance reads the same grants.
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, approved_authority, "/tmp/workspace", "write_file", "/tmp/workspace/other/file.txt", .path_create_parent),
    );

    var lacking = approved_authority;
    lacking.tools = &.{"read_file"};
    try std.testing.expectEqual(
        ToolAuthorityDecision.unavailable,
        try decideToolAuthority(alloc, lacking, "/tmp/workspace", "write_file", target, .path_create_parent),
    );

    var denied = approved_authority;
    var deny_rules = [_]types.PermissionRule{.{ .permission = @constCast("write_file"), .pattern = @constCast("*"), .action = .deny }};
    denied.rules = .{ .rules = &deny_rules };
    try std.testing.expectEqual(
        ToolAuthorityDecision.deny,
        try decideToolAuthority(alloc, denied, "/tmp/workspace", "write_file", target, .path_create_parent),
    );
}

test "decideToolAuthority maps shell run to run_command and shell interact/stop to terminal" {
    const alloc = std.testing.allocator;
    const workspace = "/tmp/workspace";
    const run_target = "/tmp/workspace::echo hello";
    const cases = [_]struct {
        label: []const u8,
        rules: [2]types.PermissionRule,
        expected_run: ToolAuthorityDecision,
        expected_terminal: ToolAuthorityDecision,
    }{
        .{
            .label = "allow terminal, deny run_command",
            .rules = .{
                .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .allow },
                .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .deny },
            },
            .expected_run = .deny,
            .expected_terminal = .allow,
        },
        .{
            .label = "deny terminal, allow run_command",
            .rules = .{
                .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .deny },
                .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .allow },
            },
            .expected_run = .allow,
            .expected_terminal = .deny,
        },
        .{
            .label = "ask terminal, allow run_command",
            .rules = .{
                .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .ask },
                .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .allow },
            },
            .expected_run = .allow,
            .expected_terminal = .ask,
        },
        .{
            .label = "allow terminal, ask run_command",
            .rules = .{
                .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .allow },
                .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .ask },
            },
            .expected_run = .ask,
            .expected_terminal = .allow,
        },
    };
    for (cases) |case| {
        var rules = case.rules;
        const live = LiveAuthority{
            .generation = 1,
            .root_id = "root",
            .tools = &.{"shell"},
            .integrations = &.{},
            .rules = .{ .rules = &rules },
            .grants = &.{},
            .permission_mode = .ask,
        };
        try std.testing.expectEqual(
            case.expected_run,
            try decideToolAuthority(alloc, live, workspace, "shell", run_target, .command_cwd),
        );
        // shell interact and shell stop both arrive with target_kind = .none
        try std.testing.expectEqual(
            case.expected_terminal,
            try decideToolAuthority(alloc, live, workspace, "shell", "", .none),
        );
    }
}

test "decideToolAuthority separates run_command and terminal grants and maps renamed command tools" {
    const shell_snapshot = @import("../terminal/shell_snapshot.zig");
    const alloc = std.testing.allocator;
    const workspace = "/tmp/workspace";
    const run_target = "/tmp/workspace::echo hi";
    const epoch = shell_snapshot.processOwner().approvalEpoch();

    const run_grant = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("run_command"), .target_path = @constCast("echo hi"), .shell_epoch = epoch },
    };
    const live_run_grant = LiveAuthority{
        .generation = 1,
        .root_id = "root",
        .tools = &.{"shell"},
        .integrations = &.{},
        .rules = .{},
        .grants = &run_grant,
        .permission_mode = .ask,
    };
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, live_run_grant, workspace, "shell", run_target, .command_cwd),
    );
    try std.testing.expectEqual(
        ToolAuthorityDecision.ask,
        try decideToolAuthority(alloc, live_run_grant, workspace, "shell", "", .none),
    );

    const terminal_grant = [_]types.PermissionGrant{
        .{ .tool_name = @constCast("terminal"), .target_path = @constCast("*"), .shell_epoch = epoch },
    };
    const live_terminal_grant = LiveAuthority{
        .generation = 1,
        .root_id = "root",
        .tools = &.{"shell"},
        .integrations = &.{},
        .rules = .{},
        .grants = &terminal_grant,
        .permission_mode = .ask,
    };
    try std.testing.expectEqual(
        ToolAuthorityDecision.ask,
        try decideToolAuthority(alloc, live_terminal_grant, workspace, "shell", run_target, .command_cwd),
    );
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, live_terminal_grant, workspace, "shell", "", .none),
    );

    // A renamed command-authority tool with .command_cwd maps to run_command/bash,
    // not to its tool name or terminal; with .none it uses its own name.
    var renamed_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("custom_exec"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .deny },
    };
    const live_renamed = LiveAuthority{
        .generation = 1,
        .root_id = "root",
        .tools = &.{"custom_exec"},
        .integrations = &.{},
        .rules = .{ .rules = &renamed_rules },
        .grants = &.{},
        .permission_mode = .ask,
    };
    try std.testing.expectEqual(
        ToolAuthorityDecision.deny,
        try decideToolAuthority(alloc, live_renamed, workspace, "custom_exec", run_target, .command_cwd),
    );
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, live_renamed, workspace, "custom_exec", "", .none),
    );
}

test "narrowing an MCP view to a profile's servers leaves it whole when an allocation fails" {
    const Narrow = struct {
        fn run(alloc: Allocator, profile: *const profiles.Profile) !void {
            var servers = [_]mcp_access.ServerIdentity{
                .{ .name = @constCast("github") },
                .{ .name = @constCast("slack") },
            };
            var tools = [_]mcp_access.ToolIdentity{
                .{ .name = @constCast("github_issue"), .server_name = @constCast("github") },
                .{ .name = @constCast("slack_post"), .server_name = @constCast("slack") },
            };
            const source = mcp_access.View{
                .runtime_generation = 1,
                .owner_id = @constCast("root"),
                .parent_id = @constCast("root"),
                .servers = &servers,
                .tools = &tools,
            };
            var view = try source.clone(alloc);
            defer view.deinit(alloc);
            try narrowMcpView(alloc, &view, profile);
            try std.testing.expectEqual(@as(usize, 1), view.servers.len);
            try std.testing.expectEqualStrings("github", view.servers[0].name);
            try std.testing.expectEqual(@as(usize, 1), view.tools.len);
            try std.testing.expectEqualStrings("github_issue", view.tools[0].name);
        }
    };
    const profile = profiles.Profile{ .name = "reviewer", .description = "Reviewer", .source = .home, .mcp_servers = &.{"github"} };
    // Without in-place resizing, a list can't shrink where it is, so every
    // allocation the narrowing needs can fail.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Narrow.run, .{&profile});
}

test "authority capture permits registry access and rejects changed work" {
    const Fixture = struct {
        const Change = enum { none, finish, replace, permission, sibling, host_failure };
        store: child_state.Store,
        change: Change,
        calls: usize = 0,

        fn resolve(raw: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            var lock = self.store.acquireLock();
            defer lock.release();
            var registry = self.store.load(alloc) catch return error.HostAuthorityUnavailable;
            defer registry.deinit(alloc);
            switch (self.change) {
                .none => {},
                .host_failure => return error.HostAuthorityUnavailable,
                .finish, .replace => {
                    registry.finish(alloc, "authority-child", "work-one", .completed, null) catch
                        return error.HostAuthorityUnavailable;
                    if (self.change != .finish) {
                        var work = child_state.ActiveWork{
                            .id = try alloc.dupe(u8, "work-two"),
                            .message = try alloc.dupe(u8, "replacement"),
                            .created_at_ms = 2,
                        };
                        defer work.deinit(alloc);
                        _ = registry.startPersistentWork(alloc, "worker", null, work) catch
                            return error.HostAuthorityUnavailable;
                    }
                },
                .permission => {
                    registry.children[0].active.?.permission_mode = .auto;
                    registry.generation += 1;
                },
                .sibling => {
                    var work = child_state.ActiveWork{
                        .id = try alloc.dupe(u8, "sibling-work"),
                        .message = try alloc.dupe(u8, "independent work"),
                        .created_at_ms = 2,
                    };
                    defer work.deinit(alloc);
                    registry.appendOneOff(alloc, "authority-sibling", work) catch
                        return error.HostAuthorityUnavailable;
                },
            }
            self.store.save(alloc, registry) catch return error.HostAuthorityUnavailable;
            return HostAuthority.capture(alloc, &.{ "read_file", "subagent" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };

    const alloc = std.testing.allocator;
    for (std.enums.values(Fixture.Change)) |change| {
        // A parent for each change: v2 children are never removed (D22).
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        const store = parent.stateStore();
        var registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer registry.deinit(alloc);
        var work = child_state.ActiveWork{
            .id = try alloc.dupe(u8, "work-one"),
            .message = try alloc.dupe(u8, "original"),
            .permission_mode = .ask,
            .created_at_ms = 1,
        };
        defer work.deinit(alloc);
        try registry.appendPersistent(alloc, "authority-child", "worker", "", work);
        try store.save(alloc, registry);
        var fixture = Fixture{ .store = store, .change = change };
        var resolver = Resolver{
            .children = &parent.children,
            .root_id = parent.parent.id(),
            .host = .{ .context = &fixture, .resolve_fn = Fixture.resolve },
        };
        try std.testing.expectError(error.ChildNotAttached, resolver.resolve(alloc, "missing-child"));
        try std.testing.expectEqual(@as(usize, 0), fixture.calls);
        switch (change) {
            .finish, .replace => try std.testing.expectError(
                error.ChildNotAttached,
                resolver.resolve(alloc, "authority-child"),
            ),
            .host_failure => try std.testing.expectError(
                error.HostAuthorityUnavailable,
                resolver.resolve(alloc, "authority-child"),
            ),
            .none, .permission, .sibling => {
                var snapshot = try resolver.resolve(alloc, "authority-child");
                defer snapshot.deinit(alloc);
                try std.testing.expectEqual(
                    if (change == .permission) types.PermissionMode.auto else types.PermissionMode.ask,
                    snapshot.permission_mode,
                );
                // A child keeps `subagent` like any tool its parent holds.
                try std.testing.expectEqual(@as(usize, 2), snapshot.tools.len);
                try std.testing.expectEqualStrings("read_file", snapshot.tools[0]);
                try std.testing.expectEqualStrings("subagent", snapshot.tools[1]);
                var host = try HostAuthority.capture(alloc, &.{ "read_file", "subagent" }, &.{}, .{}, &.{});
                defer host.deinit(alloc);
                try std.testing.expectEqual(
                    authorityGeneration("authority-child", parent.parent.id(), host.generation, snapshot.permission_mode, snapshot.tools, snapshot.integrations, snapshot.permission_state, snapshot.mcp_view),
                    snapshot.generation,
                );
            },
        }
        try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    }
}

test "a subagent's own children are never given subagent, so fx nests two levels" {
    const Fixture = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            return HostAuthority.capture(alloc, &.{ "read_file", "subagent" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-one"),
        .message = try alloc.dupe(u8, "original"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try registry.appendPersistent(alloc, "authority-child", "worker", "", work);
    try store.save(alloc, registry);
    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Fixture.resolve },
        .children_nest = false,
    };
    // Neither the work its parent sent nor a turn typed on its screen.
    for ([_]bool{ false, true }) |typed| {
        var snapshot = if (typed)
            try resolver.resolveForUser(alloc, "authority-child", .ask)
        else
            try resolver.resolve(alloc, "authority-child");
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), snapshot.tools.len);
        try std.testing.expectEqualStrings("read_file", snapshot.tools[0]);
    }
}

test "a subagent's profile narrows its tools, integrations, MCP view, and mode, and keeps them while it runs" {
    const Host = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
            var servers = [_]mcp_access.ServerIdentity{
                .{ .name = @constCast("github") },
                .{ .name = @constCast("slack") },
            };
            var tools = [_]mcp_access.ToolIdentity{
                .{ .name = @constCast("github_issue"), .server_name = @constCast("github") },
                .{ .name = @constCast("slack_post"), .server_name = @constCast("slack") },
            };
            const view = mcp_access.View{
                .runtime_generation = 1,
                .owner_id = @constCast(root_id),
                .parent_id = @constCast(root_id),
                .servers = &servers,
                .tools = &tools,
            };
            return HostAuthority.captureWithPermissionStateAndMcpView(alloc, &.{ "read_file", "write_file", "subagent" }, &.{ "github_issue", "slack_post" }, .{}, &.{}, .{}, &view) catch
                return error.OutOfMemory;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "fxhome/.fx/agents/reviewer");
    const writeProfile = struct {
        fn run(dir: std.Io.Dir, json: []const u8) !void {
            var file = try dir.createFile(io_mod.getIo(), "fxhome/.fx/agents/reviewer/profile.json", .{});
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), json);
        }
    }.run;
    try writeProfile(tmp.dir, "{\"description\": \"Reviewer\", \"tools\": [\"read_file\"], \"mcp_servers\": [\"github\"], \"permission_mode\": \"auto\"}");
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fxhome");
    defer alloc.free(fx_home);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "profiled-child", work);
    try registry.setProfile(alloc, "profiled-child", "reviewer");
    try registry.appendOneOff(alloc, "plain-child", work);
    try store.save(alloc, registry);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = Resolver{ .children = &parent.children, .root_id = parent.parent.id(), .host = .{ .resolve_fn = Host.resolve }, .profiles = &cache };

    var profiled = try resolver.resolve(alloc, "profiled-child");
    defer profiled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), profiled.tools.len);
    try std.testing.expectEqualStrings("read_file", profiled.tools[0]);
    // An integration is an MCP tool, kept by the server the MCP view names.
    try std.testing.expectEqual(@as(usize, 1), profiled.integrations.len);
    try std.testing.expectEqualStrings("github_issue", profiled.integrations[0]);
    // Its MCP view has only the servers its profile allows, and their tools.
    try std.testing.expectEqual(@as(usize, 1), profiled.mcp_view.?.servers.len);
    try std.testing.expectEqualStrings("github", profiled.mcp_view.?.servers[0].name);
    try std.testing.expectEqual(@as(usize, 1), profiled.mcp_view.?.tools.len);
    try std.testing.expectEqualStrings("github_issue", profiled.mcp_view.?.tools[0].name);
    // A profile's mode never goes above its session's: auto, asked for by
    // a child whose work was sent under ask, stays ask.
    try std.testing.expectEqual(types.PermissionMode.ask, profiled.permission_mode);

    // Saving the profile again does not change a child that started in it.
    try writeProfile(tmp.dir, "{\"description\": \"Reviewer\", \"tools\": [\"write_file\"]}");
    var again = try resolver.resolve(alloc, "profiled-child");
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings("read_file", again.tools[0]);

    var plain = try resolver.resolve(alloc, "plain-child");
    defer plain.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), plain.tools.len);
    try std.testing.expectEqual(types.PermissionMode.ask, plain.permission_mode);
    try std.testing.expectEqual(@as(usize, 2), plain.mcp_view.?.servers.len);
    try std.testing.expectEqual(@as(usize, 2), plain.mcp_view.?.tools.len);

    // Without a place to load it, a profiled child gets no authority at all.
    resolver.profiles = null;
    try std.testing.expectError(error.HostAuthorityUnavailable, resolver.resolve(alloc, "profiled-child"));
}

test "a profile that sets tools or MCP servers decides them from fx's own, and one that sets neither copies its parent" {
    const Views = struct {
        fn capture(alloc: Allocator, root_id: []const u8, tools: []const []const u8, server_names: []const []const u8) HostResolveError!HostAuthority {
            var servers: [2]mcp_access.ServerIdentity = undefined;
            var server_tools: [2]mcp_access.ToolIdentity = undefined;
            for (server_names, 0..) |name, index| {
                servers[index] = .{ .name = @constCast(name) };
                server_tools[index] = .{ .name = @constCast(if (std.mem.eql(u8, name, "github")) "github_issue" else "slack_post"), .server_name = @constCast(name) };
            }
            const view = mcp_access.View{
                .runtime_generation = 1,
                .owner_id = @constCast(root_id),
                .parent_id = @constCast(root_id),
                .servers = servers[0..server_names.len],
                .tools = server_tools[0..server_names.len],
            };
            return HostAuthority.captureWithPermissionStateAndMcpView(alloc, tools, server_names, .{}, &.{}, .{}, &view) catch
                return error.OutOfMemory;
        }
        // The parent has only read_file and GitHub.
        fn parent(_: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
            return capture(alloc, root_id, &.{"read_file"}, &.{"github"});
        }
        // fx has more tools and both servers.
        fn base(_: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
            return capture(alloc, root_id, &.{ "read_file", "write_file", "shell", "subagent" }, &.{ "github", "slack" });
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const profiles_json = [_]struct { name: []const u8, json: []const u8 }{
        .{ .name = "builder", .json = "{\"description\": \"Builder\", \"tools\": [\"*\", \"!subagent\"], \"mcp_servers\": [\"slack\"]}" },
        .{ .name = "quiet", .json = "{\"description\": \"Sets nothing\"}" },
    };
    for (profiles_json) |entry| {
        var path_buf: [96]u8 = undefined;
        const dir_path = try std.mem.print(&path_buf, "fxhome/.fx/agents/{s}", .{entry.name});
        try tmp.dir.createDirPath(io_mod.getIo(), dir_path);
        var file_buf: [128]u8 = undefined;
        const file_path = try std.mem.print(&file_buf, "{s}/profile.json", .{dir_path});
        var file = try tmp.dir.createFile(io_mod.getIo(), file_path, .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), entry.json);
    }
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fxhome");
    defer alloc.free(fx_home);
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "build"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "builder-child", work);
    try registry.setProfile(alloc, "builder-child", "builder");
    try registry.appendOneOff(alloc, "quiet-child", work);
    try registry.setProfile(alloc, "quiet-child", "quiet");
    try store.save(alloc, registry);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Views.parent, .base_fn = Views.base },
        .profiles = &cache,
    };

    // The builder's tools and servers are its profile's, past the parent's.
    var builder = try resolver.resolve(alloc, "builder-child");
    defer builder.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), builder.tools.len);
    for ([_][]const u8{ "read_file", "write_file", "shell" }) |name| try std.testing.expect(contains(builder.tools, name));
    try std.testing.expect(!contains(builder.tools, "subagent"));
    try std.testing.expectEqual(@as(usize, 1), builder.integrations.len);
    try std.testing.expectEqualStrings("slack", builder.integrations[0]);
    try std.testing.expectEqual(@as(usize, 1), builder.mcp_view.?.servers.len);
    try std.testing.expectEqualStrings("slack", builder.mcp_view.?.servers[0].name);

    // A profile that sets neither is a copy of its parent.
    var quiet = try resolver.resolve(alloc, "quiet-child");
    defer quiet.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), quiet.tools.len);
    try std.testing.expectEqualStrings("read_file", quiet.tools[0]);
    try std.testing.expectEqualStrings("github", quiet.integrations[0]);
    try std.testing.expectEqualStrings("github", quiet.mcp_view.?.servers[0].name);

    // Without fx's own set to choose from, a profile narrows its parent's.
    resolver.host.base_fn = null;
    var narrowed = try resolver.resolve(alloc, "builder-child");
    defer narrowed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), narrowed.tools.len);
    try std.testing.expectEqualStrings("read_file", narrowed.tools[0]);
    try std.testing.expectEqual(@as(usize, 0), narrowed.integrations.len);
}

test "a turn no work started is limited by the child's profile and the user's mode, and only for a known child" {
    const Host = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            return HostAuthority.capture(alloc, &.{ "read_file", "write_file", "subagent" }, &.{ "github", "slack" }, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "fxhome/.fx/agents/reviewer");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "fxhome/.fx/agents/reviewer/profile.json", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Reviewer\", \"tools\": [\"read_file\"], \"permission_mode\": \"auto\"}");
    }
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fxhome");
    defer alloc.free(fx_home);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "profiled-child", work);
    try registry.setProfile(alloc, "profiled-child", "reviewer");
    try registry.appendOneOff(alloc, "plain-child", work);
    // Main's work on both has ended.
    try registry.finish(alloc, "profiled-child", "work-1", .completed, null);
    try registry.finish(alloc, "plain-child", "work-1", .completed, null);
    try store.save(alloc, registry);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = Resolver{ .children = &parent.children, .root_id = parent.parent.id(), .host = .{ .resolve_fn = Host.resolve }, .profiles = &cache };

    // A run's authority needs main's work in flight.
    try std.testing.expectError(error.ChildNotAttached, resolver.resolve(alloc, "profiled-child"));

    // A turn the user typed is still narrowed by the profile, whose mode
    // never goes above the user's.
    var profiled = try resolver.resolveForUser(alloc, "profiled-child", .ask);
    defer profiled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), profiled.tools.len);
    try std.testing.expectEqualStrings("read_file", profiled.tools[0]);
    try std.testing.expectEqual(types.PermissionMode.ask, profiled.permission_mode);

    // Without a profile the user's mode decides, and nesting stays out.
    var plain = try resolver.resolveForUser(alloc, "plain-child", .ask);
    defer plain.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), plain.tools.len);
    try std.testing.expectEqual(types.PermissionMode.ask, plain.permission_mode);

    try std.testing.expectError(error.ChildNotAttached, resolver.resolveForUser(alloc, "missing-child", .ask));

    // A mode the user chose on a child's own screen wins over its profile's,
    // and leaves other children alone.
    const Own = struct {
        fn mode(_: ?*anyopaque, child_id: []const u8) ?types.PermissionMode {
            return if (std.mem.eql(u8, child_id, "profiled-child")) .yolo else null;
        }
    };
    resolver.host.child_permission_mode_fn = Own.mode;
    var chosen = try resolver.resolveForUser(alloc, "profiled-child", .ask);
    defer chosen.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.yolo, chosen.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), chosen.tools.len);
    var unchanged = try resolver.resolveForUser(alloc, "plain-child", .ask);
    defer unchanged.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, unchanged.permission_mode);
}

test "a child with no mode of its own follows its parent's current mode, under its profile's and its own screen's" {
    const Host = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            return HostAuthority.capture(alloc, &.{ "read_file", "write_file" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
        fn parentMode(context: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
            const mode: *const ?types.PermissionMode = @ptrCast(@alignCast(context.?));
            return mode.*;
        }
        fn ownMode(_: ?*anyopaque, child_id: []const u8) ?types.PermissionMode {
            return if (std.mem.eql(u8, child_id, "plain-child")) .auto else null;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "fxhome/.fx/agents/reviewer");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "fxhome/.fx/agents/reviewer/profile.json", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Reviewer\", \"permission_mode\": \"auto\"}");
    }
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fxhome");
    defer alloc.free(fx_home);
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    // Both children's work was sent while the parent was in ask.
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "build"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "plain-child", work);
    try registry.appendOneOff(alloc, "profiled-child", work);
    try registry.setProfile(alloc, "profiled-child", "reviewer");
    try store.save(alloc, registry);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var parent_mode: ?types.PermissionMode = .yolo;
    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .context = &parent_mode, .resolve_fn = Host.resolve, .parent_permission_mode_fn = Host.parentMode },
        .profiles = &cache,
    };

    // The parent loosened after the work was sent, and the child's next call
    // follows it, as does the mode the host reads for it.
    var loosened = try resolver.resolve(alloc, "plain-child");
    defer loosened.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.yolo, loosened.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.yolo, try resolver.currentMode(alloc, "plain-child"));

    // Tightening tightens it, and a turn the user typed follows the parent
    // too, not the mode its admission copied.
    parent_mode = .ask;
    var tightened = try resolver.resolve(alloc, "plain-child");
    defer tightened.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, tightened.permission_mode);
    var typed = try resolver.resolveForUser(alloc, "plain-child", .yolo);
    defer typed.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, typed.permission_mode);

    // A profile's mode never goes above the parent's: under ask it is ask,
    // and under full access it is the profile's own auto.
    var profiled = try resolver.resolve(alloc, "profiled-child");
    defer profiled.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, profiled.permission_mode);
    parent_mode = .yolo;
    try std.testing.expectEqual(types.PermissionMode.auto, try resolver.currentMode(alloc, "profiled-child"));

    // A mode chosen on the child's own screen wins over its parent's.
    resolver.host.child_permission_mode_fn = Host.ownMode;
    try std.testing.expectEqual(types.PermissionMode.auto, try resolver.currentMode(alloc, "plain-child"));
    resolver.host.child_permission_mode_fn = null;

    // Where the host can't say the parent's mode, the child keeps the one
    // its work was sent under, or the user's for a typed turn.
    parent_mode = null;
    var kept = try resolver.resolve(alloc, "plain-child");
    defer kept.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, kept.permission_mode);
    var kept_typed = try resolver.resolveForUser(alloc, "plain-child", .auto);
    defer kept_typed.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, kept_typed.permission_mode);

    // With no work and no parent mode, the host reads ask; an unknown child
    // has none.
    try registry.finish(alloc, "plain-child", "work-1", .completed, null);
    try store.save(alloc, registry);
    try std.testing.expectEqual(types.PermissionMode.ask, try resolver.currentMode(alloc, "plain-child"));
    parent_mode = .auto;
    try std.testing.expectEqual(types.PermissionMode.auto, try resolver.currentMode(alloc, "plain-child"));
    try std.testing.expectError(error.ChildNotAttached, resolver.currentMode(alloc, "missing-child"));
}

test "a child whose profile lists a tool kept behind toolbox keeps toolbox to reach it" {
    const alloc = std.testing.allocator;
    const host_tools = [_][]const u8{ "read_file", "glob_files", "toolbox", "skill", "subagent" };
    const profile = profiles.Profile{ .name = "finder", .description = "Finder", .source = .home, .tools = &.{"glob_files"} };
    const moved = [_][]const u8{ "install_skill", "glob_files" };
    // glob_files placed behind toolbox: the child keeps toolbox to run it.
    const kept = try cloneKeptTools(alloc, &host_tools, &profile, true, &moved);
    defer freeStrings(alloc, kept);
    try std.testing.expectEqual(@as(usize, 2), kept.len);
    try std.testing.expectEqualStrings("glob_files", kept[0]);
    try std.testing.expectEqualStrings("toolbox", kept[1]);
    // Sent directly, it needs no toolbox.
    const direct = try cloneKeptTools(alloc, &host_tools, &profile, true, &toolbox.default_behind);
    defer freeStrings(alloc, direct);
    try std.testing.expectEqual(@as(usize, 1), direct.len);
    // Without a profile, every tool is kept, and subagent only for a child
    // that nests.
    const all = try cloneKeptTools(alloc, &host_tools, null, false, &moved);
    defer freeStrings(alloc, all);
    try std.testing.expectEqual(@as(usize, 4), all.len);
    for (all) |name| try std.testing.expect(!std.mem.eql(u8, name, "subagent"));
}

/// A host whose tools, MCP servers, and mode the tests change while children
/// run, to tell what a child follows live from what it keeps.
const LiveHost = struct {
    parent_mode: ?types.PermissionMode = .ask,
    own_mode: ?types.PermissionMode = null,
    tools: []const []const u8 = &.{ "read_file", "write_file", "subagent" },
    integrations: []const []const u8 = &.{ "github_issue", "slack_post" },

    fn resolver(self: *LiveHost, children: *child_state.V2Children, root_id: []const u8, cache: *ProfileCache) Resolver {
        return .{
            .children = children,
            .root_id = root_id,
            .host = .{
                .context = self,
                .resolve_fn = resolve,
                .parent_permission_mode_fn = parentMode,
                .child_permission_mode_fn = ownMode,
                .base_fn = resolve,
            },
            .profiles = cache,
        };
    }

    fn resolve(raw: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        var servers = [_]mcp_access.ServerIdentity{
            .{ .name = @constCast("github") },
            .{ .name = @constCast("slack") },
        };
        var tools = [_]mcp_access.ToolIdentity{
            .{ .name = @constCast("github_issue"), .server_name = @constCast("github") },
            .{ .name = @constCast("slack_post"), .server_name = @constCast("slack") },
        };
        const view = mcp_access.View{
            .runtime_generation = 1,
            .owner_id = @constCast(root_id),
            .parent_id = @constCast(root_id),
            .servers = &servers,
            .tools = &tools,
        };
        return HostAuthority.captureWithPermissionStateAndMcpView(alloc, self.tools, self.integrations, .{}, &.{}, .{}, &view) catch
            return error.OutOfMemory;
    }

    fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        return self.parent_mode;
    }

    fn ownMode(raw: ?*anyopaque, _: []const u8) ?types.PermissionMode {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        return self.own_mode;
    }
};

/// What the profile `name` in `roots` set, as a child that starts in it saves.
fn startedIn(arena: Allocator, roots: profiles.Roots, name: []const u8) !started_with_mod.StartedWith {
    var failure: ?[]const u8 = null;
    const loaded = try profiles.load(arena, roots, name, &failure);
    return started_with_mod.of(&loaded);
}

test "a child keeps what its profile set when the session is resumed in another repository, or where the profile is gone" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Repository A's `reviewer` reads files and uses GitHub; B's writes files and
    // uses Slack; C has none.
    try profiles.writeTestFile(tmp.dir, "a/.fx/agents/reviewer/profile.json", "{\"description\": \"Reads\", \"tools\": [\"read_file\"], \"mcp_servers\": [\"github\"]}");
    try profiles.writeTestFile(tmp.dir, "a/.fx/agents/reviewer/prompt.md", "Review only.");
    try profiles.writeTestFile(tmp.dir, "b/.fx/agents/reviewer/profile.json", "{\"description\": \"Writes\", \"tools\": [\"write_file\"], \"mcp_servers\": [\"slack\"]}");
    try profiles.writeTestFile(tmp.dir, "b/.fx/agents/reviewer/prompt.md", "Write freely.");
    try tmp.dir.createDirPath(io_mod.getIo(), "c");
    const repo_a = try io_mod.dirRealpathAlloc(arena, tmp.dir, "a");
    const repo_b = try io_mod.dirRealpathAlloc(arena, tmp.dir, "b");
    const repo_c = try io_mod.dirRealpathAlloc(arena, tmp.dir, "c");

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    // `saved` started in A and kept what it set. `named` is as an earlier fx
    // saved it, with only the profile's name.
    try registry.appendOneOff(alloc, "saved", work);
    try registry.setProfile(alloc, "saved", "reviewer");
    try registry.setStartedWith(alloc, "saved", try startedIn(arena, try profiles.Roots.init(arena, null, repo_a), "reviewer"));
    try registry.appendOneOff(alloc, "named", work);
    try registry.setProfile(alloc, "named", "reviewer");
    try store.save(alloc, registry);

    var host: LiveHost = .{};
    // Each process starts with an empty cache, and finds the profile files
    // where it runs.
    const where = [_]struct { repo: []const u8, saved_tools: []const u8, saved_server: []const u8, named_tools: ?[]const u8, named_prompt: []const u8 }{
        .{ .repo = repo_a, .saved_tools = "read_file", .saved_server = "github_issue", .named_tools = "read_file", .named_prompt = "Review only." },
        .{ .repo = repo_b, .saved_tools = "read_file", .saved_server = "github_issue", .named_tools = "write_file", .named_prompt = "Write freely." },
        .{ .repo = repo_c, .saved_tools = "read_file", .saved_server = "github_issue", .named_tools = null, .named_prompt = "" },
    };
    for (where) |place| {
        var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = place.repo } };
        defer cache.deinit();
        var resolver = host.resolver(&parent.children, parent.parent.id(), &cache);

        var saved = try resolver.resolve(alloc, "saved");
        defer saved.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), saved.tools.len);
        try std.testing.expectEqualStrings(place.saved_tools, saved.tools[0]);
        try std.testing.expectEqual(@as(usize, 1), saved.integrations.len);
        try std.testing.expectEqualStrings(place.saved_server, saved.integrations[0]);
        try std.testing.expectEqual(@as(usize, 1), saved.mcp_view.?.servers.len);
        try std.testing.expectEqualStrings("github", saved.mcp_view.?.servers[0].name);
        try std.testing.expect((try resolver.profileFailure(alloc, "saved")) == null);
        // Only the prompt is read again, by name, so it is the one of the place
        // it runs in, or none where no profile has the name.
        const kept = cache.find("saved").?;
        const own_prompt = if (std.mem.eql(u8, place.repo, repo_a)) "Review only." else if (std.mem.eql(u8, place.repo, repo_b)) "Write freely." else "";
        try std.testing.expectEqualStrings(own_prompt, kept.prompt);

        // A child saved with only a name loads it where it runs, as before.
        if (place.named_tools) |expected| {
            var named = try resolver.resolve(alloc, "named");
            defer named.deinit(alloc);
            try std.testing.expectEqualStrings(expected, named.tools[0]);
            try std.testing.expectEqualStrings(place.named_prompt, cache.find("named").?.prompt);
            try std.testing.expect((try resolver.profileFailure(alloc, "named")) == null);
        } else {
            // Where there is none, it fails, and says which profile and why.
            try std.testing.expectError(error.HostAuthorityUnavailable, resolver.resolve(alloc, "named"));
            const message = (try resolver.profileFailure(alloc, "named")).?;
            defer alloc.free(message);
            try std.testing.expect(std.mem.startsWith(u8, message, "no profile named 'reviewer'"));
            try std.testing.expect(cache.find("named") == null);
        }
    }
}

test "what a profile left unset follows the parent live, and a mode chosen on the child's screen wins over the saved one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    const home_set: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .yolo, .tools = &.{"read_file"} };
    // `loose` set a mode and tools. `tools_only` set tools. `servers_only`
    // set MCP servers. `nothing` is fx's own `agent`.
    try registry.appendOneOff(alloc, "loose", work);
    try registry.setProfile(alloc, "loose", "loose");
    try registry.setStartedWith(alloc, "loose", home_set);
    try registry.appendOneOff(alloc, "tools-only", work);
    try registry.setProfile(alloc, "tools-only", "tools-only");
    try registry.setStartedWith(alloc, "tools-only", .{ .source = .project, .tools = &.{"read_file"} });
    try registry.appendOneOff(alloc, "servers-only", work);
    try registry.setProfile(alloc, "servers-only", "servers-only");
    try registry.setStartedWith(alloc, "servers-only", .{ .source = .home, .mcp_servers = &.{"github"} });
    try registry.appendOneOff(alloc, "nothing", work);
    try registry.setProfile(alloc, "nothing", "agent");
    try registry.setStartedWith(alloc, "nothing", .{ .source = .builtin });
    try store.save(alloc, registry);

    // The files say something else now: the profile of the same name was
    // edited, to tighten its mode among other things.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/loose/profile.json", "{\"description\": \"Edited\", \"permission_mode\": \"ask\", \"tools\": [\"write_file\"]}");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");

    // The parent starts in full access, so the saved mode, not the edited
    // file's ask, is the one the child runs in.
    var host: LiveHost = .{ .parent_mode = .yolo };
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = host.resolver(&parent.children, parent.parent.id(), &cache);

    var loose = try resolver.resolve(alloc, "loose");
    defer loose.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.yolo, loose.permission_mode);
    try std.testing.expectEqualStrings("read_file", loose.tools[0]);
    // What it did not set is the parent's: its servers.
    try std.testing.expectEqual(@as(usize, 2), loose.integrations.len);

    // The parent changes its mode, its tools, and its servers.
    host.parent_mode = .auto;
    host.tools = &.{ "read_file", "write_file", "shell", "subagent" };
    host.integrations = &.{"slack_post"};

    // A mode the profile set never goes above the parent's: the child
    // follows the parent down to auto.
    var loose_after = try resolver.resolve(alloc, "loose");
    defer loose_after.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, loose_after.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.auto, try resolver.currentMode(alloc, "loose"));
    try std.testing.expectEqual(@as(usize, 1), loose_after.integrations.len);
    try std.testing.expectEqualStrings("slack_post", loose_after.integrations[0]);

    // What a profile set only partly follows the parent for the rest.
    var tools_only = try resolver.resolve(alloc, "tools-only");
    defer tools_only.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), tools_only.tools.len);
    try std.testing.expectEqual(types.PermissionMode.auto, tools_only.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), tools_only.integrations.len);
    try std.testing.expectEqualStrings("slack_post", tools_only.integrations[0]);

    // Its servers are the profile's, but the servers that exist are the host's.
    var servers_only = try resolver.resolve(alloc, "servers-only");
    defer servers_only.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), servers_only.tools.len);
    try std.testing.expectEqual(@as(usize, 0), servers_only.integrations.len);
    host.integrations = &.{ "github_issue", "slack_post" };
    var servers_back = try resolver.resolve(alloc, "servers-only");
    defer servers_back.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), servers_back.integrations.len);
    try std.testing.expectEqualStrings("github_issue", servers_back.integrations[0]);

    // A profile of fx's own sets nothing, so the child is a copy of its parent.
    var nothing = try resolver.resolve(alloc, "nothing");
    defer nothing.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), nothing.tools.len);
    try std.testing.expectEqual(types.PermissionMode.auto, nothing.permission_mode);

    // A mode chosen on the child's own screen wins over the saved one, for
    // its work and for a turn the user types.
    host.own_mode = .ask;
    var own = try resolver.resolve(alloc, "loose");
    defer own.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, own.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.ask, try resolver.currentMode(alloc, "loose"));
    var typed = try resolver.resolveForUser(alloc, "loose", .auto);
    defer typed.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, typed.permission_mode);
    // Its tools are still the saved ones.
    try std.testing.expectEqual(@as(usize, 1), own.tools.len);
    try std.testing.expectEqualStrings("read_file", own.tools[0]);
}

test "reads of a capped child's mode write no trace line, and the resolve that works it out writes one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .auto, .created_at_ms = 1 };
    defer work.deinit(alloc);
    // The profile asks for full access; the session works in auto, so the child runs in auto.
    try registry.appendOneOff(alloc, "loose", work);
    try registry.setProfile(alloc, "loose", "loose");
    try registry.setStartedWith(alloc, "loose", .{ .source = .home, .permission_mode = .yolo });
    try store.save(alloc, registry);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const trace_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "trace.log" });
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var host: LiveHost = .{ .parent_mode = .auto };
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = host.resolver(&parent.children, parent.parent.id(), &cache);

    // The footer asks for the mode on every frame.
    for (0..5) |_| try std.testing.expectEqual(types.PermissionMode.auto, try resolver.currentMode(alloc, "loose"));
    var snapshot = try resolver.resolve(alloc, "loose");
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, snapshot.permission_mode);

    debug_trace.shutdown();
    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "home/trace.log", arena, .limited(1 << 16));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "profile_mode_capped"));
    try std.testing.expect(std.mem.find(u8, trace, "child=loose name=loose parent=auto asked=yolo") != null);
}

test "a saved profile reads its prompt from the folder of the source it started in, whatever the other has" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `reviewer` is in both folders, with a prompt in each. `shadowed` is the
    // repository's, and the user's has the name but does not parse. `home-only`
    // is the user's, and the repository's does not parse. The repository's
    // `agent` replaces fx's own, with a prompt.
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/reviewer/profile.json", "{\"description\": \"Mine\"}");
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/reviewer/prompt.md", "Mine.");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/reviewer/profile.json", "{\"description\": \"Theirs\"}");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/reviewer/prompt.md", "Theirs.");
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/shadowed/profile.json", "{not json");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/shadowed/profile.json", "{\"description\": \"Theirs\"}");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/shadowed/prompt.md", "Theirs shadowed.");
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/home-only/profile.json", "{\"description\": \"Mine\"}");
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/home-only/prompt.md", "Mine only.");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/home-only/profile.json", "{not json");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/agent/profile.json", "{\"description\": \"Theirs\", \"prompt\": \"replace\"}");
    try profiles.writeTestFile(tmp.dir, "repo/.fx/agents/agent/prompt.md", "Theirs replaces fx's own.");
    try tmp.dir.createDirPath(io_mod.getIo(), "empty");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const empty = try io_mod.dirRealpathAlloc(arena, tmp.dir, "empty");

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = repo } };
    defer cache.deinit();
    // Started in the user's profile: the user's prompt, though the repository has one.
    try std.testing.expectEqualStrings("Mine.", (try cache.get("mine", "reviewer", .{ .source = .home })).prompt);
    // Started in the repository's: the repository's prompt, though the user's
    // profile of the name hides it from a lookup by name.
    try std.testing.expectEqualStrings("Theirs.", (try cache.get("theirs", "reviewer", .{ .source = .project })).prompt);
    // A profile of the other source that does not parse takes nothing away.
    try std.testing.expectEqualStrings("Theirs shadowed.", (try cache.get("shadowed", "shadowed", .{ .source = .project })).prompt);
    try std.testing.expectEqualStrings("Mine only.", (try cache.get("home-only", "home-only", .{ .source = .home })).prompt);
    // fx's own `agent` has no prompt, whatever a repository saves under its name.
    const builtin_agent = try cache.get("builtin", "agent", .{ .source = .builtin });
    try std.testing.expectEqualStrings("", builtin_agent.prompt);
    try std.testing.expect(!profiles.setsTools(builtin_agent) and !profiles.setsMcpServers(builtin_agent));
    // A profile that is nowhere is no error for a child that saved it.
    const gone = try cache.get("gone", "nowhere", .{ .source = .home, .tools = &.{"read_file"} });
    try std.testing.expectEqualStrings("", gone.prompt);
    try std.testing.expect(profiles.setsTools(gone));

    // Where the repository's `agent` is gone, the built-in does not stand in for its prompt.
    var elsewhere: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = empty } };
    defer elsewhere.deinit();
    try std.testing.expectEqualStrings("", (try elsewhere.get("replaced", "agent", .{ .source = .project, .tools = &.{"read_file"} })).prompt);
    // And the user's profile is read in whatever repository fx runs in.
    try std.testing.expectEqualStrings("Mine.", (try elsewhere.get("mine", "reviewer", .{ .source = .home })).prompt);
}

test "a profile that could not be loaded keeps its message until a load works" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/broken/profile.json", "{not json");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();

    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("kid", "broken", null));
    const first = (try cache.failureOf(alloc, "kid")).?;
    defer alloc.free(first);
    try std.testing.expect(std.mem.find(u8, first, "profile 'broken'") != null);
    // A second try replaces the message rather than adding to it.
    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("kid", "missing", null));
    const second = (try cache.failureOf(alloc, "kid")).?;
    defer alloc.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, "no profile named 'missing'"));
    try std.testing.expect((try cache.failureOf(alloc, "other")) == null);

    // A load that works removes it.
    try profiles.writeTestFile(tmp.dir, "home/.fx/agents/broken/profile.json", "{\"description\": \"Fixed\"}");
    _ = try cache.get("kid", "broken", null);
    try std.testing.expect((try cache.failureOf(alloc, "kid")) == null);
}

test "a subagent's integrations lose the names a deny rule names outside full access, and keep them in it" {
    const alloc = std.testing.allocator;
    var rules_buf = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_a_secret"), .pattern = @constCast("*"), .action = .deny },
    };
    const rules: types.PermissionRuleSet = .{ .rules = rules_buf[0..] };
    const names = [_][]const u8{ "mcp_a_secret", "mcp_a_open", "mcp_b_open" };

    for ([_]types.PermissionMode{ .ask, .auto }) |mode| {
        const kept = try cloneWithoutDeniedMcp(alloc, &names, null, mode, rules);
        defer freeStrings(alloc, kept);
        try std.testing.expectEqual(@as(usize, 2), kept.len);
        try std.testing.expectEqualStrings("mcp_a_open", kept[0]);
        try std.testing.expectEqualStrings("mcp_b_open", kept[1]);
    }
    const all = try cloneWithoutDeniedMcp(alloc, &names, null, .yolo, rules);
    defer freeStrings(alloc, all);
    try std.testing.expectEqual(@as(usize, 3), all.len);
    try std.testing.expectEqualStrings("mcp_a_secret", all[0]);
}

test "a child's integrations follow the mode it runs in, not its host's: a deny rule cuts them in auto and not in full access" {
    const Host = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
            var servers = [_]mcp_access.ServerIdentity{
                .{ .name = @constCast("github") },
            };
            var tools = [_]mcp_access.ToolIdentity{
                .{ .name = @constCast("github_issue"), .server_name = @constCast("github") },
                .{ .name = @constCast("github_pr"), .server_name = @constCast("github") },
            };
            const view = mcp_access.View{
                .runtime_generation = 1,
                .owner_id = @constCast(root_id),
                .parent_id = @constCast(root_id),
                .servers = &servers,
                .tools = &tools,
            };
            var deny = [_]types.PermissionRule{
                .{ .permission = @constCast("github_issue"), .pattern = @constCast("*"), .action = .deny },
            };
            return HostAuthority.captureWithPermissionStateAndMcpView(alloc, &.{ "read_file", "subagent" }, &.{ "github_issue", "github_pr" }, .{ .rules = &deny }, &.{}, .{}, &view) catch
                return error.OutOfMemory;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ .{ "autoer", "auto" }, .{ "fuller", "full-access" } }) |p| {
        try tmp.dir.createDirPath(io_mod.getIo(), "fxhome/.fx/agents/" ++ p[0]);
        var file = try tmp.dir.createFile(io_mod.getIo(), "fxhome/.fx/agents/" ++ p[0] ++ "/profile.json", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Child\", \"permission_mode\": \"" ++ p[1] ++ "\"}");
    }
    const fx_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fxhome");
    defer alloc.free(fx_home);
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    // The work is sent under full access, so each profile's mode, never above
    // its session's, is the one its child runs in.
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .yolo, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "auto-child", work);
    try registry.setProfile(alloc, "auto-child", "autoer");
    try registry.appendOneOff(alloc, "full-child", work);
    try registry.setProfile(alloc, "full-child", "fuller");
    try store.save(alloc, registry);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    var resolver = Resolver{ .children = &parent.children, .root_id = parent.parent.id(), .host = .{ .resolve_fn = Host.resolve }, .profiles = &cache };

    var in_auto = try resolver.resolve(alloc, "auto-child");
    defer in_auto.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, in_auto.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), in_auto.integrations.len);
    try std.testing.expectEqualStrings("github_pr", in_auto.integrations[0]);

    var in_full = try resolver.resolve(alloc, "full-child");
    defer in_full.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.yolo, in_full.permission_mode);
    try std.testing.expectEqual(@as(usize, 2), in_full.integrations.len);
}

test "a host generation changes when only a grant's shell epoch changes" {
    const tools = [_][]const u8{"read_file"};
    const rules: types.PermissionRuleSet = .{};
    const state: session_permission_state.State = .{};
    const made_at_zero = [_]types.PermissionGrant{.{ .tool_name = @constCast("bash"), .target_path = @constCast("npm test"), .shell_epoch = 0 }};
    const made_at_one = [_]types.PermissionGrant{.{ .tool_name = @constCast("bash"), .target_path = @constCast("npm test"), .shell_epoch = 1 }};

    try std.testing.expect(hostGeneration(&tools, &.{}, rules, &made_at_zero, state, null) !=
        hostGeneration(&tools, &.{}, rules, &made_at_one, state, null));
}

test "authority generation changes when only permission mode changes" {
    const Host = struct {
        parent_mode: ?types.PermissionMode = .ask,
        child_mode: ?types.PermissionMode = null,

        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            return HostAuthority.capture(alloc, &.{"read_file"}, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }

        fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            return self.parent_mode;
        }

        fn childMode(raw: ?*anyopaque, _: []const u8) ?types.PermissionMode {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            return self.child_mode;
        }
    };

    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "check"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "mode-child", work);
    try store.save(alloc, registry);

    var host: Host = .{};
    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host,
            .resolve_fn = Host.resolve,
            .child_permission_mode_fn = Host.childMode,
            .parent_permission_mode_fn = Host.parentMode,
        },
    };

    var ask = try resolver.resolve(alloc, "mode-child");
    defer ask.deinit(alloc);
    host.parent_mode = .auto;
    var auto = try resolver.resolve(alloc, "mode-child");
    defer auto.deinit(alloc);
    host.parent_mode = .yolo;
    var yolo = try resolver.resolve(alloc, "mode-child");
    defer yolo.deinit(alloc);

    try std.testing.expectEqual(types.PermissionMode.ask, ask.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.auto, auto.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.yolo, yolo.permission_mode);
    try std.testing.expect(ask.generation != auto.generation);
    try std.testing.expect(auto.generation != yolo.generation);
    try std.testing.expect(ask.generation != yolo.generation);

    host.parent_mode = .ask;
    var ask_again = try resolver.resolve(alloc, "mode-child");
    defer ask_again.deinit(alloc);
    try std.testing.expectEqual(ask.generation, ask_again.generation);

    host.child_mode = .auto;
    var child_override = try resolver.resolve(alloc, "mode-child");
    defer child_override.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, child_override.permission_mode);
    try std.testing.expectEqual(auto.generation, child_override.generation);

    host.parent_mode = null;
    host.child_mode = null;
    var user_yolo = try resolver.resolveForUser(alloc, "mode-child", .yolo);
    defer user_yolo.deinit(alloc);
    try std.testing.expectEqual(yolo.generation, user_yolo.generation);
}

test "authority generation stays stable when unrelated registry work or sibling updates occur" {
    const Host = struct {
        mode: types.PermissionMode = .auto,

        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            return HostAuthority.capture(alloc, &.{ "read_file", "shell" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }

        fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            return self.mode;
        }
    };

    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var initial_work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "initial"),
        .permission_mode = .auto,
        .created_at_ms = 1,
    };
    defer initial_work.deinit(alloc);
    try registry.appendPersistent(alloc, "worker-child", "worker", "", initial_work);
    try registry.finish(alloc, "worker-child", "work-1", .completed, null);
    try store.save(alloc, registry);

    var host: Host = .{};
    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{
            .context = &host,
            .resolve_fn = Host.resolve,
            .parent_permission_mode_fn = Host.parentMode,
        },
    };

    // 1. Subagent turn woken by its own child (`resolveForUser`): opening
    // `fxwake:...` in the parent's registry mid-review must not change the
    // authority generation when permissions and mode are unchanged.
    var before_wake = try resolver.resolveForUser(alloc, "worker-child", .auto);
    defer before_wake.deinit(alloc);

    {
        var loaded = try store.load(alloc);
        defer loaded.deinit(alloc);
        var wake_work = child_state.ActiveWork{
            .id = try alloc.dupe(u8, "fxwake:test123"),
            .message = try alloc.dupe(u8, ""),
            .permission_mode = .auto,
            .created_at_ms = 2,
            .started_by = .child,
        };
        defer wake_work.deinit(alloc);
        _ = try loaded.startPersistentWork(alloc, "worker", null, wake_work);
        try store.save(alloc, loaded);
    }

    var after_wake = try resolver.resolveForUser(alloc, "worker-child", .auto);
    defer after_wake.deinit(alloc);
    try std.testing.expectEqual(before_wake.generation, after_wake.generation);

    // 2. A sibling starting work in the parent's registry must not change this
    // child's authority generation either (both `.work` and `.user`).
    var before_sibling = try resolver.resolve(alloc, "worker-child");
    defer before_sibling.deinit(alloc);

    {
        var loaded = try store.load(alloc);
        defer loaded.deinit(alloc);
        var sibling_work = child_state.ActiveWork{
            .id = try alloc.dupe(u8, "sibling-work"),
            .message = try alloc.dupe(u8, "other"),
            .permission_mode = .auto,
            .created_at_ms = 3,
        };
        defer sibling_work.deinit(alloc);
        try loaded.appendOneOff(alloc, "sibling-child", sibling_work);
        try store.save(alloc, loaded);
    }

    var after_sibling = try resolver.resolve(alloc, "worker-child");
    defer after_sibling.deinit(alloc);
    try std.testing.expectEqual(before_sibling.generation, after_sibling.generation);

    // 3. An actual permission-mode change still changes the authority generation.
    host.mode = .ask;
    var after_mode = try resolver.resolve(alloc, "worker-child");
    defer after_mode.deinit(alloc);
    try std.testing.expect(after_sibling.generation != after_mode.generation);
}

test "hostGeneration hashes every authority input, frames slices, and includes permission_state rules and mcp_view fields" {
    const alloc = std.testing.allocator;

    // Slice framing: shifting an entry across slice boundaries must not collide.
    var tools_two = try HostAuthority.capture(alloc, &.{ "read_file", "shell" }, &.{}, .{}, &.{});
    defer tools_two.deinit(alloc);
    var split_across = try HostAuthority.capture(alloc, &.{"read_file"}, &.{"shell"}, .{}, &.{});
    defer split_across.deinit(alloc);
    try std.testing.expect(tools_two.generation != split_across.generation);

    // Presence tag for mcp_view: null vs empty view must not collide.
    const empty_view = mcp_access.View{
        .runtime_generation = 0,
        .owner_id = @constCast(""),
        .parent_id = @constCast(""),
        .servers = &.{},
        .tools = &.{},
    };
    const base_tools = [_][]const u8{"read_file"};
    const base_integrations = [_][]const u8{"github"};
    var base_rules = [_]types.PermissionRule{.{
        .permission = @constCast("shell"),
        .pattern = @constCast("git *"),
        .action = .allow,
    }};
    const base_grants = [_]types.PermissionGrant{.{
        .tool_name = @constCast("shell"),
        .target_path = @constCast("git status"),
        .shell_epoch = 3,
    }};
    var base_state: session_permission_state.State = .{ .version = 2, .next_generation = 2 };
    defer base_state.deinit(alloc);
    try base_state.rules.append(alloc, .{
        .id = .{ .value = 1 },
        .key = .{
            .kind = .command,
            .digest = @splat(0),
            .canonical = try alloc.dupe(u8, "cmd-a"),
        },
        .display_identity = try alloc.dupe(u8, "cmd-a"),
        .decision = .deny,
        .generation = 1,
    });
    var base_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv") }};
    var base_mcp_tools = [_]mcp_access.ToolIdentity{.{
        .name = @constCast("mcp_srv_act"),
        .server_name = @constCast("srv"),
        .permission_name = @constCast("mcp__srv__act"),
        .identity = @constCast("3:srvact"),
    }};
    const base_view = mcp_access.View{
        .runtime_generation = 7,
        .owner_id = @constCast("owner-a"),
        .parent_id = @constCast("parent-a"),
        .servers = &base_servers,
        .tools = &base_mcp_tools,
    };

    const base_gen = hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &base_view);
    const null_view_gen = hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, null);
    const empty_view_gen = hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &empty_view);
    try std.testing.expect(null_view_gen != empty_view_gen);
    try std.testing.expect(base_gen != null_view_gen);

    // Every single hashed field of hostGeneration must independently change the digest.
    try std.testing.expect(base_gen != hostGeneration(&.{"write_file"}, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &base_view));
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &.{"linear"}, .{ .rules = &base_rules }, &base_grants, base_state, &base_view));

    var diff_rule_perm = base_rules;
    diff_rule_perm[0].permission = @constCast("read");
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &diff_rule_perm }, &base_grants, base_state, &base_view));
    var diff_rule_pat = base_rules;
    diff_rule_pat[0].pattern = @constCast("npm *");
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &diff_rule_pat }, &base_grants, base_state, &base_view));
    var diff_rule_act = base_rules;
    diff_rule_act[0].action = .deny;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &diff_rule_act }, &base_grants, base_state, &base_view));
    var diff_rule_inherited = base_rules;
    diff_rule_inherited[0].inherited = true;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &diff_rule_inherited }, &base_grants, base_state, &base_view));
    var flat_pair = [_]types.PermissionRule{
        .{ .permission = @constCast("edit"), .pattern = @constCast(".env"), .action = .deny },
        .{ .permission = @constCast("edit"), .pattern = @constCast("*"), .action = .ask },
    };
    var split_pair = flat_pair;
    split_pair[1].inherited = true;
    try std.testing.expect(hostGeneration(&base_tools, &base_integrations, .{ .rules = &flat_pair }, &base_grants, base_state, &base_view) !=
        hostGeneration(&base_tools, &base_integrations, .{ .rules = &split_pair }, &base_grants, base_state, &base_view));

    var diff_grant_tool = base_grants;
    diff_grant_tool[0].tool_name = @constCast("read_file");
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &diff_grant_tool, base_state, &base_view));
    var diff_grant_target = base_grants;
    diff_grant_target[0].target_path = @constCast("git diff");
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &diff_grant_target, base_state, &base_view));
    var diff_grant_epoch = base_grants;
    diff_grant_epoch[0].shell_epoch = 4;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &diff_grant_epoch, base_state, &base_view));

    var diff_version = base_state;
    diff_version.version = 3;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, diff_version, &base_view));
    var diff_next_gen = base_state;
    diff_next_gen.next_generation = 3;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, diff_next_gen, &base_view));

    // Two permission_state instances with identical (version, next_generation)
    // but different rules must never collide on any rule field.
    const empty_state: session_permission_state.State = .{ .version = 2, .next_generation = 2 };
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, empty_state, &base_view));

    const StateMut = enum { id, generation, kind, canonical, decision };
    for ([_]StateMut{ .id, .generation, .kind, .canonical, .decision }) |mut| {
        var mutated_state: session_permission_state.State = .{ .version = 2, .next_generation = 2 };
        defer mutated_state.deinit(alloc);
        try mutated_state.rules.append(alloc, .{
            .id = .{ .value = if (mut == .id) 2 else 1 },
            .key = .{
                .kind = if (mut == .kind) .file_mutation else .command,
                .digest = @splat(0),
                .canonical = try alloc.dupe(u8, if (mut == .canonical) "cmd-b" else "cmd-a"),
            },
            .display_identity = try alloc.dupe(u8, "cmd-a"),
            .decision = if (mut == .decision) .allow else .deny,
            .generation = if (mut == .generation) 9 else 1,
        });
        try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, mutated_state, &base_view));
    }

    // Every mcp_view field in hostGeneration must change the digest.
    var diff_view = base_view;
    diff_view.runtime_generation = 8;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));
    diff_view = base_view;
    diff_view.owner_id = @constCast("owner-b");
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));
    diff_view = base_view;
    diff_view.parent_id = @constCast("parent-b");
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));

    var diff_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv-b") }};
    diff_view = base_view;
    diff_view.servers = &diff_servers;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));

    var diff_tool = base_mcp_tools;
    diff_tool[0].server_name = @constCast("srv-b");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].name = @constCast("mcp_srv_other");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].permission_name = @constCast("mcp__srv__other");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].permission_name = null;
    var empty_perm_tool = base_mcp_tools;
    empty_perm_tool[0].permission_name = @constCast("");
    var null_perm_view = base_view;
    null_perm_view.tools = &diff_tool;
    var empty_perm_view = base_view;
    empty_perm_view.tools = &empty_perm_tool;
    try std.testing.expect(
        hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &null_perm_view) !=
            hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &empty_perm_view),
    );

    diff_tool = base_mcp_tools;
    diff_tool[0].identity = @constCast("3:srvother");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].identity = null;
    var empty_id_tool = base_mcp_tools;
    empty_id_tool[0].identity = @constCast("");
    var null_id_view = base_view;
    null_id_view.tools = &diff_tool;
    var empty_id_view = base_view;
    empty_id_view.tools = &empty_id_tool;
    try std.testing.expect(
        hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &null_id_view) !=
            hostGeneration(&base_tools, &base_integrations, .{ .rules = &base_rules }, &base_grants, base_state, &empty_id_view),
    );
}

test "authorityGeneration hashes every effective child authority field and tracks mcp_view permission_name and identity flips" {
    const alloc = std.testing.allocator;
    const base_tools = [_][]const u8{"read_file"};
    const base_integrations = [_][]const u8{"srv"};
    var base_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv") }};
    var base_mcp_tools = [_]mcp_access.ToolIdentity{.{
        .name = @constCast("mcp_srv_act"),
        .server_name = @constCast("srv"),
        .permission_name = @constCast("mcp__srv__safe"),
        .identity = @constCast("3:srvsafe"),
    }};
    const base_view = mcp_access.View{
        .runtime_generation = 7,
        .owner_id = @constCast("child-a"),
        .parent_id = @constCast("root-a"),
        .servers = &base_servers,
        .tools = &base_mcp_tools,
    };

    const empty_perms: session_permission_state.State = .{};
    const base_gen = authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, base_view);

    // Every single input to authorityGeneration must independently change the digest.
    try std.testing.expect(base_gen != authorityGeneration("child-b", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, base_view));
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-b", 42, .auto, &base_tools, &base_integrations, empty_perms, base_view));
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 43, .auto, &base_tools, &base_integrations, empty_perms, base_view));
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .ask, &base_tools, &base_integrations, empty_perms, base_view));
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &.{"shell"}, &base_integrations, empty_perms, base_view));
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &.{"other"}, empty_perms, base_view));
    var with_deny: session_permission_state.State = .{};
    defer with_deny.deinit(alloc);
    {
        var applied = try session_permission_state.apply(alloc, with_deny, .{ .set = .{
            .key = try session_permission_state.RuleKey.init(.command, "cmd-x"),
            .display_identity = "cmd-x",
            .decision = .deny,
            .expected_generation = null,
        } });
        with_deny = applied.takeApplied() orelse return error.TestExpectedAppliedState;
    }
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, with_deny, base_view));
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, null));

    const empty_view = mcp_access.View{
        .runtime_generation = 0,
        .owner_id = @constCast(""),
        .parent_id = @constCast(""),
        .servers = &.{},
        .tools = &.{},
    };
    try std.testing.expect(
        authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, null) !=
            authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, empty_view),
    );

    var diff_view = base_view;
    diff_view.runtime_generation = 8;
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));
    diff_view = base_view;
    diff_view.owner_id = @constCast("child-b");
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));
    diff_view = base_view;
    diff_view.parent_id = @constCast("root-b");
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));

    var diff_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv-b") }};
    diff_view = base_view;
    diff_view.servers = &diff_servers;
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));

    var diff_tool = base_mcp_tools;
    diff_tool[0].server_name = @constCast("srv-b");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].name = @constCast("mcp_srv_other");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].permission_name = @constCast("mcp__srv__danger");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].permission_name = null;
    var empty_perm = base_mcp_tools;
    empty_perm[0].permission_name = @constCast("");
    var null_perm_view = base_view;
    null_perm_view.tools = &diff_tool;
    var empty_perm_view = base_view;
    empty_perm_view.tools = &empty_perm;
    try std.testing.expect(
        authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, null_perm_view) !=
            authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, empty_perm_view),
    );

    diff_tool = base_mcp_tools;
    diff_tool[0].identity = @constCast("3:srvdanger");
    diff_view = base_view;
    diff_view.tools = &diff_tool;
    try std.testing.expect(base_gen != authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, diff_view));

    diff_tool = base_mcp_tools;
    diff_tool[0].identity = null;
    var empty_id = base_mcp_tools;
    empty_id[0].identity = @constCast("");
    var null_id_view = base_view;
    null_id_view.tools = &diff_tool;
    var empty_id_view = base_view;
    empty_id_view.tools = &empty_id;
    try std.testing.expect(
        authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, null_id_view) !=
            authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, empty_id_view),
    );

    // Optional field presence tags prevent cross-field collisions between
    // `(permission_name = "x", identity = null)` and `(permission_name = null, identity = "x")`.
    var perm_only_tool = [_]mcp_access.ToolIdentity{.{
        .name = @constCast("mcp_srv_act"),
        .server_name = @constCast("srv"),
        .permission_name = @constCast("x"),
        .identity = null,
    }};
    var id_only_tool = [_]mcp_access.ToolIdentity{.{
        .name = @constCast("mcp_srv_act"),
        .server_name = @constCast("srv"),
        .permission_name = null,
        .identity = @constCast("x"),
    }};
    var perm_only_view = base_view;
    perm_only_view.tools = &perm_only_tool;
    var id_only_view = base_view;
    id_only_view.tools = &id_only_tool;
    try std.testing.expect(
        authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, perm_only_view) !=
            authorityGeneration("child-a", "root-a", 42, .auto, &base_tools, &base_integrations, empty_perms, id_only_view),
    );

    // End-to-end decision flip: changing tool.permission_name or tool.identity
    // with identical (runtime_generation, server_name, name) flips
    // decideToolAuthority from allow to deny AND changes both host & child generations.
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_srv_act"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("mcp_srv_danger"), .pattern = @constCast("*"), .action = .deny },
    };
    const Host = struct {
        permission_name: []const u8 = "mcp_srv_safe",
        identity: []const u8 = "3:srvsafe",
        rules_slice: []types.PermissionRule,

        fn resolve(raw: ?*anyopaque, allocator: Allocator, _: []const u8) HostResolveError!HostAuthority {
            const self: *const @This() = @ptrCast(@alignCast(raw.?));
            var servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv") }};
            var tools = [_]mcp_access.ToolIdentity{.{
                .name = @constCast("mcp_srv_act"),
                .server_name = @constCast("srv"),
                .permission_name = @constCast(self.permission_name),
                .identity = @constCast(self.identity),
            }};
            const view = mcp_access.View{
                .runtime_generation = 7,
                .owner_id = @constCast("root"),
                .parent_id = @constCast("root"),
                .servers = &servers,
                .tools = &tools,
            };
            const grants = [_]types.PermissionGrant{.{
                .tool_name = @constCast("mcp_srv_safe"),
                .target_path = @constCast("3:srvsafe"),
                .shell_epoch = 0,
            }};
            return HostAuthority.captureWithPermissionStateAndMcpView(
                allocator,
                &.{},
                &.{"mcp_srv_act"},
                .{ .rules = self.rules_slice },
                &grants,
                .{},
                &view,
            ) catch return error.OutOfMemory;
        }
    };

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-mcp"),
        .message = try alloc.dupe(u8, "check"),
        .permission_mode = .auto,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try registry.appendPersistent(alloc, "mcp-child", "worker", "", work);
    try parent.stateStore().save(alloc, registry);

    var host: Host = .{ .rules_slice = &rules };
    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .context = &host, .resolve_fn = Host.resolve },
    };

    var safe_live = try resolver.resolve(alloc, "mcp-child");
    defer safe_live.deinit(alloc);
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, safe_live.view(), "/workspace", "mcp_srv_act", "", .none),
    );

    host.permission_name = "mcp_srv_danger";
    var denied_live = try resolver.resolve(alloc, "mcp-child");
    defer denied_live.deinit(alloc);
    try std.testing.expectEqual(
        ToolAuthorityDecision.unavailable,
        try decideToolAuthority(alloc, denied_live.view(), "/workspace", "mcp_srv_act", "", .none),
    );
    try std.testing.expect(safe_live.generation != denied_live.generation);

    // Also verify direct `decideToolAuthority` flips allow -> deny when `mcp_view`
    // retains the tool with a flipped `permission_name`, and `authorityGeneration` changes.
    var direct_safe_tools = [_]mcp_access.ToolIdentity{.{
        .name = @constCast("mcp_srv_act"),
        .server_name = @constCast("srv"),
        .permission_name = @constCast("mcp_srv_safe"),
        .identity = @constCast("3:srvsafe"),
    }};
    var direct_danger_tools = [_]mcp_access.ToolIdentity{.{
        .name = @constCast("mcp_srv_act"),
        .server_name = @constCast("srv"),
        .permission_name = @constCast("mcp_srv_danger"),
        .identity = @constCast("3:srvsafe"),
    }};
    var direct_servers = [_]mcp_access.ServerIdentity{.{ .name = @constCast("srv") }};
    const direct_safe_view = mcp_access.View{
        .runtime_generation = 7,
        .owner_id = @constCast("mcp-child"),
        .parent_id = @constCast("root"),
        .servers = &direct_servers,
        .tools = &direct_safe_tools,
    };
    const direct_danger_view = mcp_access.View{
        .runtime_generation = 7,
        .owner_id = @constCast("mcp-child"),
        .parent_id = @constCast("root"),
        .servers = &direct_servers,
        .tools = &direct_danger_tools,
    };
    const direct_integrations = [_][]const u8{"mcp_srv_act"};
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, .{
            .generation = 1,
            .root_id = "root",
            .tools = &.{},
            .integrations = &direct_integrations,
            .rules = .{ .rules = &rules },
            .grants = &.{},
            .permission_mode = .auto,
            .mcp_view = &direct_safe_view,
        }, "/workspace", "mcp_srv_act", "", .none),
    );
    try std.testing.expectEqual(
        ToolAuthorityDecision.deny,
        try decideToolAuthority(alloc, .{
            .generation = 1,
            .root_id = "root",
            .tools = &.{},
            .integrations = &direct_integrations,
            .rules = .{ .rules = &rules },
            .grants = &.{},
            .permission_mode = .auto,
            .mcp_view = &direct_danger_view,
        }, "/workspace", "mcp_srv_act", "", .none),
    );
    try std.testing.expect(
        authorityGeneration("mcp-child", "root", 9, .auto, &.{}, &direct_integrations, .{}, direct_safe_view) !=
            authorityGeneration("mcp-child", "root", 9, .auto, &.{}, &direct_integrations, .{}, direct_danger_view),
    );

    // Flipping `identity` with a grant-only setup flips allow -> ask AND changes generation.
    host.rules_slice = &.{};
    host.permission_name = "mcp_srv_safe";
    host.identity = "3:srvsafe";
    var grant_allow_live = try resolver.resolve(alloc, "mcp-child");
    defer grant_allow_live.deinit(alloc);
    try std.testing.expectEqual(
        ToolAuthorityDecision.allow,
        try decideToolAuthority(alloc, grant_allow_live.view(), "/workspace", "mcp_srv_act", "", .none),
    );

    host.identity = "3:srvother";
    var changed_id_live = try resolver.resolve(alloc, "mcp-child");
    defer changed_id_live.deinit(alloc);
    try std.testing.expectEqual(
        ToolAuthorityDecision.ask,
        try decideToolAuthority(alloc, changed_id_live.view(), "/workspace", "mcp_srv_act", "", .none),
    );
    try std.testing.expect(grant_allow_live.generation != changed_id_live.generation);
}

fn finishLiveModeAllocator(saved: std.heap.SafeAllocator) void {
    const leaks = std.testing.allocator_instance.deinit();
    std.testing.allocator_instance = saved;
    if (leaks != 0) std.debug.panic("liveMode test allocator leaked {d} allocation(s)", .{leaks});
}

test "liveMode returns its memory to the backing allocator while the caller's arena stays alive" {
    var live_bytes = testing_allocator.LiveBytes{ .child = std.heap.page_allocator };
    const saved = std.testing.allocator_instance;
    std.testing.allocator_instance = std.heap.SafeAllocator.init(live_bytes.allocator(), .{ .bucket_size_log2 = 8, .stack_trace_frames = 0 });
    defer finishLiveModeAllocator(saved);

    const alloc = std.testing.allocator;
    var turn_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer turn_arena_state.deinit();
    const turn_arena = turn_arena_state.allocator();

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "work"), .permission_mode = .auto, .created_at_ms = 1 };
    defer work.deinit(alloc);
    for (0..12) |index| {
        var id_buf: [32]u8 = undefined;
        try registry.appendOneOff(alloc, try std.mem.print(&id_buf, "filler-child-{d}", .{index}), work);
    }
    try registry.appendOneOff(alloc, "worker-child", work);
    try store.save(alloc, registry);

    var host: LiveHost = .{ .parent_mode = .yolo };
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    var resolver = host.resolver(&parent.children, parent.parent.id(), &cache);

    var warm_arena_state = std.heap.ArenaAllocator.init(alloc);
    _ = try resolver.liveMode(warm_arena_state.allocator(), "worker-child", null);
    warm_arena_state.deinit();
    const before = live_bytes.live;
    try std.testing.expectEqual(types.PermissionMode.yolo, try resolver.liveMode(turn_arena, "worker-child", null));
    try std.testing.expectEqual(before, live_bytes.live);
    try std.testing.expectEqual(@as(usize, 0), turn_arena_state.queryCapacity());
}

test "liveMode and resolveWith read child screen mode before parent and skip parent when set" {
    const OrderHost = struct {
        parent_mode: ?types.PermissionMode = .yolo,
        child_mode: ?types.PermissionMode = .ask,
        reset_on_first_read: bool = false,
        child_calls: usize = 0,
        parent_calls: usize = 0,
        order: [4]u8 = undefined,
        order_len: usize = 0,

        fn record(self: *@This(), tag: u8) void {
            if (self.order_len < self.order.len) {
                self.order[self.order_len] = tag;
                self.order_len += 1;
            }
        }

        fn maybeReset(self: *@This()) void {
            if (!self.reset_on_first_read) return;
            self.reset_on_first_read = false;
            self.parent_mode = .ask;
            self.child_mode = null;
        }

        fn childMode(raw: ?*anyopaque, _: []const u8) ?types.PermissionMode {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.child_calls += 1;
            self.record('c');
            const mode = self.child_mode;
            self.maybeReset();
            return mode;
        }

        fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.parent_calls += 1;
            self.record('p');
            const mode = self.parent_mode;
            self.maybeReset();
            return mode;
        }

        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) HostResolveError!HostAuthority {
            return HostAuthority.capture(alloc, &.{"read_file"}, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }

        fn resolver(self: *@This(), children: *child_state.V2Children, root_id: []const u8) Resolver {
            return .{
                .children = children,
                .root_id = root_id,
                .host = .{
                    .context = self,
                    .resolve_fn = resolve,
                    .child_permission_mode_fn = childMode,
                    .parent_permission_mode_fn = parentMode,
                },
            };
        }
    };

    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "work"),
        .permission_mode = .yolo,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "worker-child", work);
    try store.save(alloc, registry);

    // Concurrent reset between child and parent reads must not yield stale parent yolo in liveMode.
    var host_live: OrderHost = .{ .parent_mode = .yolo, .child_mode = .ask, .reset_on_first_read = true };
    var resolver_live = host_live.resolver(&parent.children, parent.parent.id());
    try std.testing.expectEqual(types.PermissionMode.ask, try resolver_live.liveMode(alloc, "worker-child", null));
    try std.testing.expectEqual(@as(usize, 1), host_live.child_calls);
    try std.testing.expectEqual(@as(usize, 0), host_live.parent_calls);
    try std.testing.expectEqualStrings("c", host_live.order[0..host_live.order_len]);

    // Same interleaving in resolveWith (via resolve) must also stay ask and skip parent.
    var host_res: OrderHost = .{ .parent_mode = .yolo, .child_mode = .ask, .reset_on_first_read = true };
    var resolver_res = host_res.resolver(&parent.children, parent.parent.id());
    var snap = try resolver_res.resolve(alloc, "worker-child");
    defer snap.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.ask, snap.permission_mode);
    try std.testing.expectEqual(@as(usize, 1), host_res.child_calls);
    try std.testing.expectEqual(@as(usize, 0), host_res.parent_calls);
    try std.testing.expectEqualStrings("c", host_res.order[0..host_res.order_len]);

    // When child override is absent, both liveMode and resolve read child strictly before parent.
    var host_inherit_live: OrderHost = .{ .parent_mode = .auto, .child_mode = null };
    var resolver_inherit_live = host_inherit_live.resolver(&parent.children, parent.parent.id());
    try std.testing.expectEqual(types.PermissionMode.auto, try resolver_inherit_live.liveMode(alloc, "worker-child", null));
    try std.testing.expectEqualStrings("cp", host_inherit_live.order[0..host_inherit_live.order_len]);

    var host_inherit_res: OrderHost = .{ .parent_mode = .auto, .child_mode = null };
    var resolver_inherit_res = host_inherit_res.resolver(&parent.children, parent.parent.id());
    var snap_inherit = try resolver_inherit_res.resolve(alloc, "worker-child");
    defer snap_inherit.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, snap_inherit.permission_mode);
    try std.testing.expectEqualStrings("cp", host_inherit_res.order[0..host_inherit_res.order_len]);

    // Explicit looser child override still wins without reading parent.
    var host_yolo: OrderHost = .{ .parent_mode = .ask, .child_mode = .yolo };
    var resolver_yolo = host_yolo.resolver(&parent.children, parent.parent.id());
    try std.testing.expectEqual(types.PermissionMode.yolo, try resolver_yolo.liveMode(alloc, "worker-child", null));
    try std.testing.expectEqual(@as(usize, 1), host_yolo.child_calls);
    try std.testing.expectEqual(@as(usize, 0), host_yolo.parent_calls);
}

test "resolve merges child saved denies, ignores child allows, isolates siblings, fails closed, and bumps generation" {
    const alloc = std.testing.allocator;
    const Helper = struct {
        fn setRule(a: Allocator, state: *session_permission_state.State, canon: []const u8, decision: session_permission_state.Decision) !session_permission_state.RuleKey {
            const key = try session_permission_state.RuleKey.init(.command, canon);
            const expected_gen = if (session_permission_state.ruleForKey(state.*, key)) |r| r.generation else null;
            var res = try session_permission_state.apply(a, state.*, .{ .set = .{
                .key = key,
                .display_identity = canon,
                .decision = decision,
                .expected_generation = expected_gen,
            } });
            const next = res.takeApplied() orelse return error.TestExpectedAppliedState;
            state.deinit(a);
            state.* = next;
            return key;
        }
        fn revokeRule(a: Allocator, state: *session_permission_state.State, key: session_permission_state.RuleKey) !void {
            const existing = session_permission_state.ruleForKey(state.*, key) orelse return error.TestExpectedEqual;
            var res = try session_permission_state.apply(a, state.*, .{ .revoke = .{
                .id = existing.id,
                .expected_generation = existing.generation,
            } });
            const next = res.takeApplied() orelse return error.TestExpectedAppliedState;
            state.deinit(a);
            state.* = next;
        }
    };
    const Host = struct {
        parent_state: session_permission_state.State = .{},
        alpha_state: session_permission_state.State = .{},
        beta_state: session_permission_state.State = .{},
        fail_err: ?HostResolveError = null,

        fn resolve(raw: ?*anyopaque, a: Allocator, _: []const u8) HostResolveError!HostAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return HostAuthority.captureWithPermissionStateAndMcpView(a, &.{"shell"}, &.{}, .{}, &.{}, self.parent_state, null) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
        }
        fn childState(raw: ?*anyopaque, a: Allocator, child_id: []const u8) HostResolveError!session_permission_state.State {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.fail_err) |err| return err;
            const src = if (std.mem.eql(u8, child_id, "alpha")) self.alpha_state else if (std.mem.eql(u8, child_id, "beta")) self.beta_state else return .{};
            return session_permission_state.dupe(a, src) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
        }
    };

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var w1 = child_state.ActiveWork{ .id = try alloc.dupe(u8, "w-alpha"), .message = try alloc.dupe(u8, "go"), .permission_mode = .auto, .created_at_ms = 1 };
    defer w1.deinit(alloc);
    var w2 = child_state.ActiveWork{ .id = try alloc.dupe(u8, "w-beta"), .message = try alloc.dupe(u8, "go"), .permission_mode = .auto, .created_at_ms = 2 };
    defer w2.deinit(alloc);
    try registry.appendPersistent(alloc, "alpha", "alpha", "", w1);
    try registry.appendPersistent(alloc, "beta", "beta", "", w2);
    try store.save(alloc, registry);

    var host: Host = .{};
    defer host.parent_state.deinit(alloc);
    defer host.alpha_state.deinit(alloc);
    defer host.beta_state.deinit(alloc);

    const k_parent = try Helper.setRule(alloc, &host.parent_state, "cmd-parent", .deny);
    const k_alpha_allow = try Helper.setRule(alloc, &host.alpha_state, "cmd-alpha-allow", .allow);
    _ = try Helper.setRule(alloc, &host.alpha_state, "cmd-parent", .allow);

    var resolver = Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .context = &host, .resolve_fn = Host.resolve, .child_permission_state_fn = Host.childState },
    };

    var alpha_before = try resolver.resolve(alloc, "alpha");
    defer alpha_before.deinit(alloc);
    var beta_before = try resolver.resolve(alloc, "beta");
    defer beta_before.deinit(alloc);
    try session_permission_state.validate(alpha_before.permission_state);
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(alpha_before.permission_state, k_parent));
    try std.testing.expectEqual(session_permission_state.StateDecision.unresolved, session_permission_state.decide(alpha_before.permission_state, k_alpha_allow));

    // Adding a saved deny on alpha updates alpha's work and user snapshots and generation, not beta's.
    const k_alpha_deny = try Helper.setRule(alloc, &host.alpha_state, "cmd-alpha-deny", .deny);
    var alpha_work = try resolver.resolve(alloc, "alpha");
    defer alpha_work.deinit(alloc);
    var alpha_user = try resolver.resolveForUser(alloc, "alpha", .auto);
    defer alpha_user.deinit(alloc);
    var beta_after = try resolver.resolve(alloc, "beta");
    defer beta_after.deinit(alloc);

    try session_permission_state.validate(alpha_work.permission_state);
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(alpha_work.permission_state, k_alpha_deny));
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(alpha_user.permission_state, k_alpha_deny));
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(alpha_work.permission_state, k_parent));
    try std.testing.expectEqual(session_permission_state.StateDecision.unresolved, session_permission_state.decide(alpha_work.permission_state, k_alpha_allow));
    try std.testing.expectEqual(session_permission_state.StateDecision.unresolved, session_permission_state.decide(beta_after.permission_state, k_alpha_deny));
    try std.testing.expect(alpha_before.generation != alpha_work.generation);
    try std.testing.expectEqual(beta_before.generation, beta_after.generation);

    // Revoking alpha's deny changes alpha's generation back to a distinct effective state.
    try Helper.revokeRule(alloc, &host.alpha_state, k_alpha_deny);
    var alpha_revoked = try resolver.resolve(alloc, "alpha");
    defer alpha_revoked.deinit(alloc);
    try std.testing.expectEqual(session_permission_state.StateDecision.unresolved, session_permission_state.decide(alpha_revoked.permission_state, k_alpha_deny));
    try std.testing.expect(alpha_work.generation != alpha_revoked.generation);

    // Snapshot read errors fail closed.
    host.fail_err = error.HostAuthorityUnavailable;
    try std.testing.expectError(error.HostAuthorityUnavailable, resolver.resolve(alloc, "alpha"));
    try std.testing.expectError(error.HostAuthorityUnavailable, resolver.resolveForUser(alloc, "alpha", .auto));
    host.fail_err = error.OutOfMemory;
    try std.testing.expectError(error.OutOfMemory, resolver.resolve(alloc, "alpha"));
    host.fail_err = null;

    // Exceeding max_rules fails closed with HostAuthorityUnavailable; duplicates still succeed.
    host.parent_state.deinit(alloc);
    host.parent_state = .{ .next_generation = session_permission_state.max_rules + 1 };
    try host.parent_state.rules.ensureTotalCapacity(alloc, session_permission_state.max_rules);
    for (0..session_permission_state.max_rules) |i| {
        const canon = try alloc.print("p-rule-{d}", .{i});
        errdefer alloc.free(canon);
        host.parent_state.rules.appendAssumeCapacity(.{
            .id = .{ .value = @intCast(i + 1) },
            .key = try session_permission_state.RuleKey.init(.command, canon),
            .display_identity = try alloc.print("p {d}", .{i}),
            .decision = .deny,
            .generation = @intCast(i + 1),
        });
    }
    _ = try Helper.setRule(alloc, &host.alpha_state, "p-rule-0", .deny);
    var dup_ok = try resolver.resolve(alloc, "alpha");
    dup_ok.deinit(alloc);
    _ = try Helper.setRule(alloc, &host.alpha_state, "p-rule-overflow", .deny);
    try std.testing.expectError(error.HostAuthorityUnavailable, resolver.resolve(alloc, "alpha"));

    // Leaving child_permission_state_fn null skips child merge and keeps existing callers working.
    resolver.host.child_permission_state_fn = null;
    var null_hook = try resolver.resolve(alloc, "alpha");
    null_hook.deinit(alloc);
}

test "resolve fuzz enforces strictest saved deny across 1 to 3 level trees for four fixed seeds" {
    const alloc = std.testing.allocator;
    const kinds = [_]session_permission_state.RuleKey.Kind{ .command, .file_mutation, .structured_tool };
    const seeds = [_]u64{ 0x2468ace0, 0x13579bdf, 0x7f3a9c15, 0xc0ffee42 };
    const node_ids = [_][]const u8{ "root", "lvl1", "lvl2", "lvl3" };

    const Tree = struct {
        states: [4]session_permission_state.State = .{ .{}, .{}, .{}, .{} },
        resolvers: [3]Resolver = undefined,

        fn childState(raw: ?*anyopaque, a: Allocator, child_id: []const u8) HostResolveError!session_permission_state.State {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            for (node_ids[1..], 1..) |id, idx| {
                if (std.mem.eql(u8, id, child_id)) {
                    return session_permission_state.dupe(a, self.states[idx]) catch |err|
                        return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
                }
            }
            return .{};
        }
        fn resolveRoot(raw: ?*anyopaque, a: Allocator, _: []const u8) HostResolveError!HostAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return HostAuthority.captureWithPermissionStateAndMcpView(a, &.{"shell"}, &.{}, .{}, &.{}, self.states[0], null) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
        }
        fn resolveFromParent(parent_resolver: *Resolver, a: Allocator, id: []const u8) HostResolveError!HostAuthority {
            var snap = parent_resolver.resolveForUser(a, id, .ask) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
            defer snap.deinit(a);
            return HostAuthority.captureWithPermissionStateAndMcpView(a, snap.tools, snap.integrations, snap.rules, snap.grants, snap.permission_state, null) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.HostAuthorityUnavailable;
        }
        fn resolveLvl1(raw: ?*anyopaque, a: Allocator, _: []const u8) HostResolveError!HostAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return resolveFromParent(&self.resolvers[0], a, "lvl1");
        }
        fn resolveLvl2(raw: ?*anyopaque, a: Allocator, _: []const u8) HostResolveError!HostAuthority {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return resolveFromParent(&self.resolvers[1], a, "lvl2");
        }
    };

    const Helper = struct {
        fn build(a: Allocator, rng: std.Random, ks: []const session_permission_state.RuleKey.Kind) !session_permission_state.State {
            var state: session_permission_state.State = .{};
            errdefer state.deinit(a);
            const steps = rng.intRangeAtMost(usize, 0, 8);
            var buf: [24]u8 = undefined;
            for (0..steps) |_| {
                const kind = ks[rng.intRangeLessThan(usize, 0, ks.len)];
                const slot = rng.intRangeLessThan(usize, 0, 6);
                const canon = try std.mem.print(&buf, "tk-{d}", .{slot});
                const key = try session_permission_state.RuleKey.init(kind, canon);
                const expected_gen = if (session_permission_state.ruleForKey(state, key)) |r| r.generation else null;
                const decision: session_permission_state.Decision = if (rng.boolean()) .deny else .allow;
                var res = try session_permission_state.apply(a, state, .{ .set = .{
                    .key = key,
                    .display_identity = canon,
                    .decision = decision,
                    .expected_generation = expected_gen,
                } });
                const next = res.takeApplied() orelse return error.TestExpectedAppliedState;
                state.deinit(a);
                state = next;
            }
            return state;
        }
    };

    var parents: [3]child_state.TestParent = undefined;
    var inited: usize = 0;
    defer for (0..inited) |i| parents[i].deinit();
    for (0..3) |i| {
        try parents[i].init(alloc);
        inited += 1;
        const store = parents[i].stateStore();
        var reg = try child_state.Registry.init(alloc, parents[i].parent.id());
        defer reg.deinit(alloc);
        var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "w"), .message = try alloc.dupe(u8, "m"), .permission_mode = .auto, .created_at_ms = 1 };
        defer work.deinit(alloc);
        try reg.appendPersistent(alloc, node_ids[i + 1], node_ids[i + 1], "", work);
        try store.save(alloc, reg);
    }

    var tree: Tree = .{};
    defer for (&tree.states) |*s| s.deinit(alloc);
    tree.resolvers[0] = .{ .children = &parents[0].children, .root_id = parents[0].parent.id(), .host = .{ .context = &tree, .resolve_fn = Tree.resolveRoot, .child_permission_state_fn = Tree.childState } };
    tree.resolvers[1] = .{ .children = &parents[1].children, .root_id = parents[1].parent.id(), .host = .{ .context = &tree, .resolve_fn = Tree.resolveLvl1, .child_permission_state_fn = Tree.childState } };
    tree.resolvers[2] = .{ .children = &parents[2].children, .root_id = parents[2].parent.id(), .host = .{ .context = &tree, .resolve_fn = Tree.resolveLvl2, .child_permission_state_fn = Tree.childState } };

    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        for (0..25) |_| {
            for (&tree.states) |*s| {
                s.deinit(alloc);
                s.* = try Helper.build(alloc, rng, &kinds);
            }
            const depth = rng.intRangeAtMost(usize, 1, 3);
            for (1..depth + 1) |level| {
                var snap = if (rng.boolean())
                    try tree.resolvers[level - 1].resolve(alloc, node_ids[level])
                else
                    try tree.resolvers[level - 1].resolveForUser(alloc, node_ids[level], .auto);
                defer snap.deinit(alloc);
                try session_permission_state.validate(snap.permission_state);
                var buf: [24]u8 = undefined;
                for (kinds) |kind| {
                    for (0..6) |slot| {
                        const canon = try std.mem.print(&buf, "tk-{d}", .{slot});
                        const key = try session_permission_state.RuleKey.init(kind, canon);
                        var any_deny = false;
                        for (0..level + 1) |anc| {
                            if (session_permission_state.decide(tree.states[anc], key) == .deny) {
                                any_deny = true;
                                break;
                            }
                        }
                        const expected: session_permission_state.StateDecision = if (any_deny) .deny else .unresolved;
                        try std.testing.expectEqual(expected, session_permission_state.decide(snap.permission_state, key));
                    }
                }
            }
        }
    }
}
