const std = @import("std");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const mcp_access = @import("../mcp/mcp.zig").access_policy;
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/permissions.zig").session_permission_state;
const session_store = @import("../session/session.zig").session_store;
const types = @import("shared").types;
const profiles = @import("../profiles/profiles.zig");
const profile_paths = @import("shared").profile_paths;
const started_with_mod = profiles.started_with;
const profile_loader = @import("../../host/profiles/profile_loader.zig");
const tool_placement = @import("../../core/config/tool_placement.zig");
const call_permission = @import("../permissions/permissions.zig").call_permission;
const toolbox = @import("../tools/tools.zig").toolbox;
const io_mod = @import("shared").io;
const debug_trace = @import("shared").debug_trace;
const testing_allocator = @import("shared").testing_allocator;

const Allocator = std.mem.Allocator;

pub const PermissionAdmissionError = error{PermissionEscalation};

fn permissionRank(mode: types.PermissionMode) u2 {
    return switch (mode) {
        .ask => 0,
        .auto => 1,
        .yolo => 2,
    };
}

pub fn admitChildPermission(
    parent: types.PermissionMode,
    requested: ?types.PermissionMode,
) PermissionAdmissionError!types.PermissionMode {
    const child = requested orelse parent;
    if (permissionRank(child) > permissionRank(parent)) {
        return error.PermissionEscalation;
    }
    return child;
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
        const owned_tools = try cloneStrings(alloc, tools);
        errdefer freeStrings(alloc, owned_tools);
        const owned_integrations = try cloneStrings(alloc, integrations);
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
    /// The permission mode agent `parent_id` works in now: an instance's
    /// own, or a subagent's as the host that started it resolves it. A
    /// child with no mode of its own or from its profile follows it on each
    /// tool call. Without it, or when it returns null, a child keeps the mode
    /// its work was sent under.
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

pub const LiveAuthority = struct {
    generation: u64,
    root_id: []const u8,
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_mode: types.PermissionMode,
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
    pub const LoadRoots = profiles.LoadRoots;

    alloc: Allocator,
    roots: LoadRoots,
    /// The host's profile loader (`Socket.load_profile`). Null gives what a
    /// loader with no profile folders gives (`profiles.loadWithoutFiles`).
    loader: ?profiles.Loader = null,
    mutex: std.Io.Mutex = .init,
    /// Keyed by child id, owned. Entries live until `deinit`.
    entries: std.array_hash_map.String(*profiles.Held) = .empty,
    /// Why the profile of a child could not be loaded the last time it was
    /// tried, keyed by child id, owned. A later load that works removes it.
    failures: std.array_hash_map.String([]u8) = .empty,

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
            profile_loader.replaceHeld(held, self.alloc, self.roots.home, self.roots.workspace_root, name, "", &failure) catch |err| {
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
            .mod => {
                if (saved.mod_name) |mod_name| {
                    const mods_dir = if (home) |h| try profile_paths.modsDir(arena, h) else null;
                    var failure: ?[]const u8 = null;
                    if (profile_loader.loadFromMod(arena, mods_dir, mod_name, name, &failure)) |loaded| {
                        profile.prompt = loaded.prompt;
                        profile.prompt_mode = loaded.prompt_mode;
                        prompt = "read";
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => prompt = "not_loaded",
                    }
                } else {
                    prompt = "not_in_source";
                }
            },
            .home, .project => {
                var roots = try profile_loader.Roots.init(
                    arena,
                    if (saved.source == .home) home else null,
                    if (saved.source == .project) workspace_root else null,
                );
                // Restore reads only the saved source, never mods.
                roots.mods_dir = null;
                var failure: ?[]const u8 = null;
                if (profile_loader.load(arena, roots, name, &failure)) |loaded| {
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
    /// profile's, else the one its parent works in now. Its tool calls are
    /// decided in this mode, and the host that started it asks here for
    /// the mode its own subagents follow. Reads the registry without the
    /// store lock, so the main loop can call it while a save runs.
    pub fn currentMode(self: *Resolver, alloc: Allocator, child_id: []const u8) Error!types.PermissionMode {
        domain.validateId(child_id) catch return error.ChildNotAttached;
        domain.validateId(self.root_id) catch return error.ChildNotAttached;
        const parent_mode = self.host.parentPermissionMode(alloc, self.root_id);
        const store = child_state.Store{ .children = self.children, .parent_id = self.root_id };
        var registry = store.load(alloc) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
        defer registry.deinit(alloc);
        const child = registry.findById(child_id) orelse return error.ChildNotAttached;
        // Without its parent's mode it keeps the one its work was sent
        // under, or ask with no work.
        const sent: types.PermissionMode = if (child.active) |work| work.permission_mode else .ask;
        return self.modeFor(child_id, try self.profileOf(child_id, child.*), parent_mode orelse sent);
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

    /// Child `child_id`'s mode, given the one it would otherwise follow:
    /// the mode chosen on its own screen, else its profile's, which wins
    /// even when looser than `inherited`, else `inherited`.
    fn modeFor(
        self: *Resolver,
        child_id: []const u8,
        profile: ?*const profiles.Profile,
        inherited: types.PermissionMode,
    ) types.PermissionMode {
        if (self.host.childPermissionMode(child_id)) |own| return own;
        return if (profile) |value| profiles.permissionMode(value, inherited) else inherited;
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
        // The parent's current mode, resolved outside the store lock: the
        // host's hook takes the authority lock, and a subagent parent's
        // reads its own parent's registry.
        const parent_mode = self.host.parentPermissionMode(alloc, self.root_id);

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
            break :blk .{
                .generation = registry.generation,
                // It follows its parent's current mode, and keeps the one its
                // work was sent under only where the host can't say it.
                .permission_mode = self.modeFor(child_id, profile, parent_mode orelse sent),
                .profile = profile,
            };
        };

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
        const integrations = try cloneWithoutDeniedMcp(alloc, scoped, current.permission_mode, host.rules);
        errdefer freeStrings(alloc, integrations);
        var rules = try types.dupePermissionRuleSet(alloc, host.rules);
        errdefer rules.deinit(alloc);
        const permission_state = session_permission_state.dupe(
            alloc,
            host.permission_state,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidControlRecord,
        };
        errdefer {
            var value = permission_state;
            value.deinit(alloc);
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
                current.generation,
                host_generation,
            ),
            .tools = tools,
            .integrations = integrations,
            .rules = rules,
            .grants = try types.dupePermissionGrantSlice(alloc, host.grants),
            .permission_state = permission_state,
            .permission_mode = current.permission_mode,
            .mcp_view = mcp_view,
        };
    }
};

pub const ToolAuthorityDecision = enum { allow, ask, deny, unavailable };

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
    const permission_name = call_permission.permissionNameForTool(tool_name, target_kind);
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

fn hostGeneration(
    tools: []const []const u8,
    integrations: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.host-authority.v4\x00");
    for (tools) |tool| hashString(&hash, tool);
    for (integrations) |integration| hashString(&hash, integration);
    for (rules.rules) |rule| {
        hashString(&hash, rule.permission);
        hashString(&hash, rule.pattern);
        hashString(&hash, @tagName(rule.action));
    }
    for (grants) |grant| {
        hashString(&hash, grant.tool_name);
        hashString(&hash, grant.target_path);
        hashU64(&hash, grant.shell_epoch);
    }
    hashU64(&hash, permission_state.version);
    hashU64(&hash, permission_state.next_generation);
    if (mcp_view) |view| {
        hashU64(&hash, view.runtime_generation);
        hashString(&hash, view.owner_id);
        hashString(&hash, view.parent_id);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return std.mem.readInt(u64, digest[0..8], .little);
}

fn authorityGeneration(
    child_id: []const u8,
    root_id: []const u8,
    child_generation: u64,
    host_generation: u64,
) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.live-authority.v2\x00");
    hashString(&hash, child_id);
    hashString(&hash, root_id);
    hashU64(&hash, child_generation);
    hashU64(&hash, host_generation);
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

fn cloneStrings(alloc: Allocator, values: []const []const u8) ![][]u8 {
    const out = try alloc.alloc([]u8, values.len);
    var copied: usize = 0;
    errdefer {
        for (out[0..copied]) |value| alloc.free(value);
        alloc.free(out);
    }
    for (values) |value| {
        out[copied] = try alloc.dupe(u8, value);
        copied += 1;
    }
    return out;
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
    return cloneStrings(alloc, kept.items);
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
    const value = profile orelse return cloneStrings(alloc, values);
    if (!profiles.setsMcpServers(value)) return cloneStrings(alloc, values);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        const server = if (view) |known| if (known.tool(name)) |tool| tool.server_name else name else name;
        if (profiles.allowsMcpServer(value, server)) try kept.append(alloc, name);
    }
    return cloneStrings(alloc, kept.items);
}

/// `values`, MCP tool names, without the ones a deny rule names, except for an
/// agent in full access (`permissions.mcpRules`). The hosts list every loaded
/// tool, so this is the one place the rules cut a subagent's integrations.
fn cloneWithoutDeniedMcp(
    alloc: Allocator,
    values: []const []const u8,
    mode: types.PermissionMode,
    rules: types.PermissionRuleSet,
) ![][]u8 {
    const used = permissions.mcpRules(mode, rules);
    var kept: std.ArrayList([]const u8) = .empty;
    defer kept.deinit(alloc);
    for (values) |name| {
        if (permissions.rulesDenyAllTargetsForPermission(used, name)) continue;
        try kept.append(alloc, name);
    }
    return cloneStrings(alloc, kept.items);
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

test "child permission admission inherits without elevation" {
    try std.testing.expectEqual(
        types.PermissionMode.auto,
        try admitChildPermission(.auto, null),
    );
    try std.testing.expectError(
        error.PermissionEscalation,
        admitChildPermission(.ask, .auto),
    );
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

test "a session approval lets an asked action run, and never a tool the child lacks or a denied one" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = "/tmp/workspace/app/page.tsx";
    // The grants a file change's approval offers: the workspace tree.
    const approved = try permissions.suggestedSessionGrants(arena, "/tmp/workspace", "write_file", target, .path_create_parent, 0, false);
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

test "FXC-2119: decideToolAuthority maps shell run to run_command and shell interact/stop to terminal" {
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

test "FXC-2262: decideToolAuthority separates run_command and terminal grants and maps renamed command tools" {
    const shell_snapshot = @import("../../core/terminal/shell_snapshot.zig");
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
                var current = try store.load(alloc);
                defer current.deinit(alloc);
                var host = try HostAuthority.capture(alloc, &.{ "read_file", "subagent" }, &.{}, .{}, &.{});
                defer host.deinit(alloc);
                try std.testing.expectEqual(
                    authorityGeneration("authority-child", parent.parent.id(), current.generation, host.generation),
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
    // The profile's own mode wins, even looser than the parent's.
    try std.testing.expectEqual(types.PermissionMode.auto, profiled.permission_mode);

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

    // A turn the user typed is still narrowed by the profile, whose own
    // mode wins.
    var profiled = try resolver.resolveForUser(alloc, "profiled-child", .ask);
    defer profiled.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), profiled.tools.len);
    try std.testing.expectEqualStrings("read_file", profiled.tools[0]);
    try std.testing.expectEqual(types.PermissionMode.auto, profiled.permission_mode);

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

    // A profile's mode wins over the parent's either way.
    var profiled = try resolver.resolve(alloc, "profiled-child");
    defer profiled.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.auto, profiled.permission_mode);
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
fn startedIn(arena: Allocator, roots: profile_loader.Roots, name: []const u8) !started_with_mod.StartedWith {
    var failure: ?[]const u8 = null;
    const loaded = try profile_loader.load(arena, roots, name, &failure);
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
    try profile_loader.writeTestFile(tmp.dir, "a/.fx/agents/reviewer/profile.json", "{\"description\": \"Reads\", \"tools\": [\"read_file\"], \"mcp_servers\": [\"github\"]}");
    try profile_loader.writeTestFile(tmp.dir, "a/.fx/agents/reviewer/prompt.md", "Review only.");
    try profile_loader.writeTestFile(tmp.dir, "b/.fx/agents/reviewer/profile.json", "{\"description\": \"Writes\", \"tools\": [\"write_file\"], \"mcp_servers\": [\"slack\"]}");
    try profile_loader.writeTestFile(tmp.dir, "b/.fx/agents/reviewer/prompt.md", "Write freely.");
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
    try registry.setStartedWith(alloc, "saved", try startedIn(arena, try profile_loader.Roots.init(arena, null, repo_a), "reviewer"));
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
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/loose/profile.json", "{\"description\": \"Edited\", \"permission_mode\": \"ask\", \"tools\": [\"write_file\"]}");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");

    var host: LiveHost = .{};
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

    // A mode the profile set stays, whatever the parent does.
    var loose_after = try resolver.resolve(alloc, "loose");
    defer loose_after.deinit(alloc);
    try std.testing.expectEqual(types.PermissionMode.yolo, loose_after.permission_mode);
    try std.testing.expectEqual(types.PermissionMode.yolo, try resolver.currentMode(alloc, "loose"));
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
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/reviewer/profile.json", "{\"description\": \"Mine\"}");
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/reviewer/prompt.md", "Mine.");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/reviewer/profile.json", "{\"description\": \"Theirs\"}");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/reviewer/prompt.md", "Theirs.");
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/shadowed/profile.json", "{not json");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/shadowed/profile.json", "{\"description\": \"Theirs\"}");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/shadowed/prompt.md", "Theirs shadowed.");
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/home-only/profile.json", "{\"description\": \"Mine\"}");
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/home-only/prompt.md", "Mine only.");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/home-only/profile.json", "{not json");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/agent/profile.json", "{\"description\": \"Theirs\", \"prompt\": \"replace\"}");
    try profile_loader.writeTestFile(tmp.dir, "repo/.fx/agents/agent/prompt.md", "Theirs replaces fx's own.");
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

test "a child started from a mod restores its prompt from that mod only" {
    if (comptime @import("build_options").libfx) return error.SkipZigTest;
    const mods_mod = @import("../../core/mods/mods.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/reviewer/profile.json", "{\"description\": \"Home\"}");
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/reviewer/prompt.md", "Home prompt.");
    try profile_loader.writeTestFile(tmp.dir, "src-alpha/mod.json", "{\"name\":\"alpha\",\"version\":\"1.0.0\"}");
    try profile_loader.writeTestFile(tmp.dir, "src-alpha/agents/reviewer/profile.json", "{\"description\": \"Alpha\"}");
    try profile_loader.writeTestFile(tmp.dir, "src-alpha/agents/reviewer/prompt.md", "Alpha v1 prompt.");
    try profile_loader.writeTestFile(tmp.dir, "src-beta/mod.json", "{\"name\":\"beta\",\"version\":\"1.0.0\"}");
    try profile_loader.writeTestFile(tmp.dir, "src-beta/agents/reviewer/profile.json", "{\"description\": \"Beta\"}");
    try profile_loader.writeTestFile(tmp.dir, "src-beta/agents/reviewer/prompt.md", "Beta prompt.");

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/mods");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const mods_dir = try std.Io.Dir.path.join(arena, &.{ fx_home, ".fx", "mods" });
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "alpha", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-alpha"))) == .ok);
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "beta", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-beta"))) == .ok);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null } };
    defer cache.deinit();
    // Even though home and beta also define `reviewer`, `alpha` restores its own prompt.
    try std.testing.expectEqualStrings("Alpha v1 prompt.", (try cache.get("kid-a", "reviewer", .{ .source = .mod, .mod_name = "alpha" })).prompt);

    // Updating `alpha` applies to a subsequent restore.
    try profile_loader.writeTestFile(tmp.dir, "src-alpha/mod.json", "{\"name\":\"alpha\",\"version\":\"2.0.0\"}");
    try profile_loader.writeTestFile(tmp.dir, "src-alpha/agents/reviewer/prompt.md", "Alpha v2 prompt.");
    try std.testing.expect((try mods_mod.update(arena, mods_dir, "alpha", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-alpha"))) == .ok);
    try std.testing.expectEqualStrings("Alpha v2 prompt.", (try cache.get("kid-a2", "reviewer", .{ .source = .mod, .mod_name = "alpha" })).prompt);

    // Disabling `alpha` keeps the child working with saved tools and empty prompt.
    try std.testing.expect((try mods_mod.setOn(arena, mods_dir, "alpha", false)) == .ok);
    const disabled = try cache.get("kid-off", "reviewer", .{ .source = .mod, .mod_name = "alpha", .tools = &.{"read_file"} });
    try std.testing.expectEqualStrings("", disabled.prompt);
    try std.testing.expect(profiles.setsTools(disabled));
}

test "a profile that could not be loaded keeps its message until a load works" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/broken/profile.json", "{not json");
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
    try profile_loader.writeTestFile(tmp.dir, "home/.fx/agents/broken/profile.json", "{\"description\": \"Fixed\"}");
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
        const kept = try cloneWithoutDeniedMcp(alloc, &names, mode, rules);
        defer freeStrings(alloc, kept);
        try std.testing.expectEqual(@as(usize, 2), kept.len);
        try std.testing.expectEqualStrings("mcp_a_open", kept[0]);
        try std.testing.expectEqualStrings("mcp_b_open", kept[1]);
    }
    const all = try cloneWithoutDeniedMcp(alloc, &names, .yolo, rules);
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
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .ask, .created_at_ms = 1 };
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

/// The engine tests' profile loader (`Socket.load_profile`): it answers with
/// `answer`, named as asked, or as an unknown profile when it is null, and
/// records each question.
const FakeProfileLoader = struct {
    var answer: ?profiles.Profile = null;
    var asked: [8]profiles.LoadFrom = undefined;
    var asked_count: usize = 0;

    fn reset(with: ?profiles.Profile) void {
        answer = with;
        asked_count = 0;
    }

    fn load(arena: Allocator, _: profiles.LoadRoots, name: []const u8, from: profiles.LoadFrom, failure: *?[]const u8) profiles.LoadError!profiles.Profile {
        if (asked_count < asked.len) asked[asked_count] = from;
        asked_count += 1;
        var profile = answer orelse {
            failure.* = try arena.print("fake: no profile named '{s}'", .{name});
            return error.ProfileNotFound;
        };
        profile.name = try arena.dupe(u8, name);
        return profile;
    }
};

test "a child's profile comes from the host's loader, not the profile files on disk" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The home holds a reviewer that writes; the host's loader answers one that reads.
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/agents/reviewer");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.fx/agents/reviewer/profile.json", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{\"description\": \"Writes\", \"tools\": [\"write_file\"]}");
    }
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    FakeProfileLoader.reset(.{ .name = "", .description = "Reads", .source = .home, .tools = &.{"read_file"} });
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = home, .workspace_root = null }, .loader = FakeProfileLoader.load };
    defer cache.deinit();

    const profile = try cache.get("child-1", "reviewer", null);
    try std.testing.expectEqual(@as(usize, 1), profile.tools.?.len);
    try std.testing.expectEqualStrings("read_file", profile.tools.?[0]);
    try std.testing.expectEqual(@as(usize, 1), FakeProfileLoader.asked_count);
    try std.testing.expect(FakeProfileLoader.asked[0] == .any);
    // Loaded once: the child keeps it, and the loader is not asked again.
    _ = try cache.get("child-1", "reviewer", null);
    try std.testing.expectEqual(@as(usize, 1), FakeProfileLoader.asked_count);
}

test "a saved child's prompt is asked of the loader from its saved source alone, and an answer from elsewhere gives none" {
    const alloc = std.testing.allocator;
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = "/nonexistent/home", .workspace_root = "/nonexistent/repo" }, .loader = FakeProfileLoader.load };
    defer cache.deinit();
    const saved: started_with_mod.StartedWith = .{ .source = .home, .tools = &.{"read_file"} };

    // A profile of the same name from the repository cannot supply the prompt.
    FakeProfileLoader.reset(.{ .name = "", .description = "Repo", .source = .project, .prompt = "Repo prompt." });
    const elsewhere = try cache.get("child-a", "reviewer", saved);
    try std.testing.expectEqualStrings("", elsewhere.prompt);
    try std.testing.expectEqualStrings("read_file", elsewhere.tools.?[0]);
    try std.testing.expectEqual(@as(usize, 1), FakeProfileLoader.asked_count);
    try std.testing.expect(FakeProfileLoader.asked[0] == .home);

    // The saved source's own profile gives its prompt and prompt mode.
    FakeProfileLoader.reset(.{ .name = "", .description = "Own", .source = .home, .prompt = "Own prompt.", .prompt_mode = .replace });
    const own = try cache.get("child-b", "reviewer", saved);
    try std.testing.expectEqualStrings("Own prompt.", own.prompt);
    try std.testing.expectEqual(profiles.PromptMode.replace, own.prompt_mode);
    try std.testing.expect(FakeProfileLoader.asked[0] == .home);

    // A child started from a mod asks for that mod alone.
    FakeProfileLoader.reset(.{ .name = "", .description = "Mod", .source = .mod, .mod_name = "m1", .prompt = "Mod prompt." });
    const from_mod = try cache.get("child-c", "reviewer", .{ .source = .mod, .mod_name = "m1" });
    try std.testing.expectEqualStrings("Mod prompt.", from_mod.prompt);
    try std.testing.expectEqual(@as(usize, 1), FakeProfileLoader.asked_count);
    try std.testing.expectEqualStrings("m1", FakeProfileLoader.asked[0].mod);
}

test "with no profile loader, a child's profile gets the answer an unknown profile gets" {
    const alloc = std.testing.allocator;
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = null } };
    defer cache.deinit();
    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("child-1", "reviewer", null));
    const reason = (try cache.failureOf(alloc, "child-1")).?;
    defer alloc.free(reason);
    try std.testing.expectEqualStrings("no profile named 'reviewer'. Profiles: agent, main", reason);
    // fx's own profiles still load.
    const agent = try cache.get("child-2", "agent", null);
    try std.testing.expectEqual(profiles.Source.builtin, agent.source);
}
