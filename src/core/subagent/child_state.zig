const std = @import("std");
const builtin = @import("builtin");
const collections = @import("../shared/collections.zig");
const domain = @import("domain.zig");
const profiles = @import("../profiles/profiles.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const reports = @import("reports.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const session_adapter = @import("../session/session_adapter.zig");
const session_sink = @import("../session/session_sink.zig");
const session_codec = @import("../session/session_codec.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_store = @import("../session/session_store.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const schema_version: u64 = 2;
const owner_marker_file = "owner.json";
const legacy_control_file = "control.json";
pub const max_state_bytes: usize = 512 * 1024;
pub const max_children: usize = 256;

const PersistentIdentity = struct {
    agent: []u8,
    instructions: []u8,

    fn deinit(self: *PersistentIdentity, alloc: Allocator) void {
        alloc.free(self.agent);
        if (self.instructions.len > 0) alloc.free(self.instructions);
        self.* = undefined;
    }

    fn clone(self: PersistentIdentity, alloc: Allocator) !PersistentIdentity {
        const agent = try alloc.dupe(u8, self.agent);
        errdefer alloc.free(agent);
        return .{
            .agent = agent,
            .instructions = if (self.instructions.len == 0)
                &.{}
            else
                try alloc.dupe(u8, self.instructions),
        };
    }
};

pub const Kind = union(enum) {
    one_off,
    persistent: PersistentIdentity,
};
pub const Phase = enum { idle, running, awaiting_approval, interrupted, finished };
/// `lost`: the work never reached the child's log before a crash; only a
/// v2 parent's reopen repair records it (D33).
pub const Outcome = enum { completed, failed, cancelled, interrupted, lost };

/// Why a work ended cancelled, when fx knows: the user stopped its turn,
/// fx quit while it ran, or the user closed the child from the agent list.
/// A work that completed, and that the user closed while it ran or just
/// after it returned, also has `user_close`.
pub const Cause = enum { user_stop, fx_quit, user_close };

/// Who started a finished work and why it was cancelled, or that the user
/// closed a work that completed. A finish that owes a report saves them, so
/// a report posted after a restart still says so.
pub const EndFacts = struct {
    started_by: reports.StartedBy = .parent,
    cause: ?Cause = null,
    /// How many of the parent's messages the work carried when its turn
    /// never began, as for a start that failed or that the child's worker
    /// refused; null for a work whose turn began.
    unrun_messages: ?usize = null,
    /// True when a completed work experienced at least one automatic retry.
    recovered_from_retry: bool = false,
};

pub const ChildSettings = struct {
    model: ?[]u8 = null,
    effort: ?types.ReasoningEffort = null,
    pub noinline fn deinit(self: *ChildSettings, alloc: Allocator) void {
        if (self.model) |value| alloc.free(value);
        self.* = undefined;
    }
    pub noinline fn clone(self: ChildSettings, alloc: Allocator) !ChildSettings {
        return .{
            .model = if (self.model) |value| try alloc.dupe(u8, value) else null,
            .effort = self.effort,
        };
    }
    pub noinline fn cloneOwned(self: ChildSettings, alloc: Allocator) !*ChildSettings {
        const owned = try alloc.create(ChildSettings);
        errdefer alloc.destroy(owned);
        owned.* = try self.clone(alloc);
        return owned;
    }
    pub fn isEmpty(self: ChildSettings) bool {
        return self.model == null and self.effort == null;
    }
    pub noinline fn mergeOwned(self: *ChildSettings, alloc: Allocator, newer: *ChildSettings) void {
        if (newer.model) |value| {
            if (self.model) |old| alloc.free(old);
            self.model = value;
            newer.model = null;
        }
        if (newer.effort) |value| self.effort = value;
    }
    pub noinline fn fillMissingFrom(self: *ChildSettings, alloc: Allocator, older: ?*const ChildSettings) Allocator.Error!void {
        const value = older orelse return;
        if (self.model == null and value.model != null) self.model = try alloc.dupe(u8, value.model.?);
        if (self.effort == null) self.effort = value.effort;
    }
    pub noinline fn apply(self: ChildSettings, alloc: Allocator, preferences: *session_codec.DurableSessionPreferences, choices: session_adapter.ChildChoice) Allocator.Error!bool {
        var changed = false;
        if (!choices.model_by_person) if (self.model) |value| {
            if (!std.mem.eql(u8, value, preferences.model)) {
                const owned = try alloc.dupe(u8, value);
                alloc.free(preferences.model);
                preferences.model = owned;
                preferences.fast_mode = false;
                preferences.ultrafast_mode = false;
                changed = true;
            }
        };
        if (!choices.effort_by_person) if (self.effort) |value| {
            if (!value.eql(preferences.effort)) {
                preferences.effort = value;
                changed = true;
            }
        };
        return changed;
    }
};
pub const ActiveWork = struct {
    id: []u8,
    request_fingerprint: [32]u8 = @splat(0),
    message: []u8,
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,
    permission_mode: types.PermissionMode = .yolo,
    created_at_ms: i64,
    /// Who started the work: its parent's message, or a turn the user typed
    /// on the child's screen or its own child's report woke.
    started_by: reports.StartedBy = .parent,
    /// The work this one continues, as its parent's spawn named it. The
    /// report for that work is not owed (`reports.PendingFold`). Null for a
    /// work that continues none. Owned.
    replaces: ?[]const u8 = null,
    /// The message's own settings, applied to this work.
    settings: ?*ChildSettings = null,
    /// Joined settings this work took from the queue.
    carried: ?*ChildSettings = null,
    /// True once a turn used settings, so an end does not put them back.
    settings_used: bool = false,

    pub fn deinit(self: *ActiveWork, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.message);
        if (self.root_user_intent_context.len > 0) {
            alloc.free(self.root_user_intent_context);
        }
        freeStrings(alloc, self.root_user_messages);
        if (self.replaces) |value| alloc.free(value);
        freeChildSettingsPair(&self.settings, &self.carried, alloc);
        self.* = undefined;
    }

    pub fn clone(self: ActiveWork, alloc: Allocator) !ActiveWork {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        const message = try alloc.dupe(u8, self.message);
        errdefer alloc.free(message);
        const context = try alloc.dupe(u8, self.root_user_intent_context);
        errdefer alloc.free(context);
        const replaces = if (self.replaces) |value| try alloc.dupe(u8, value) else null;
        errdefer if (replaces) |value| alloc.free(value);
        const extras = try cloneWorkExtras(self, alloc);
        return .{
            .id = id,
            .request_fingerprint = self.request_fingerprint,
            .message = message,
            .root_user_intent_context = context,
            .root_user_messages = extras.root_user_messages,
            .root_user_evidence_complete = self.root_user_evidence_complete,
            .permission_mode = self.permission_mode,
            .created_at_ms = self.created_at_ms,
            .started_by = self.started_by,
            .replaces = replaces,
            .settings = extras.settings.settings,
            .carried = extras.settings.carried,
            .settings_used = self.settings_used,
        };
    }
    pub const WorkSettings = struct {
        settings: ?*ChildSettings = null,
        carried: ?*ChildSettings = null,
        pub fn deinit(self: *WorkSettings, alloc: Allocator) void {
            freeChildSettingsPair(&self.settings, &self.carried, alloc);
        }
    };
    pub noinline fn cloneWorkSettings(self: ActiveWork, alloc: Allocator) !WorkSettings {
        if (comptime host_target.is_wasm) return .{};
        var result: WorkSettings = .{};
        errdefer result.deinit(alloc);
        if (self.settings) |value| result.settings = try value.cloneOwned(alloc);
        if (self.carried) |value| result.carried = try value.cloneOwned(alloc);
        return result;
    }
    const WorkExtras = struct { root_user_messages: [][]u8 = &.{}, settings: WorkSettings = .{} };
    noinline fn cloneWorkExtras(self: ActiveWork, alloc: Allocator) !WorkExtras {
        var extras: WorkExtras = .{};
        errdefer {
            freeStrings(alloc, extras.root_user_messages);
            extras.settings.deinit(alloc);
        }
        extras.root_user_messages = try cloneStrings(alloc, self.root_user_messages);
        extras.settings = try self.cloneWorkSettings(alloc);
        return extras;
    }
    pub noinline fn freeChildSettingsPair(settings: *?*ChildSettings, carried: *?*ChildSettings, alloc: Allocator) void {
        if (comptime host_target.is_wasm) return;
        if (settings.*) |value| {
            value.deinit(alloc);
            alloc.destroy(value);
            settings.* = null;
        }
        if (carried.*) |value| {
            value.deinit(alloc);
            alloc.destroy(value);
            carried.* = null;
        }
    }

    pub fn queuedMessage(
        self: ActiveWork,
        alloc: Allocator,
        parent_id: []const u8,
        instructions: []const u8,
    ) !domain.QueuedMessage {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        const source_id = try alloc.dupe(u8, parent_id);
        errdefer alloc.free(source_id);
        const content = try alloc.dupe(u8, self.message);
        errdefer alloc.free(content);
        const overlay: []u8 = if (instructions.len == 0)
            &.{}
        else
            try alloc.dupe(u8, instructions);
        errdefer if (overlay.len > 0) alloc.free(overlay);
        const root_context = try alloc.dupe(u8, self.root_user_intent_context);
        errdefer if (root_context.len > 0) alloc.free(root_context);
        return .{
            .id = id,
            .source_id = source_id,
            .content = content,
            .system_prompt_overlay = overlay,
            .root_user_intent_context = root_context,
            .root_user_messages = try cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
            .created_at_ms = self.created_at_ms,
        };
    }
};

/// The admission a child's last work ran under, as its spawn line saved it.
/// A continuation of that work copies it. Only these fields: a saved
/// admission has no work id, message, or start time of its own. Owned.
pub const Admission = struct {
    started_by: reports.StartedBy = .parent,
    permission_mode: types.PermissionMode,
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,

    fn deinit(self: *Admission, alloc: Allocator) void {
        if (self.root_user_intent_context.len > 0) alloc.free(self.root_user_intent_context);
        freeStrings(alloc, self.root_user_messages);
        self.* = undefined;
    }

    fn clone(self: Admission, alloc: Allocator) !Admission {
        const context = try alloc.dupe(u8, self.root_user_intent_context);
        errdefer alloc.free(context);
        return .{
            .started_by = self.started_by,
            .permission_mode = self.permission_mode,
            .root_user_intent_context = context,
            .root_user_messages = try cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
        };
    }
};

pub const Child = struct {
    id: []u8,
    kind: Kind,
    phase: Phase,
    work_generation: u64 = 0,
    active: ?ActiveWork = null,
    last_work_id: ?[]u8 = null,
    last_request_fingerprint: ?[32]u8 = null,
    last_outcome: ?Outcome = null,
    last_failure: ?types.ModelFailureDiagnostic = null,
    /// Whether the last finished work owes the parent a report, recorded
    /// on its `child_finished` line.
    last_report_owed: bool = false,
    /// Who started the last finished work and why it was cancelled, or that
    /// the user closed a work that completed, kept only when it owes a report.
    last_end: EndFacts = .{},
    /// When the child reports back on its own. Set by its parent's accepted
    /// messages. Each spawn line writes it, and so does the end of a work
    /// that a message changed it during (`planLines`).
    report_rule: reports.Rule = .final,
    /// The rule the parent's log gives a later fx: the newest spawn's, or
    /// the newest finish's when that one names one (`childFromFolded`).
    logged_rule: reports.Rule = .final,
    /// The agent profile the child started in, or null for fx's `agent`.
    /// Fixed when the child is created. Owned.
    profile: ?[]u8 = null,
    /// What that profile set when the child started: its tools, MCP servers,
    /// and mode. Fixed when the child is created, and recorded on each spawn
    /// line, so the child keeps them across a restart, a resume elsewhere,
    /// and an edit of the profile. Null for a child that started in no
    /// profile, one from before it was saved, and one whose profile did not
    /// fit (`started_with.max_bytes`); such a child reads its profile by
    /// name again. Owned.
    started_with: ?started_with_mod.StartedWith = null,
    /// What the child is for, as its parent sees it in its list of
    /// subagents: a short line from its first instructions or task
    /// (`purposeOf`). Fixed when the child is created, and
    /// recorded on each spawn line, so it survives a restart. Null for a
    /// child from before it. Owned.
    purpose: ?[]u8 = null,
    /// The admission the last work ran under, which a continuation of that
    /// work copies. Null for a line from before the admission was saved,
    /// since such a line names no permission mode, and a continuation must
    /// not run under a guessed one. Owned.
    last_admission: ?Admission = null,

    pub fn deinit(self: *Child, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.profile) |name| alloc.free(name);
        if (self.started_with) |started| started_with_mod.free(alloc, started);
        if (self.purpose) |text| alloc.free(text);
        switch (self.kind) {
            .one_off => {},
            .persistent => |*persistent| persistent.deinit(alloc),
        }
        if (self.active) |*active| active.deinit(alloc);
        if (self.last_work_id) |id| alloc.free(id);
        if (self.last_admission) |*admission| admission.deinit(alloc);
        self.* = undefined;
    }

    fn clone(self: Child, alloc: Allocator) !Child {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        var kind = switch (self.kind) {
            .one_off => Kind.one_off,
            .persistent => |persistent| Kind{ .persistent = try persistent.clone(alloc) },
        };
        errdefer switch (kind) {
            .one_off => {},
            .persistent => |*persistent| persistent.deinit(alloc),
        };
        var active = if (self.active) |value| try value.clone(alloc) else null;
        errdefer if (active) |*value| value.deinit(alloc);
        const profile = if (self.profile) |name| try alloc.dupe(u8, name) else null;
        errdefer if (profile) |name| alloc.free(name);
        const started_with = if (self.started_with) |started| try started_with_mod.dupe(alloc, started) else null;
        errdefer if (started_with) |started| started_with_mod.free(alloc, started);
        const purpose = if (self.purpose) |text| try alloc.dupe(u8, text) else null;
        errdefer if (purpose) |text| alloc.free(text);
        var last_admission = if (self.last_admission) |value| try value.clone(alloc) else null;
        errdefer if (last_admission) |*value| value.deinit(alloc);
        return .{
            .id = id,
            .kind = kind,
            .phase = self.phase,
            .profile = profile,
            .started_with = started_with,
            .purpose = purpose,
            .work_generation = self.work_generation,
            .active = active,
            .last_work_id = if (self.last_work_id) |value| try alloc.dupe(u8, value) else null,
            .last_request_fingerprint = self.last_request_fingerprint,
            .last_outcome = self.last_outcome,
            .last_failure = self.last_failure,
            .last_report_owed = self.last_report_owed,
            .last_end = self.last_end,
            .report_rule = self.report_rule,
            .logged_rule = self.logged_rule,
            .last_admission = last_admission,
        };
    }

    pub fn agentName(self: Child) ?[]const u8 {
        return switch (self.kind) {
            .one_off => null,
            .persistent => |persistent| persistent.agent,
        };
    }

    pub fn instructions(self: Child) []const u8 {
        return switch (self.kind) {
            .one_off => "",
            .persistent => |persistent| persistent.instructions,
        };
    }
};

pub const Registry = struct {
    parent_id: []u8,
    generation: u64 = 0,
    children: []Child = &.{},

    pub fn init(alloc: Allocator, parent_id: []const u8) !Registry {
        domain.validateId(parent_id) catch return error.InvalidParentId;
        return .{ .parent_id = try alloc.dupe(u8, parent_id) };
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        alloc.free(self.parent_id);
        for (self.children) |*child| child.deinit(alloc);
        if (self.children.len > 0) alloc.free(self.children);
        self.* = undefined;
    }

    pub fn clone(self: Registry, alloc: Allocator) !Registry {
        const parent_id = try alloc.dupe(u8, self.parent_id);
        errdefer alloc.free(parent_id);
        const children = try alloc.alloc(Child, self.children.len);
        var built: usize = 0;
        errdefer {
            for (children[0..built]) |*child| child.deinit(alloc);
            alloc.free(children);
        }
        for (self.children) |child| {
            children[built] = try child.clone(alloc);
            built += 1;
        }
        return .{
            .parent_id = parent_id,
            .generation = self.generation,
            .children = children,
        };
    }

    pub fn findById(self: *Registry, child_id: []const u8) ?*Child {
        for (self.children) |*child| {
            if (std.mem.eql(u8, child.id, child_id)) return child;
        }
        return null;
    }

    /// Records the profile a new child started in. A child keeps it for life.
    pub fn setProfile(self: *Registry, alloc: Allocator, child_id: []const u8, name: []const u8) !void {
        if (!profiles.validName(name)) return error.InvalidState;
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.profile != null) return error.InvalidState;
        child.profile = try alloc.dupe(u8, name);
    }

    /// Records what the profile a new child started in set, which `setProfile`
    /// named. A child keeps it for life. `started` is copied.
    pub fn setStartedWith(self: *Registry, alloc: Allocator, child_id: []const u8, started: started_with_mod.StartedWith) !void {
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.profile == null or child.started_with != null) return error.InvalidState;
        child.started_with = try started_with_mod.dupe(alloc, started);
    }

    /// Records what a new child is for. A child keeps it for life.
    pub fn setPurpose(self: *Registry, alloc: Allocator, child_id: []const u8, text: []const u8) !void {
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.purpose != null) return error.InvalidState;
        if (text.len == 0) return;
        child.purpose = try alloc.dupe(u8, text);
    }

    pub fn setReportRule(self: *Registry, child_id: []const u8, rule: reports.Rule) !void {
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.report_rule == rule) return;
        child.report_rule = rule;
        self.generation +|= 1;
    }

    pub fn findPersistent(self: *Registry, agent: []const u8) ?*Child {
        for (self.children) |*child| {
            const name = child.agentName() orelse continue;
            if (std.mem.eql(u8, name, agent)) return child;
        }
        return null;
    }

    pub fn findByOperation(
        self: *Registry,
        operation_id: []const u8,
    ) ?*Child {
        for (self.children) |*child| {
            if (child.active) |active| {
                if (std.mem.eql(u8, active.id, operation_id)) return child;
            }
            if (child.last_work_id) |work_id| {
                if (std.mem.eql(u8, work_id, operation_id)) return child;
            }
        }
        return null;
    }

    pub fn operationFingerprint(child: Child, operation_id: []const u8) ?[32]u8 {
        if (child.active) |active| {
            if (std.mem.eql(u8, active.id, operation_id)) {
                return active.request_fingerprint;
            }
        }
        if (child.last_work_id) |work_id| {
            if (std.mem.eql(u8, work_id, operation_id)) {
                return child.last_request_fingerprint;
            }
        }
        return null;
    }

    pub fn appendOneOff(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        active: ActiveWork,
    ) !void {
        const owned_id = try alloc.dupe(u8, child_id);
        errdefer alloc.free(owned_id);
        var cloned_active = try active.clone(alloc);
        errdefer cloned_active.deinit(alloc);
        try self.appendChild(alloc, .{
            .id = owned_id,
            .kind = .one_off,
            .phase = .running,
            .work_generation = 1,
            .active = cloned_active,
        });
    }

    pub fn appendPersistent(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        agent: []const u8,
        instructions: []const u8,
        active: ActiveWork,
    ) !void {
        if (!domain.validAgentName(agent) or
            !domain.validInstructions(instructions)) return error.InvalidState;
        if (self.findPersistent(agent) != null) return error.AgentAlreadyExists;
        const owned_agent = try alloc.dupe(u8, agent);
        errdefer alloc.free(owned_agent);
        const owned_instructions: []u8 = if (instructions.len == 0)
            &.{}
        else
            try alloc.dupe(u8, instructions);
        errdefer if (owned_instructions.len > 0) alloc.free(owned_instructions);
        const persistent = PersistentIdentity{
            .agent = owned_agent,
            .instructions = owned_instructions,
        };
        const owned_id = try alloc.dupe(u8, child_id);
        errdefer alloc.free(owned_id);
        var cloned_active = try active.clone(alloc);
        errdefer cloned_active.deinit(alloc);
        try self.appendChild(alloc, .{
            .id = owned_id,
            .kind = .{ .persistent = persistent },
            .phase = .running,
            .work_generation = 1,
            .active = cloned_active,
        });
    }

    fn appendChild(self: *Registry, alloc: Allocator, child: Child) !void {
        if (self.children.len >= max_children) return error.CapacityExceeded;
        if (self.findById(child.id) != null) return error.ChildAlreadyExists;
        const next = try alloc.alloc(Child, self.children.len + 1);
        @memcpy(next[0..self.children.len], self.children);
        next[self.children.len] = child;
        if (self.children.len > 0) alloc.free(self.children);
        self.children = next;
        self.generation +|= 1;
    }

    pub fn startPersistentWork(
        self: *Registry,
        alloc: Allocator,
        agent: []const u8,
        instructions: ?[]const u8,
        active: ActiveWork,
    ) !*Child {
        if (instructions) |value| {
            if (value.len == 0 or !domain.validInstructions(value)) {
                return error.InvalidState;
            }
        }
        const child = self.findPersistent(agent) orelse return error.ChildNotFound;
        switch (child.phase) {
            .idle, .interrupted => {},
            .running, .awaiting_approval => return error.ChildBusy,
            .finished => return error.ChildNotFound,
        }
        var next_active = try active.clone(alloc);
        errdefer next_active.deinit(alloc);
        const next_instructions: ?[]u8 = if (instructions) |value|
            if (value.len == 0) &.{} else try alloc.dupe(u8, value)
        else
            null;
        errdefer if (next_instructions) |value| {
            if (value.len > 0) alloc.free(value);
        };
        if (instructions != null) switch (child.kind) {
            .one_off => return error.ChildNotFound,
            .persistent => |*persistent| {
                if (persistent.instructions.len > 0) alloc.free(persistent.instructions);
                persistent.instructions = next_instructions.?;
            },
        };
        if (child.active) |*old| old.deinit(alloc);
        child.active = next_active;
        child.phase = .running;
        child.work_generation +|= 1;
        self.generation +|= 1;
        return child;
    }

    pub fn finish(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
        outcome: Outcome,
        failure: ?types.ModelFailureDiagnostic,
    ) !void {
        return self.finishWithReport(alloc, child_id, work_id, outcome, failure, false, .{});
    }

    /// Finishes `work_id`, recording whether its end owes the parent a
    /// report (`reports.reportable`), and for one that does, `end`.
    pub fn finishWithReport(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
        outcome: Outcome,
        failure: ?types.ModelFailureDiagnostic,
        report_owed: bool,
        end: EndFacts,
    ) !void {
        const child = self.findById(child_id) orelse return error.ChildNotFound;
        const active = child.active orelse return error.StaleWork;
        if (!std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        if (failure != null and outcome != .failed) return error.InvalidState;
        const next_work_id = try alloc.dupe(u8, work_id);
        if (child.last_work_id) |old| alloc.free(old);
        child.last_work_id = next_work_id;
        child.last_request_fingerprint = active.request_fingerprint;
        child.last_outcome = outcome;
        child.last_failure = failure;
        child.last_report_owed = report_owed;
        child.last_end = if (report_owed) end else .{};
        child.active.?.deinit(alloc);
        child.active = null;
        child.phase = switch (child.kind) {
            .one_off => .finished,
            .persistent => .idle,
        };
        self.generation +|= 1;
    }

    pub fn interruptActive(self: *Registry, alloc: Allocator) void {
        var changed = false;
        for (self.children) |*child| {
            if (child.phase != .running and child.phase != .awaiting_approval) continue;
            if (child.active) |active| {
                if (child.last_work_id) |old| alloc.free(old);
                child.last_work_id = alloc.dupe(u8, active.id) catch null;
                child.last_request_fingerprint = active.request_fingerprint;
                child.last_outcome = .interrupted;
                child.last_failure = null;
                child.active.?.deinit(alloc);
                child.active = null;
            }
            child.phase = .interrupted;
            changed = true;
        }
        if (changed) self.generation +|= 1;
    }
};

/// Held across a load, a change and its save.
pub const Lock = struct {
    mutex: *std.Io.Mutex,

    pub fn release(self: *Lock) void {
        self.mutex.unlock(io_mod.getIo());
    }
};

/// A parent's children, kept in its log (D22).
pub const Store = struct {
    children: *V2Children,
    parent_id: []const u8,

    pub fn acquireLock(self: Store) Lock {
        self.children.lock.lockUncancelable(io_mod.getIo());
        return .{ .mutex = &self.children.lock };
    }

    pub fn load(self: Store, alloc: Allocator) !Registry {
        return self.children.load(alloc);
    }

    /// `load` without the lock, as `V2Children.tryLoad` reads it.
    pub fn tryLoad(self: Store, alloc: Allocator) !?Registry {
        return self.children.tryLoad(alloc);
    }

    pub fn save(self: Store, alloc: Allocator, registry: Registry) !void {
        if (!std.mem.eql(u8, registry.parent_id, self.parent_id)) {
            return error.InvalidParentId;
        }
        return self.children.save(alloc, registry);
    }

    /// Waits until a save or a close changes the registry, or until
    /// `deadline` passes. Hold the lock, as for a load: the wait releases it
    /// and takes it again.
    pub fn waitForChange(self: Store, deadline: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        return self.children.changed.waitTimeout(io_mod.getIo(), &self.children.lock, deadline);
    }

    /// Sets the report rule of child `child_id` while its work runs, as
    /// `V2Children.setRunningReportRule` does. Hold the lock, as for a load
    /// and its save.
    pub fn setRunningReportRule(self: Store, child_id: []const u8, rule: reports.Rule) !bool {
        return self.children.setRunningReportRule(child_id, rule);
    }

    /// Closes idle child `child_id` for good under work id `work_id`, as
    /// `V2Children.close` does. Hold the lock, as for a load and its save.
    pub fn close(self: Store, child_id: []const u8, work_id: []const u8) !void {
        return self.children.close(child_id, work_id);
    }

    /// The name closed child `child_id` had, as `V2Children.closedName`
    /// reads it. Hold the lock, as for a load.
    pub fn closedName(self: Store, alloc: Allocator, child_id: []const u8) !?[]u8 {
        return self.children.closedName(alloc, child_id);
    }

    /// The children the first load left out, once, as
    /// `V2Children.takeUnread` gives them. Hold the lock, as for a load.
    pub fn takeUnread(self: Store, alloc: Allocator) ![]Unread {
        return self.children.takeUnread(alloc);
    }
};

/// A parent's children in its v2 log (D22). The log is the record, and this
/// copy is the truth while this process holds the parent, the only one that
/// can append to it. Loaded on first use; each save appends what changed.
/// Unfinished work's message and evidence live only here, as v1 drops them
/// on restart too (`Registry.interruptActive`).
pub const V2Children = struct {
    alloc: Allocator,
    parent: *session_adapter.Session,
    /// The parent's workspace, borrowed; children share it.
    workspace: []const u8,
    /// Held across a load, a change and its save, as v1's `children.lock`.
    lock: std.Io.Mutex = .init,
    /// Signaled after each save and close changes the registry, for a wait
    /// that holds `lock` (`Store.waitForChange`).
    changed: std.Io.Condition = .init,
    /// Guards `registry` and `seeds`, so an unlocked load never sees a swap.
    state: std.Io.Mutex = .init,
    registry: ?Registry = null,
    /// The children the first load left out (`Unread`), until
    /// `takeUnread` takes them. Guarded by `state`.
    unread: std.ArrayList(Unread) = .empty,
    /// Settings for children with no log yet, from their admission; taken
    /// when their work first opens them (D34). Keys and models owned.
    seeds: collections.StringArrayMap(ChildSeed) = .empty,

    pub const ChildSeed = struct {
        preferences: session_codec.DurableSessionPreferences,
        language: types.ConversationLanguage,
    };

    pub fn init(alloc: Allocator, parent: *session_adapter.Session, workspace: []const u8) V2Children {
        return .{ .alloc = alloc, .parent = parent, .workspace = workspace };
    }

    /// The children of the session `sink` keeps, or null when its store
    /// keeps no subagents (D22). The sink gives the parent's log, so a host
    /// never takes the log itself.
    pub fn forSink(alloc: Allocator, sink: session_sink.SessionSink, workspace: []const u8) ?V2Children {
        const parent = sink.childLog() orelse return null;
        return init(alloc, parent, workspace);
    }

    pub fn deinit(self: *V2Children) void {
        if (self.registry) |*registry| registry.deinit(self.alloc);
        for (self.unread.items) |child| child.deinit(self.alloc);
        self.unread.deinit(self.alloc);
        for (self.seeds.keys(), self.seeds.values()) |key, seed| {
            self.alloc.free(key);
            self.alloc.free(seed.preferences.model);
        }
        self.seeds.deinit(self.alloc);
        self.* = undefined;
    }

    /// Remembers `seed` for `child_id`. When `keep_existing` is true, an
    /// already recorded seed stays in place.
    pub fn setSeed(self: *V2Children, child_id: []const u8, seed: ChildSeed, keep_existing: bool) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        if (keep_existing and self.seeds.contains(child_id)) return;
        var owned = seed;
        owned.preferences.model = try self.alloc.dupe(u8, seed.preferences.model);
        errdefer self.alloc.free(owned.preferences.model);
        if (self.seeds.getPtr(child_id)) |existing| {
            self.alloc.free(existing.preferences.model);
            existing.* = owned;
            return;
        }
        const key = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(key);
        try self.seeds.put(self.alloc, key, owned);
    }

    /// A copy of the seed for `child_id`, or null. Free its model.
    pub fn seedFor(self: *V2Children, alloc: Allocator, child_id: []const u8) !?ChildSeed {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const seed = self.seeds.get(child_id) orelse return null;
        var copy = seed;
        copy.preferences.model = try alloc.dupe(u8, seed.preferences.model);
        return copy;
    }

    fn load(self: *V2Children, alloc: Allocator) !Registry {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        return (try self.currentLocked()).clone(alloc);
    }

    /// `load` that never waits: null while a save or a close holds `state`,
    /// so a reader that must not wait, such as `/trace` on the terminal's
    /// thread, never waits on another thread's disk write.
    fn tryLoad(self: *V2Children, alloc: Allocator) !?Registry {
        if (!self.state.tryLock()) return null;
        defer self.state.unlock(io_mod.getIo());
        return try (try self.currentLocked()).clone(alloc);
    }

    fn save(self: *V2Children, alloc: Allocator, next: Registry) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const current = try self.currentLocked();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const lines = try planLines(arena.allocator(), current.*, next);
        var copy = try next.clone(self.alloc);
        errdefer copy.deinit(self.alloc);
        try self.parent.appendChildLines(lines);
        // A spawn line writes the child's rule, and so does a finish whose
        // rule differs from what the log held, so after either the log holds
        // the rule this copy has.
        for (lines) |line| {
            const child_id = switch (line) {
                inline else => |value| value.child,
            };
            if (copy.findById(child_id)) |child| child.logged_rule = child.report_rule;
        }
        current.deinit(self.alloc);
        self.registry = copy;
        self.changed.broadcast(io_mod.getIo());
    }

    /// Sets the report rule of child `child_id` in this copy while its work
    /// runs, and writes no line: that work's end writes the rule it ended
    /// under, and its next spawn writes it too (`planLines`). Returns false
    /// and changes nothing when the child has no running work, as no line
    /// would then carry the rule to a later fx
    /// (`tests/tla/subagent/SteerQueue.tla` IdleRuleLogged). It allocates
    /// nothing, so a caller that has already let in the message that names
    /// the rule cannot fail here once the registry is loaded. Hold the lock,
    /// as for a load and its save.
    fn setRunningReportRule(self: *V2Children, child_id: []const u8, rule: reports.Rule) !bool {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const current = try self.currentLocked();
        const child = current.findById(child_id) orelse return error.InvalidState;
        if (child.active == null) return false;
        try current.setReportRule(child_id, rule);
        self.changed.broadcast(io_mod.getIo());
        return true;
    }

    pub noinline fn markWorkSettingsUsed(self: *V2Children, child_id: []const u8, work_id: []const u8) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const current = try self.currentLocked();
        const child = current.findById(child_id) orelse return error.InvalidState;
        const active = if (child.active) |*value| value else return error.InvalidState;
        if (!std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        active.settings_used = true;
    }

    /// Closes idle child `child_id` for good: appends `closeLines` under
    /// `work_id` and drops the child from this copy, so neither this process
    /// nor a later open lists it again. Its own log stays on disk. Refused
    /// while the child has unfinished work.
    fn close(self: *V2Children, child_id: []const u8, work_id: []const u8) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const current = try self.currentLocked();
        const index = for (current.children, 0..) |child, i| {
            if (std.mem.eql(u8, child.id, child_id)) break i;
        } else return error.ChildUnavailable;
        if (current.children[index].active != null) return error.ChildBusy;
        // Taken before the lines are written, so a failure changes nothing.
        const kept: []Child = if (current.children.len == 1) &.{} else try self.alloc.alloc(Child, current.children.len - 1);
        errdefer if (kept.len > 0) self.alloc.free(kept);
        {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const lines = try closeLines(arena.allocator(), current.children[index], work_id);
            try self.parent.appendChildLines(&lines);
        }
        var next: usize = 0;
        for (current.children, 0..) |*child, i| {
            if (i == index) {
                child.deinit(self.alloc);
                continue;
            }
            kept[next] = child.*;
            next += 1;
        }
        self.alloc.free(current.children);
        current.children = kept;
        self.changed.broadcast(io_mod.getIo());
    }

    /// The name closed child `child_id` had, from the close in the parent's
    /// log, which writes it as a spawn does. A closed child is gone from the
    /// registry, so a report owed from before its close is named this way.
    /// Null when the log closed no such child or it had no name, as
    /// `foldedClosedName` reads it. `alloc` owns the result.
    fn closedName(self: *V2Children, alloc: Allocator, child_id: []const u8) !?[]u8 {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const children = try self.parent.children(alloc);
        defer session_adapter.freeChildren(alloc, children);
        for (children) |entry| {
            if (std.mem.eql(u8, entry.id, child_id)) return foldedClosedName(alloc, entry);
        }
        return null;
    }

    fn currentLocked(self: *V2Children) !*Registry {
        if (self.registry == null) {
            const children = try self.parent.children(self.alloc);
            defer session_adapter.freeChildren(self.alloc, children);
            var unread: std.ArrayList(Unread) = .empty;
            defer {
                for (unread.items) |child| child.deinit(self.alloc);
                unread.deinit(self.alloc);
            }
            const registry = try registryFromChildren(self.alloc, self.parent.id(), children, &unread);
            self.registry = registry;
            std.mem.swap(std.ArrayList(Unread), &self.unread, &unread);
        }
        return &self.registry.?;
    }

    /// The children the first load left out, once: a later call gives none.
    /// Loads the registry when nothing has yet. `alloc` owns the result;
    /// free it with `freeUnread`.
    fn takeUnread(self: *V2Children, alloc: Allocator) ![]Unread {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        _ = try self.currentLocked();
        const taken = try alloc.alloc(Unread, self.unread.items.len);
        var built: usize = 0;
        errdefer {
            for (taken[0..built]) |child| child.deinit(alloc);
            alloc.free(taken);
        }
        for (self.unread.items) |child| {
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            taken[built] = .{ .id = id, .agent = if (child.agent) |name| try alloc.dupe(u8, name) else null };
            built += 1;
        }
        for (self.unread.items) |child| child.deinit(self.alloc);
        self.unread.clearRetainingCapacity();
        return taken;
    }
};

/// A saved parent session and its children in a temporary home, for the
/// subagent modules' tests. Initialized in place, since `children` points at
/// `parent`.
pub const TestParent = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    parent: *session_adapter.Session,
    children: V2Children,
    model: [10]u8 = "test-model".*,

    pub fn init(self: *TestParent, alloc: Allocator) !void {
        self.* = .{ .alloc = alloc, .tmp = std.testing.tmpDir(.{}), .home = undefined, .store = undefined, .parent = undefined, .children = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.store = try session_adapter.Store.open(alloc, self.home);
        errdefer self.store.deinit(alloc);
        self.parent = try session_adapter.Session.create(alloc, &self.store, self.home, .ask, self.seed(""));
        errdefer self.parent.close();
        try self.parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
        self.children = V2Children.init(alloc, self.parent, self.home);
    }

    pub fn deinit(self: *TestParent) void {
        self.children.deinit();
        self.parent.close();
        self.store.deinit(self.alloc);
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    pub fn seed(self: *TestParent, instructions: []const u8) session_adapter.Seed {
        return .{
            .preferences = .{ .model = &self.model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
            .instructions = instructions,
        };
    }

    pub fn stateStore(self: *TestParent) Store {
        return .{ .children = &self.children, .parent_id = self.parent.id() };
    }

    /// Starts child `child_id` with `history` as its log, as its first work
    /// would. Close it with `close`.
    pub fn openChild(self: *TestParent, child_id: []const u8, history: []const types.HistoryTurn) !*session_adapter.Session {
        try self.parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "test-work", .data = "{\"kind\":\"persistent\"}" } }});
        const child = try session_adapter.Session.openChild(self.alloc, &self.store, self.parent.id(), child_id, self.home, self.seed(""));
        errdefer child.close();
        for (history) |turn| try child.commitTurn(turn, types.ConversationLanguage.default());
        return child;
    }
    pub fn openChildSession(self: *TestParent, child_id: []const u8) !*session_adapter.Session {
        return session_adapter.Session.openChild(self.alloc, &self.store, self.parent.id(), child_id, self.home, self.seed(""));
    }
    pub fn childPrefsForTest(self: *TestParent, child_id: []const u8) !session_codec.DurableSessionPreferences {
        return self.store.childPreferences(std.testing.allocator, child_id);
    }
    pub fn saveChoiceForTest(self: *TestParent, child_id: []const u8, preferences: session_codec.DurableSessionPreferences, choice: session_adapter.ChildChoice) !void {
        const child = try self.openChildSession(child_id);
        defer child.close();
        try child.setPreferencesWithChildChoice(preferences, choice);
    }
    pub fn readChoiceForTest(self: *TestParent, child_id: []const u8) !session_adapter.ChildChoice {
        return self.store.childChoices(child_id);
    }
    pub fn setChildTestErrors(_: *TestParent, choice: ?anyerror, preferences: ?anyerror) void {
        session_adapter.Store.test_choice_error = choice;
        session_adapter.Store.test_preferences_error = preferences;
    }
    pub fn childChoiceReads(_: *TestParent) usize {
        return session_adapter.Store.test_choice_reads;
    }
};

/// fx's data on a `child_spawned` line: who the child is and which request
/// started the work. Every spawn repeats it, since the fold keeps the newest.
/// A name, a tag, an id or the hex digest reads only from a JSON string
/// (`json_decode.Text`), as `foldedName` and `spawnStartedBy` read them: fx
/// checks each before it writes it, so it is always a string there, and an
/// array of numbers makes the line one this fx can't read, as a number would.
/// Free text (`purpose` and the user's words and context) reads from a string
/// or from an array of numbers, since `std.json` writes text that is not
/// UTF-8 that way, and a line fx wrote must read back.
const SpawnData = struct {
    /// A named child's name; null for a one-off.
    agent: ?json_decode.Text = null,
    fingerprint: json_decode.Text,
    /// The agent profile the child started in. fx writes `main` when the
    /// parent named none; older fx wrote null there.
    profile: ?json_decode.Text = null,
    /// Its report rule. This fx writes it on every spawn, which also marks
    /// the work as one whose end owes its parent a report, so a crash that
    /// repair closes as interrupted still reports (`spawnNamesRule`). Older
    /// fx and converted v1 sessions never write it; a name this fx does not
    /// know reads as `final`.
    report: ?json_decode.Text = null,
    /// Who started a work its parent didn't: `user` or `child`. Crash
    /// repair's finish carries no fx data, so its report reads this.
    by: ?json_decode.Text = null,
    /// What the child is for (`Child.purpose`). Older fx never writes it
    /// and skips it. Any text: fx's writer saves one that is not UTF-8 as
    /// an array of numbers, and `savedPurpose` keeps only one fx would write.
    purpose: ?[]const u8 = null,
    /// The work this one continues (`ActiveWork.replaces`). Absent on a
    /// work that continues none, and on every line before continuations.
    replaces: ?json_decode.Text = null,
    /// The admission the work ran under (`ActiveWork`). Absent on a line from
    /// before it was saved; a continuation then has no admission to copy.
    /// A string, so a mode a later fx wrote still parses: `savedAdmission`
    /// converts it and gives none for a mode this fx does not know.
    permission_mode: ?json_decode.Text = null,
    /// The user's words and their context, as the work's admission had them.
    /// Any text, as `purpose` is.
    root_user_intent_context: ?[]const u8 = null,
    root_user_messages: ?[]const []const u8 = null,
    root_user_evidence_complete: ?bool = null,
};

/// A spawn line's data. `rule` is null only for a converted v1 session,
/// whose works owe no report, and then the line is written as before
/// report rules existed. `work` is the work the line opens; its admission
/// and what it continues go on the line, and null writes neither.
fn spawnData(arena: Allocator, agent: ?[]const u8, fingerprint: []const u8, profile: ?[]const u8, rule: ?reports.Rule, by: reports.StartedBy, purpose: ?[]const u8, started: ?started_with_mod.StartedWith, work: ?ActiveWork) ![]const u8 {
    // The members that are older than the admission fields, written as before:
    // a null one is written as null, so the line keeps its bytes.
    const base = try stringifyAlloc(arena, .{
        .agent = agent,
        .fingerprint = fingerprint,
        .profile = profile,
        .report = if (rule) |value| @tagName(value) else null,
        .by = if (by == .parent) null else @tagName(by),
        .purpose = purpose,
    });
    // What the profile set goes in after the rest, only when there is any, so
    // a spawn of a child with none is written as before.
    const block: ?[]const u8 = if (started) |value| block: {
        const text = try started_with_mod.encode(arena, value);
        if (started_with_mod.fits(text)) break :block text;
        debug_trace.logf("subagent", "saved profile left out of a spawn line profile={s} bytes={d} limit={d}", .{ profile orelse "", text.len, started_with_mod.max_bytes });
        break :block null;
    } else null;
    // The session keeps at most `max_child_data_bytes` of a child line's
    // data. The admission goes in only as far as the line still fits: whole,
    // then without its root requests, then not at all. The child starts all
    // the same; only a continuation of this work then runs on less evidence,
    // or not at all (`savedAdmission`).
    var line: []const u8 = undefined;
    for (std.enums.values(AdmissionPart)) |part| {
        line = try withBlock(arena, try withMembers(arena, base, try workMembers(arena, work, part)), block);
        if (line.len <= session_adapter.max_child_data_bytes) {
            if (part != .whole) debug_trace.logf("subagent", "admission cut from a spawn line kept={s} bytes={d} limit={d}", .{ @tagName(part), line.len, session_adapter.max_child_data_bytes });
            return line;
        }
    }
    return line;
}

/// How much of a work's admission a spawn line holds, most first.
const AdmissionPart = enum { whole, without_root_requests, replaces_only };

/// The admission and continuation fields of `work` as a JSON object, as far
/// as `part` says. A field that is null or empty is left off, so a work
/// without them adds nothing. The link to the work it replaces is always
/// kept, since the report fold reads it (`reports.PendingFold`).
fn workMembers(arena: Allocator, work: ?ActiveWork, part: AdmissionPart) ![]const u8 {
    const saved = work orelse return "{}";
    const replaces = nonEmptyText(saved.replaces);
    if (part == .replaces_only) return stringifyOmittingNulls(arena, .{ .replaces = replaces });
    const whole = part == .whole;
    return stringifyOmittingNulls(arena, .{
        .replaces = replaces,
        .permission_mode = @tagName(saved.permission_mode),
        .root_user_intent_context = nonEmptyText(saved.root_user_intent_context),
        .root_user_messages = if (!whole or saved.root_user_messages.len == 0) null else saved.root_user_messages,
        // Requests left out leave the evidence incomplete, as a compacted
        // conversation's is.
        .root_user_evidence_complete = saved.root_user_evidence_complete and (whole or saved.root_user_messages.len == 0),
    });
}

/// `json` with the saved profile block `block` added last, when there is one.
fn withBlock(arena: Allocator, json: []const u8, block: ?[]const u8) ![]const u8 {
    const text = block orelse return json;
    return std.mem.concat(arena, u8, &.{ json[0 .. json.len - 1], ",\"" ++ started_with_mod.key ++ "\":", text, "}" });
}

fn nonEmptyText(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

/// `json` with the members of the JSON object `members` added after its own.
fn withMembers(arena: Allocator, json: []const u8, members: []const u8) ![]const u8 {
    if (std.mem.eql(u8, members, "{}")) return json;
    return std.mem.concat(arena, u8, &.{ json[0 .. json.len - 1], ",", members[1 .. members.len - 1], "}" });
}

fn stringifyOmittingNulls(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    // An allocating writer fails only when it cannot grow.
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// The longest purpose a child keeps, its ellipsis included.
const purpose_max_bytes: usize = 100;
const purpose_ellipsis = "…";

const PurposeCut = struct {
    line: []const u8,
    /// The line was longer and lost its end; an ellipsis follows it.
    cut: bool = false,
};

/// Pure: the part of `text` that says what a child is for: its first line
/// with anything on it, ended at any control character and trimmed. A line
/// longer than `purpose_max_bytes` is cut on a character boundary, with
/// room left for an ellipsis. Text that is not UTF-8 gives nothing.
fn purposeCut(text: []const u8) PurposeCut {
    var start: usize = 0;
    while (start < text.len) {
        var end = start;
        while (end < text.len and !purposeControl(text[end])) end += 1;
        const line = std.mem.trim(u8, text[start..end], " ");
        if (line.len > 0) {
            if (!std.unicode.utf8ValidateSlice(line)) return .{ .line = "" };
            if (line.len <= purpose_max_bytes) return .{ .line = line };
            const cut = text_utils.utf8BackwardBoundary(line, purpose_max_bytes - purpose_ellipsis.len);
            return .{ .line = std.mem.trimEnd(u8, line[0..cut], " "), .cut = true };
        }
        start = end + 1;
    }
    return .{ .line = "" };
}

fn purposeControl(byte: u8) bool {
    return byte < 0x20 or byte == 0x7f;
}

/// Pure: whether `text`, read back from a log, is a purpose fx writes: one
/// that `purposeCut` keeps exactly, so it is one short line of whole
/// characters with no control character. A cut purpose's ellipsis keeps it.
fn savedPurpose(text: []const u8) bool {
    return text.len > 0 and std.mem.eql(u8, purposeCut(text).line, text);
}

/// What a new child is for: the first line of the instructions its parent
/// gave it, or else of its first task (`purposeCut`). Null when neither has
/// one. Caller owns the result.
pub fn purposeOf(alloc: Allocator, instructions: ?[]const u8, task: []const u8) !?[]u8 {
    const given = purposeCut(instructions orelse "");
    const chosen = if (given.line.len > 0) given else purposeCut(task);
    if (chosen.line.len == 0) return null;
    if (!chosen.cut) return try alloc.dupe(u8, chosen.line);
    return try std.mem.concat(alloc, u8, &.{ chosen.line, purpose_ellipsis });
}

test "a purpose is the first line with anything on it, cut on a character boundary" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("Review src/stats.js.", purposeCut("\n  \nReview src/stats.js.  \nThen report.").line);
    try std.testing.expectEqualStrings("Build", purposeCut("Build\tthe fix").line);
    try std.testing.expectEqualStrings("", purposeCut(" \n\r\n").line);
    try std.testing.expectEqualStrings("", purposeCut("bad \xff byte").line);
    const long = text_utils.repeat("é", 60);
    const cut = purposeCut(long);
    try std.testing.expect(cut.cut);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.line));
    try std.testing.expect(cut.line.len <= purpose_max_bytes - purpose_ellipsis.len);

    const from_instructions = (try purposeOf(alloc, "You build the parser fix.\nUse small commits.", "Build it.")).?;
    defer alloc.free(from_instructions);
    try std.testing.expectEqualStrings("You build the parser fix.", from_instructions);
    const from_task = (try purposeOf(alloc, "  ", "Review src/stats.js and report every bug.\nMore.")).?;
    defer alloc.free(from_task);
    try std.testing.expectEqualStrings("Review src/stats.js and report every bug.", from_task);
    const ellipsed = (try purposeOf(alloc, null, text_utils.repeat("x", 150))).?;
    defer alloc.free(ellipsed);
    try std.testing.expectEqualStrings(text_utils.repeat("x", 97) ++ "…", ellipsed);
    try std.testing.expect(try purposeOf(alloc, null, "\n") == null);
}

/// The longest text `fuzzPurpose` reads.
const fuzz_purpose_bytes = 512;

fn fuzzPurpose(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [fuzz_purpose_bytes]u8 = undefined;
    const text = buffer[0..smith.slice(&buffer)];
    const cut = purposeCut(text);
    // One line of whole characters, no longer than its cap, taken from the
    // text as it was.
    try std.testing.expect(cut.line.len <= purpose_max_bytes);
    if (cut.cut) try std.testing.expect(cut.line.len <= purpose_max_bytes - purpose_ellipsis.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.line));
    for (cut.line) |byte| try std.testing.expect(!purposeControl(byte));
    if (cut.line.len > 0) try std.testing.expect(std.mem.find(u8, text, cut.line) != null);
    const owned = try purposeOf(std.testing.allocator, null, text);
    defer if (owned) |value| std.testing.allocator.free(value);
    if (owned) |value| {
        try std.testing.expect(value.len <= purpose_max_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(value));
    } else try std.testing.expectEqual(@as(usize, 0), cut.line.len);
}

test "a purpose stays one short line of whole characters for fuzzed text" {
    try std.testing.fuzz({}, fuzzPurpose, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "Review src/stats.js and report every bug.\nMore.",
            "\n\n   \t\x1b[31mred\x1b[0m",
            text_utils.repeat("é", 70),
            text_utils.repeat("\xf0\x9f\x98\x80", 40),
            "bad \xc3 byte",
        }) ++ @import("fuzz_corpus").subagent_purpose.*),
    });
}

test "every saved input of the subagent_purpose fuzz target starts with the length of bytes that fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_purpose, fuzz_purpose_bytes);
}

/// The most memory that one parse of a child line's data takes, for data the
/// session keeps (`max_child_data_bytes`, N here). A parse holds the
/// scanner's nesting stack, under 500 bytes for N/2 levels; each string it
/// keeps, at its length; and the string it reads, up to N + N/2 + 128 bytes
/// while its list grows. A number array, which `failure` may be, takes the
/// most: its list moves each time it grows by half, and the copies it leaves
/// add up to about 4.5 bytes for each of up to N/2 items, under 9.2 KB in
/// all. Three times N holds each of these, so no decoder's answer depends on
/// how much memory its line takes.
const child_data_parse_bytes = 3 * session_adapter.max_child_data_bytes;

/// The memory that `parseChildData` parses into.
const ChildDataBuffer = [child_data_parse_bytes]u8;

/// How `parseChildData` reads a text field: only from a JSON string
/// (`json_decode.text_only`), or from an array of byte values too.
const TextFrom = enum { string, string_or_bytes };

/// Pure: `bytes`, one saved child line's data, parsed as `Wire` in `buf`,
/// skipping the fields `Wire` does not name. Null for data fx would not
/// write: longer than the session keeps, or not JSON of `Wire`'s shape. Each
/// decoder of a child line's data reads through here, so each refuses the
/// same lines, and data that fits never runs out of `buf`.
fn parseChildData(comptime Wire: type, comptime text: TextFrom, buf: *ChildDataBuffer, bytes: []const u8) ?Wire {
    if (!childDataFits(bytes)) return null;
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const parsed = switch (text) {
        .string => json_decode.text_only.parseFromSliceLeaky(Wire, fba.allocator(), bytes, options),
        .string_or_bytes => json_decode.parseFromSliceLeaky(Wire, fba.allocator(), bytes, options),
    };
    return parsed catch |err| switch (err) {
        error.OutOfMemory => {
            // Data that fits takes less than `child_data_parse_bytes`, so
            // this is a bug in that bound. A test fails at once on it.
            if (builtin.is_test) std.debug.panic("child data of {d} bytes needs more than {d} bytes of parse memory", .{ bytes.len, child_data_parse_bytes });
            debug_trace.logf("subagent", "child data refused bytes={d}: its parse needs more than {d} bytes", .{ bytes.len, child_data_parse_bytes });
            return null;
        },
        else => null,
    };
}

/// Pure: whether `bytes` fit what the session keeps of a child line's data.
/// fx never saves longer data (`max_child_data_bytes`), so longer data in a
/// log is not fx's.
fn childDataFits(bytes: []const u8) bool {
    return bytes.len <= session_adapter.max_child_data_bytes;
}

/// Pure: who started the work a `child_spawned` line's `data` opens. A
/// line without `by`, or one this fx can't read, is the parent's.
pub fn spawnStartedBy(data: ?[]const u8) reports.StartedBy {
    const bytes = data orelse return .parent;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { by: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return .parent;
    return endFactsOf(wire.by, null).started_by;
}

/// Whether a `child_spawned` line's data names a report rule: the work was
/// started by fx that owes reports. Unreadable data names none.
pub fn spawnNamesRule(data: ?[]const u8) bool {
    const bytes = data orelse return false;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { report: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return false;
    return wire.report != null;
}

/// Whether a `child_spawned` line's data says the work it opens replaces
/// `work_id`. Unreadable data replaces nothing. It compares while `buf`
/// holds the parse, since a parsed escaped string lives there.
pub fn spawnReplaces(data: ?[]const u8, work_id: []const u8) bool {
    const bytes = data orelse return false;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { replaces: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return false;
    const replaces = wire.replaces orelse return false;
    return std.mem.eql(u8, replaces, work_id);
}

/// A `child_finished` line's `report` flag: true when its work owes a
/// report, false when the line says it owes none, and null when the line
/// carries no fx data, as a finish the manager's crash repair writes.
pub fn finishOwesFlag(data: ?[]const u8) ?bool {
    const bytes = data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { report: ?bool = null };
    const wire = parseChildData(Wire, .string_or_bytes, &buf, bytes) orelse return false;
    return wire.report orelse false;
}

/// What a work's finish line owes the parent: whether it owes a report, and
/// who started the work and why it ended. The parent's reports
/// (`reports.PendingFold`) and the child loaded from the log
/// (`childFromFolded`) both read it here, so they agree. A finish owes a
/// report when its data says so. One with no fx data, which crash repair
/// writes, owes one when repair closed as interrupted or lost a work whose
/// spawn named a report rule: `started_by` is who started that work, as the
/// spawn says, and null for a spawn that named none. `Repair` always reports.
/// fx writes data on every interrupted or lost finish of a work it ran
/// (`finishLineData`). Only repair, an fx older than that, and the import of
/// a v1 session (`v1ImportLines`), which writes data only for a failure,
/// leave it out there; the import's spawns name no report rule, so its
/// finishes owe nothing.
const FinishOwed = struct {
    owed: bool,
    end: EndFacts,
};

pub fn finishOwed(data: ?[]const u8, outcome: session_adapter.ChildOutcome, started_by: ?reports.StartedBy) FinishOwed {
    const repaired = outcome == .interrupted or outcome == .lost;
    var end = finishEndFacts(data);
    // Repair writes no fx data, so who started the work is read from its
    // spawn, and the report still names the user's turn.
    if (data == null) if (started_by) |by| {
        end.started_by = by;
    };
    return .{ .owed = finishOwesFlag(data) orelse (started_by != null and repaired), .end = end };
}

/// fx's data on a `child_finished` line. Older fx skips `report`, and a
/// line without it owes nothing, so an upgrade wakes no parent. `by` names
/// who started a work the parent didn't, and `cause` why it was cancelled
/// or that the user closed a completed work; a line that owes no report has
/// neither.
/// `by` and `cause` read only from a JSON string, as `finishEndFacts` reads
/// them; `failure` is any text, as `SpawnData.purpose` is.
const FinishData = struct {
    failure: ?[]const u8 = null,
    report: ?bool = null,
    by: ?json_decode.Text = null,
    cause: ?json_decode.Text = null,
    /// `EndFacts.unrun_messages`. Older fx ignores it.
    unrun: ?usize = null,
    /// `EndFacts.recovered_from_retry`. Older fx ignores it.
    recovered: ?bool = null,
    /// The child is closed for good (`closeLines`). Older fx ignores it.
    closed: ?bool = null,
    /// The report rule the work ended under, when a message changed it while
    /// the work ran, so its spawn line holds another (`planLines`). Older fx
    /// ignores it and reads the spawn's rule.
    rule: ?json_decode.Text = null,
};

/// Pure: whether folded child `entry`'s newest line closed it for good.
/// Data this fx can't read closes nothing.
pub fn foldedClosed(entry: session_adapter.Child) bool {
    if (entry.open) return false;
    const bytes = entry.finish_data orelse return false;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { closed: ?bool = null };
    const wire = parseChildData(Wire, .string_or_bytes, &buf, bytes) orelse return false;
    return wire.closed orelse false;
}

/// Pure: the name folded child `entry` goes by, from its newest spawn's
/// data, or null for a one-off, a name that is not an agent name, or data
/// this fx can't read. The name is copied into `arena`.
pub fn foldedName(arena: Allocator, entry: session_adapter.Child) Allocator.Error!?[]const u8 {
    const bytes = entry.spawn_data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { agent: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return null;
    const name = wire.agent orelse return null;
    return if (domain.validAgentName(name)) try arena.dupe(u8, name) else null;
}

/// Pure: the name folded child `entry` had when its newest line closed it
/// for good, read as `foldedClosed` and `foldedName` read them, or null when
/// that line closed nothing. `alloc` owns the result.
fn foldedClosedName(alloc: Allocator, entry: session_adapter.Child) Allocator.Error!?[]u8 {
    if (!foldedClosed(entry)) return null;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const name = (try foldedName(scratch.allocator(), entry)) orelse return null;
    return try alloc.dupe(u8, name);
}

test "a folded child's name is its spawn's agent, when it is an agent name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w"), .open = false, .outcome = .ok, .spawn_data = null, .finish_data = null, .seq = 1 };
    try std.testing.expectEqual(@as(?[]const u8, null), try foldedName(arena, entry));
    entry.spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"ab\"}");
    try std.testing.expectEqualStrings("reviewer", (try foldedName(arena, entry)).?);
    // A one-off, a name fx never gives, and data it can't read have none.
    // "reviewer" as an array of numbers is not text either.
    for ([_][]const u8{ "{\"fingerprint\":\"ab\"}", "{\"agent\":\"Bad Name\"}", "{\"agent\":\"a\\u001b[31m\"}", "not json", "{\"agent\":7}", "{\"agent\":[114,101,118,105,101,119,101,114]}" }) |data| {
        entry.spawn_data = @constCast(data);
        try std.testing.expectEqual(@as(?[]const u8, null), try foldedName(arena, entry));
    }
}

test "foldedName returns OutOfMemory when its copy of the name runs out, and null on malformed JSON" {
    const alloc = testing_allocator.no_resize;
    const entry: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = @constCast("w"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"ab\"}"),
        .finish_data = null,
        .seq = 1,
    };

    var fail_index: usize = 0;
    var saw_oom = false;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var arena_state = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena_state.deinit();
        const res: anyerror!?[]const u8 = foldedName(arena_state.allocator(), entry);
        if (res) |maybe_name| {
            if (maybe_name) |name| {
                try std.testing.expectEqualStrings("reviewer", name);
                break;
            }
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);

    var ok_arena = std.heap.ArenaAllocator.init(alloc);
    defer ok_arena.deinit();
    var bad_entry = entry;
    bad_entry.spawn_data = @constCast("not json");
    const bad_res: anyerror!?[]const u8 = foldedName(ok_arena.allocator(), bad_entry);
    try std.testing.expectEqual(@as(?[]const u8, null), try bad_res);
}

/// Pure: the batch that closes idle child `child` for good in its parent's
/// log, under work id `work_id`. Its spawn reads as an ordinary one, with
/// no report rule, so it starts no report and an older fx lists the child
/// idle; its finish says it closed. The lines borrow `child` and `arena`.
fn closeLines(arena: Allocator, child: Child, work_id: []const u8) ![2]session_adapter.ChildLine {
    const fingerprint = try arena.dupe(u8, &std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower));
    return .{
        .{ .spawned = .{
            .child = child.id,
            .work_id = work_id,
            .data = try spawnData(arena, child.agentName(), fingerprint, child.profile, null, .parent, null, child.started_with, null),
        } },
        .{ .finished = .{ .child = child.id, .work_id = work_id, .outcome = .ok, .data = "{\"closed\":true}" } },
    };
}

/// Pure: the facts a finish line's `by` and `cause` name. A value this fx
/// doesn't know reads as the default.
fn textOf(value: ?json_decode.Text) ?[]const u8 {
    return if (value) |text| text.text else null;
}

fn endFactsOf(by: ?[]const u8, cause: ?[]const u8) EndFacts {
    return .{
        .started_by = if (by) |name| std.meta.stringToEnum(reports.StartedBy, name) orelse .parent else .parent,
        .cause = if (cause) |name| std.meta.stringToEnum(Cause, name) else null,
    };
}

/// Pure: who started the work a `child_finished` line's `data` ends, and
/// why it was cancelled, or that the user closed a completed work.
fn finishEndFacts(data: ?[]const u8) EndFacts {
    const bytes = data orelse return .{};
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { by: ?[]const u8 = null, cause: ?[]const u8 = null, unrun: ?usize = null, recovered: ?bool = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return .{};
    var end = endFactsOf(wire.by, wire.cause);
    end.unrun_messages = wire.unrun;
    end.recovered_from_retry = wire.recovered orelse false;
    return end;
}

/// Pure: the failure a `child_finished` line's `data` saved for its work,
/// so a report posted after a restart says why the work failed, as the one
/// posted when it ended does. Null for none, or for data this fx can't read.
/// The failure is any text. A fork's copy keeps the failure it reads.
pub fn finishFailure(data: ?[]const u8) ?types.ModelFailureDiagnostic {
    const bytes = data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { failure: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string_or_bytes, &buf, bytes) orelse return null;
    return types.ModelFailureDiagnostic.init(wire.failure orelse return null);
}

/// Pure: the report rule a `child_finished` line's `data` says its work
/// ended under, or null for none, a name this fx does not know, or data it
/// can't read; the spawn's rule holds then.
fn finishRule(data: ?[]const u8) ?reports.Rule {
    const bytes = data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { rule: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return null;
    return std.meta.stringToEnum(reports.Rule, wire.rule orelse return null);
}

/// Pure: whether a fork can take a copy of folded child `entry` (D97):
/// every child but one closed for good, or one whose newest work was lost,
/// which had no log there to copy (D33).
pub fn copyableAtFork(entry: session_adapter.Child) bool {
    if (!entry.open and entry.outcome == .lost) return false;
    return !foldedClosed(entry);
}

/// Pure: how a fork registers its copy of folded child `entry` (D97): one
/// finished work item under its newest work id and spawn data. Work still
/// open at the fork point reads as cancelled, as the copy's log ends it.
/// The data says the copy owes no report, so the fork never wakes for work
/// its source ran, even for an interrupted work, which a finish without fx
/// data would owe (`reports.PendingFold`). For work that finished, it keeps
/// the report rule the source's finish names, which is newer than the
/// spawn's; open work keeps its spawn's. Borrows `entry`;
/// the finish data is in `arena`.
pub fn forkCopy(arena: Allocator, entry: session_adapter.Child) !session_adapter.Session.ChildCopy {
    const outcome: session_adapter.ChildOutcome = if (entry.open) .cancelled else entry.outcome orelse .cancelled;
    // The failure the source's reports read, through their one reader of it,
    // so the copy keeps what they show.
    const read: ?types.ModelFailureDiagnostic = if (outcome == .failed) finishFailure(entry.finish_data) else null;
    const failure: ?[]const u8 = if (read) |*diagnostic| try arena.dupe(u8, diagnostic.view()) else null;
    var data: std.Io.Writer.Allocating = .init(arena);
    // Open work's finish data is the finish of the work before it, which
    // fold keeps, so its rule is older than the open work's spawn.
    const finished_rule: ?reports.Rule = if (entry.open) null else finishRule(entry.finish_data);
    const rule: ?json_decode.Text = if (finished_rule) |value| .{ .text = @tagName(value) } else null;
    // An allocating writer fails only when it cannot grow.
    std.json.Stringify.value(FinishData{ .failure = failure, .report = false, .rule = rule }, .{ .emit_null_optional_fields = false }, &data.writer) catch return error.OutOfMemory;
    return .{
        .id = entry.id,
        .work_id = entry.work_id,
        .outcome = outcome,
        .spawn_data = entry.spawn_data,
        .finish_data = data.written(),
    };
}

/// The data of a finish line that ended as `outcome`, as `finishData` gives
/// it. A finish with no data that ended interrupted or lost reads as crash
/// repair's, which owes the report (`finishOwed`), so such a finish that
/// owes nothing says so.
fn finishLineData(arena: Allocator, outcome: session_adapter.ChildOutcome, failure: ?[]const u8, report_owed: bool, end: EndFacts, rule: ?reports.Rule) Allocator.Error!?[]const u8 {
    if (try finishData(arena, failure, report_owed, end, rule)) |data| return data;
    if (outcome != .interrupted and outcome != .lost) return null;
    return try arena.dupe(u8, "{\"report\":false}");
}

/// The data for a finish with `failure`, `report_owed`, and the report
/// `rule` its work ended under when its spawn line holds another, or null
/// when it has none of them, so a finish that owes nothing is written as
/// before.
fn finishData(arena: Allocator, failure: ?[]const u8, report_owed: bool, end: EndFacts, rule: ?reports.Rule) Allocator.Error!?[]const u8 {
    if (failure == null and !report_owed and rule == null) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    // An allocating writer fails only when it cannot grow.
    std.json.Stringify.value(
        FinishData{
            .failure = failure,
            .report = if (report_owed) true else null,
            .by = if (report_owed and end.started_by != .parent) .{ .text = @tagName(end.started_by) } else null,
            .cause = if (!report_owed) null else if (end.cause) |cause| .{ .text = @tagName(cause) } else null,
            .unrun = if (report_owed) end.unrun_messages else null,
            .recovered = if (report_owed and end.recovered_from_retry) true else null,
            .rule = if (rule) |value| .{ .text = @tagName(value) } else null,
        },
        .{ .emit_null_optional_fields = false },
        &out.writer,
    ) catch return error.OutOfMemory;
    return out.written();
}

test "a finish whose work never began saves its failure and how many messages never ran, for a report after a restart" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end: EndFacts = .{ .unrun_messages = 2 };
    const data = (try finishData(arena, "start_failed: ReceiverRestarting", true, end, null)).?;
    try std.testing.expectEqual(end, finishEndFacts(data));
    try std.testing.expectEqualStrings("start_failed: ReceiverRestarting", finishFailure(data).?.view());
    // A continuation carries none, and says so.
    try std.testing.expectEqual(@as(?usize, 0), finishEndFacts((try finishData(arena, null, true, .{ .unrun_messages = 0 }, null)).?).unrun_messages);
    // A finish that owes no report saves no count; an older fx's line has
    // none, and a line with no failure gives none.
    try std.testing.expectEqual(@as(?usize, null), finishEndFacts((try finishData(arena, "boom", false, end, null)).?).unrun_messages);
    try std.testing.expectEqual(@as(?usize, null), finishEndFacts("{\"report\":true}").unrun_messages);
    try std.testing.expect(finishFailure("{\"report\":true}") == null);
    try std.testing.expect(finishFailure(null) == null);
    // The longest failure fx saves, all of it escaped, still reads back.
    const longest: [types.ModelFailureDiagnostic.max_bytes]u8 = @splat(0x01);
    const escaped = (try finishData(arena, &longest, true, .{}, null)).?;
    try std.testing.expectEqual(longest.len, finishFailure(escaped).?.view().len);
}

test "childFromFolded rejects failure on non-failed outcome and masks failure on failed outcome" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const fingerprint: [64]u8 = @splat('0');
    const work: ActiveWork = .{ .id = @constCast("w1"), .message = @constCast(""), .created_at_ms = 0 };
    const spawn = try spawnData(arena_state.allocator(), "worker", &fingerprint, null, .final, .parent, null, null, work);
    var entry: session_adapter.Child = .{
        .id = @constCast("c1"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(spawn),
        .finish_data = @constCast("{\"failure\":\"stale boom\",\"report\":false}"),
        .seq = 1,
    };
    try std.testing.expectError(error.InvalidState, childFromFolded(std.testing.allocator, entry));
    entry.outcome = .failed;
    entry.finish_data = @constCast("{\"failure\":\"HTTP 401 Bearer sk-proj-SyntheticFixtureSecret9876543210abcdef\",\"report\":true}");
    var child = try childFromFolded(std.testing.allocator, entry);
    defer child.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Outcome, .failed), child.last_outcome);
    const loaded = child.last_failure.?.view();
    try std.testing.expect(std.mem.find(u8, loaded, "HTTP 401") != null);
    try std.testing.expect(std.mem.find(u8, loaded, "SyntheticFixture") == null);
}

test "finishData persists recovered_from_retry only when a report is owed and defaults false on old records" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const owed = (try finishData(arena, null, true, .{ .recovered_from_retry = true }, null)).?;
    try std.testing.expect(std.mem.find(u8, owed, "\"recovered\":true") != null);
    try std.testing.expect(finishEndFacts(owed).recovered_from_retry);
    try std.testing.expect(try finishData(arena, null, false, .{ .recovered_from_retry = true }, null) == null);
    try std.testing.expect(!finishEndFacts("{\"report\":true}").recovered_from_retry);
    try std.testing.expect(!finishEndFacts("{\"report\":true,\"recovered\":\"yes\"}").recovered_from_retry);
}

/// The most bytes of a child line's data that the session keeps, so the most
/// that a decoder of saved child bytes reads.
const fuzz_child_data_bytes = session_adapter.max_child_data_bytes;

/// Every decoder of a child line's saved data in this file, on fuzzed input:
/// first on raw bytes (`fuzzChildBytes`), then on facts fx writes
/// (`fuzzChildFacts`). A new decoder of saved child bytes belongs in both
/// (RULES H8).
fn fuzzChildData(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try fuzzChildBytes(arena_state.allocator(), smith);
    try fuzzChildFacts(arena_state.allocator(), smith);
}

/// Each decoder on fuzzed bytes: a `child_finished` line's data, then a
/// `child_spawned` line's, a work id, and how the folded child stands. Each
/// reads without a crash or a leak, and what it reads, fx writes back so
/// that it reads the same.
fn fuzzChildBytes(arena: Allocator, smith: *std.testing.Smith) !void {
    var finish_buffer: [fuzz_child_data_bytes]u8 = undefined;
    const finish = finish_buffer[0..smith.slice(&finish_buffer)];
    var spawn_buffer: [fuzz_child_data_bytes]u8 = undefined;
    const spawn = spawn_buffer[0..smith.slice(&spawn_buffer)];
    var work_id_buffer: [64]u8 = undefined;
    const work_id = work_id_buffer[0..smith.slice(&work_id_buffer)];
    const open = smith.value(bool);
    const outcomes = std.enums.values(session_adapter.ChildOutcome);
    const outcome_index = smith.index(outcomes.len + 1);

    // A finish line's data, saved again as fx saves it for a report that is
    // still owed, or for one that is not, reads the same.
    const end = finishEndFacts(finish);
    const failure = finishFailure(finish);
    const failure_text: ?[]const u8 = if (failure) |*read| read.view() else null;
    const owed = (try finishData(arena, failure_text, true, end, null)).?;
    try std.testing.expectEqual(end, finishEndFacts(owed));
    try std.testing.expectEqual(@as(?bool, true), finishOwesFlag(owed));
    if (failure_text) |text| {
        try std.testing.expect(text.len <= types.ModelFailureDiagnostic.max_bytes);
        try std.testing.expectEqualStrings(text, finishFailure(owed).?.view());
        const not_owed = (try finishData(arena, text, false, end, null)).?;
        try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(not_owed));
        try std.testing.expectEqual(EndFacts{}, finishEndFacts(not_owed));
        try std.testing.expectEqualStrings(text, finishFailure(not_owed).?.view());
    } else try std.testing.expect(finishFailure(owed) == null);
    // The rule a finish names, saved again on a finish whose work ended under
    // it, reads the same and changes nothing else the line says.
    const rule = finishRule(finish);
    const with_rule = (try finishData(arena, failure_text, true, end, rule)).?;
    try std.testing.expectEqual(rule, finishRule(with_rule));
    try std.testing.expectEqual(end, finishEndFacts(with_rule));
    try std.testing.expectEqual(@as(?bool, true), finishOwesFlag(with_rule));

    // A spawn line's data, written again as fx writes a spawn, reads the same.
    const entry: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = work_id,
        .open = open,
        .outcome = if (outcome_index < outcomes.len) outcomes[outcome_index] else null,
        .spawn_data = if (spawn.len > 0) spawn else null,
        .finish_data = if (finish.len > 0) finish else null,
        .seq = 1,
    };
    const started_by = spawnStartedBy(entry.spawn_data);
    const names_rule = spawnNamesRule(entry.spawn_data);
    // fx never writes an empty work id, nor a spawn that replaces one.
    const replaces = work_id.len > 0 and spawnReplaces(entry.spawn_data, work_id);
    const name = try foldedName(arena, entry);
    if (name) |text| try std.testing.expect(domain.validAgentName(text));
    const work: ActiveWork = .{ .id = @constCast("w"), .message = @constCast(""), .created_at_ms = 0, .replaces = if (replaces) work_id else null };
    const fingerprint: [64]u8 = @splat('0');
    var respawned = entry;
    respawned.spawn_data = @constCast(try spawnData(arena, name, &fingerprint, null, if (names_rule) .final else null, started_by, null, null, work));
    try std.testing.expectEqual(started_by, spawnStartedBy(respawned.spawn_data));
    try std.testing.expectEqual(names_rule, spawnNamesRule(respawned.spawn_data));
    try std.testing.expectEqual(replaces, work_id.len > 0 and spawnReplaces(respawned.spawn_data, work_id));
    const name_again = try foldedName(arena, respawned);
    try std.testing.expectEqual(name == null, name_again == null);
    if (name) |text| try std.testing.expectEqualStrings(text, name_again.?);

    // The folded child: one closed for good keeps the name it goes by, and a
    // fork never copies it. A fork's copy owes no report, is never closed for
    // good, and keeps the failure that the source's reports read; and the
    // child it loads as reads each fact of its finish line as that fact's
    // decoder reads it.
    const closed = foldedClosed(entry);
    const closed_name = try foldedClosedName(std.testing.allocator, entry);
    defer if (closed_name) |text| std.testing.allocator.free(text);
    try expectSameName(if (closed) name else null, closed_name);
    if (closed) try std.testing.expect(!copyableAtFork(entry)) else _ = copyableAtFork(entry);
    const copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(copy.finish_data));
    // An open work's finish data is the work before's, so its rule is stale.
    try std.testing.expectEqual(if (open) null else finishRule(entry.finish_data), finishRule(copy.finish_data));
    const copied: session_adapter.Child = .{
        .id = @constCast(copy.id),
        .work_id = @constCast(copy.work_id),
        .open = false,
        .outcome = copy.outcome,
        .spawn_data = if (copy.spawn_data) |data| @constCast(data) else null,
        .finish_data = if (copy.finish_data) |data| @constCast(data) else null,
        .seq = entry.seq,
    };
    try std.testing.expect(!foldedClosed(copied));
    if (copy.outcome == .failed) {
        const source_failure = finishFailure(entry.finish_data);
        const copy_failure = finishFailure(copy.finish_data);
        try std.testing.expectEqual(source_failure == null, copy_failure == null);
        if (source_failure) |*read| try std.testing.expectEqualStrings(read.view(), copy_failure.?.view());
    }
    if (childFromFolded(std.testing.allocator, entry)) |loaded| {
        var child = loaded;
        defer child.deinit(std.testing.allocator);
        // The child owes what its parent's reports fold the same lines to.
        var fold: reports.PendingFold = .{};
        defer fold.deinit(arena);
        try fold.step(arena, .{ .spawned = .{ .child = entry.id, .work_id = entry.work_id, .data = entry.spawn_data } });
        try fold.step(arena, .{ .finished = .{ .child = entry.id, .work_id = entry.work_id, .outcome = entry.outcome.?, .data = entry.finish_data } });
        try std.testing.expectEqual(fold.pending.items.len == 1, child.last_report_owed);
        try std.testing.expectEqual(if (child.last_report_owed) fold.pending.items[0].end else EndFacts{}, child.last_end);
        try expectSameFailure(failure_text, child.last_failure);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

/// Each decoder on facts from fuzzed values, as fx's own writers write them
/// (`spawnData`, `finishData`, `closeLines`): each reads back exactly the
/// facts fx wrote. The round trip in `fuzzChildBytes` can't see a decoder
/// that drops a fact or always gives one answer, since fx then writes that
/// answer back.
fn fuzzChildFacts(arena: Allocator, smith: *std.testing.Smith) !void {
    // fx gives a child an agent name, or none for a one-off.
    var name_buffer: [domain.max_agent_name_bytes]u8 = undefined;
    const name_bytes = name_buffer[0..smith.slice(&name_buffer)];
    const name: ?[]u8 = if (domain.validAgentName(name_bytes)) name_bytes else null;
    const rules = std.enums.values(reports.Rule);
    const rule_index = smith.index(rules.len + 1);
    const rule: ?reports.Rule = if (rule_index < rules.len) rules[rule_index] else null;
    const starters = std.enums.values(reports.StartedBy);
    const started_by = starters[smith.index(starters.len)];
    // A work id is text, and fx never writes an empty one.
    var replaces_buffer: [64]u8 = undefined;
    const replaces_bytes = replaces_buffer[0..smith.slice(&replaces_buffer)];
    const replaces: ?[]u8 = if (replaces_bytes.len > 0 and std.unicode.utf8ValidateSlice(replaces_bytes)) replaces_bytes else null;
    const causes = std.enums.values(Cause);
    const cause_index = smith.index(causes.len + 1);
    const unrun: ?usize = if (smith.value(bool)) smith.value(usize) else null;
    const recovered_from_retry = smith.value(bool);
    const end: EndFacts = .{ .started_by = started_by, .cause = if (cause_index < causes.len) causes[cause_index] else null, .unrun_messages = unrun, .recovered_from_retry = recovered_from_retry };
    var failure_buffer: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const failure_bytes = failure_buffer[0..smith.slice(&failure_buffer)];
    const owed = smith.value(bool);
    const open = smith.value(bool);
    const outcomes = std.enums.values(session_adapter.ChildOutcome);
    const outcome_index = smith.index(outcomes.len + 1);
    const outcome: ?session_adapter.ChildOutcome = if (outcome_index < outcomes.len) outcomes[outcome_index] else null;
    // fx saves a failure only for a work that failed.
    const failure_diag: ?types.ModelFailureDiagnostic = if (outcome == .failed and failure_bytes.len > 0) types.ModelFailureDiagnostic.init(failure_bytes) else null;
    const failure: ?[]const u8 = if (failure_diag) |*diag| diag.view() else null;
    // The rule a message set while the work ran, which its finish names. On
    // open work it is the finish of the work before, which fold keeps.
    const finish_rule_index = smith.index(rules.len + 1);
    const finish_rule: ?reports.Rule = if (finish_rule_index < rules.len) rules[finish_rule_index] else null;

    // The child's spawn and finish, as fx writes them.
    const fingerprint: [64]u8 = @splat('0');
    const work: ActiveWork = .{ .id = @constCast("w"), .message = @constCast(""), .created_at_ms = 0, .replaces = replaces };
    const spawn = try spawnData(arena, name, &fingerprint, null, rule, started_by, null, null, work);
    const finish = if (outcome) |ended| try finishLineData(arena, ended, failure, owed, end, finish_rule) else try finishData(arena, failure, owed, end, finish_rule);
    const entry: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = @constCast("w"),
        .open = open,
        .outcome = outcome,
        .spawn_data = @constCast(spawn),
        .finish_data = if (finish) |data| @constCast(data) else null,
        .seq = 1,
    };
    try std.testing.expectEqual(started_by, spawnStartedBy(entry.spawn_data));
    try std.testing.expectEqual(rule != null, spawnNamesRule(entry.spawn_data));
    if (replaces) |id| try std.testing.expect(spawnReplaces(entry.spawn_data, id));
    try std.testing.expect(!spawnReplaces(entry.spawn_data, try std.mem.concat(arena, u8, &.{ replaces orelse "", "x" })));
    try expectSameName(name, try foldedName(arena, entry));
    try std.testing.expectEqual(@as(?bool, if (finish == null) null else owed), finishOwesFlag(entry.finish_data));
    try std.testing.expectEqual(if (owed) end else EndFacts{}, finishEndFacts(entry.finish_data));
    try expectSameFailure(failure, finishFailure(entry.finish_data));
    try std.testing.expectEqual(finish_rule, finishRule(entry.finish_data));
    try std.testing.expect(!foldedClosed(entry));
    try std.testing.expect((try foldedClosedName(arena, entry)) == null);
    try std.testing.expectEqual(open or outcome != .lost, copyableAtFork(entry));
    const copy = try forkCopy(arena, entry);
    const copy_outcome: session_adapter.ChildOutcome = if (open) .cancelled else outcome orelse .cancelled;
    try std.testing.expectEqual(copy_outcome, copy.outcome);
    try expectSameFailure(if (copy_outcome == .failed) failure else null, finishFailure(copy.finish_data));
    // Open work runs under its spawn's rule, so its copy names none.
    try std.testing.expectEqual(if (open) null else finish_rule, finishRule(copy.finish_data));
    if (childFromFolded(std.testing.allocator, entry)) |loaded| {
        var child = loaded;
        defer child.deinit(std.testing.allocator);
        try std.testing.expect(!open and outcome != null);
        try std.testing.expectEqual(owed, child.last_report_owed);
        try std.testing.expectEqual(if (owed) end else EndFacts{}, child.last_end);
        try expectSameFailure(failure, child.last_failure);
        try std.testing.expectEqual(finish_rule orelse rule orelse .final, child.report_rule);
        try expectSameName(name, child.agentName());
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        // A fold loads only a child whose newest work finished.
        error.InvalidState => try std.testing.expect(open or outcome == null),
    }

    // The same work as crash repair closes it: interrupted or lost, with no
    // fx data. It owes the report when its spawn named a rule, and who
    // started it comes from that spawn.
    if (outcome == .interrupted or outcome == .lost) {
        var repaired = entry;
        repaired.open = false;
        repaired.finish_data = null;
        var child = try childFromFolded(std.testing.allocator, repaired);
        defer child.deinit(std.testing.allocator);
        try std.testing.expectEqual(rule != null, child.last_report_owed);
        try std.testing.expectEqual(if (rule != null) EndFacts{ .started_by = started_by } else EndFacts{}, child.last_end);
    }

    // The same child closed for good, as fx closes it.
    const kind: Kind = if (name) |text| .{ .persistent = .{ .agent = text, .instructions = &.{} } } else .one_off;
    const lines = try closeLines(arena, .{ .id = @constCast("c"), .kind = kind, .phase = .idle }, "w2");
    const closed: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = @constCast("w2"),
        .open = false,
        .outcome = lines[1].finished.outcome,
        .spawn_data = @constCast(lines[0].spawned.data.?),
        .finish_data = @constCast(lines[1].finished.data.?),
        .seq = 2,
    };
    try std.testing.expect(foldedClosed(closed));
    try std.testing.expect(!copyableAtFork(closed));
    try expectSameName(name, try foldedClosedName(arena, closed));
    try expectSameName(name, try foldedName(arena, closed));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy(closed.spawn_data));
    try std.testing.expect(!spawnNamesRule(closed.spawn_data));
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(closed.finish_data));
}

/// Fails unless `found` is the agent name `expected`, or both are none.
fn expectSameName(expected: ?[]const u8, found: ?[]const u8) !void {
    try std.testing.expectEqual(expected == null, found == null);
    if (expected) |text| try std.testing.expectEqualStrings(text, found.?);
}

/// Fails unless `found` is the failure `expected`, or both are none. A
/// failure is any text, so a mismatch prints it escaped (RULES S8).
fn expectSameFailure(expected: ?[]const u8, found: ?types.ModelFailureDiagnostic) !void {
    try std.testing.expectEqual(expected == null, found == null);
    if (expected) |text| try @import("fuzz_seed").expectEqualEscaped(text, found.?.view());
}

/// A spawn line as fx writes it for a named child that owes final reports,
/// started by the user, continuing work `w1` under a mode it ran in.
const fuzz_spawn_line = "{\"agent\":\"reviewer\",\"fingerprint\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"profile\":\"main\",\"report\":\"final\",\"by\":\"user\",\"purpose\":\"Review the diff\",\"replaces\":\"w1\",\"permission_mode\":\"auto\"}";

test "every saved child line's data reads without a crash on fuzzed bytes, and what each decoder reads fx writes back the same" {
    try std.testing.fuzz({}, fuzzChildData, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"failure\":\"start_failed: ReceiverRestarting\",\"report\":true,\"unrun\":2}",
            "{\"report\":true,\"by\":\"user\",\"cause\":\"user_stop\"}",
            "{\"report\":true,\"by\":\"child\",\"cause\":\"fx_quit\",\"unrun\":0}",
            "{\"report\":true,\"recovered\":true}",
            "{\"report\":true,\"recovered\":\"yes\"}",
            "{\"failure\":\"model refused\",\"report\":false}",
            "{\"closed\":true}",
            "{\"by\":[\"user\"],\"cause\":7,\"unrun\":-1}",
            "{\"failure\":\"\\u0000\\n\\\"\",\"unrun\":18446744073709551616}",
            "not json",
        }) ++ @import("fuzz_seed").slicesThen(.{
            "{\"failure\":\"boom\",\"report\":true}",
            "{\"closed\":true}",
            "",
        }, &.{
            &.{ .{ .bytes = fuzz_spawn_line }, .{ .bytes = "w1" }, @import("fuzz_seed").value(bool, false), variantRead(session_adapter.ChildOutcome, .failed) },
            &.{ .{ .bytes = fuzz_spawn_line }, .{ .bytes = "w2" }, @import("fuzz_seed").value(bool, true), variantRead(session_adapter.ChildOutcome, null) },
            &.{ .{ .bytes = "{\"agent\":\"Bad Name\",\"fingerprint\":\"ab\",\"by\":7}" }, .{ .bytes = "" }, @import("fuzz_seed").value(bool, false), variantRead(session_adapter.ChildOutcome, .lost) },
        }) ++ fuzz_child_fact_seeds ++ @import("fuzz_corpus").subagent_child_data.*),
    });
}

/// Inputs with no raw bytes whose facts (`fuzzChildFacts`) are not the least
/// values, so the replay checks each decoder on a fact other than its
/// default: a named child whose failed work, started by its own child,
/// replaces another and owes a report every turn; a one-off that owes none
/// and names no report rule; and a lost work that continues one whose id
/// JSON escapes.
const fuzz_child_fact_seeds = seeds: {
    const seed = @import("fuzz_seed");
    const no_bytes = [_]seed.Read{ .{ .bytes = "" }, .{ .bytes = "" }, .{ .bytes = "" }, seed.value(bool, false), variantRead(session_adapter.ChildOutcome, .ok) };
    break :seeds [_][]const u8{
        seed.encode(&(no_bytes ++ [_]seed.Read{ .{ .bytes = "reviewer" }, variantRead(reports.Rule, .every_turn), variantRead(reports.StartedBy, .child), .{ .bytes = "w1" }, variantRead(Cause, .fx_quit), seed.value(bool, true), seed.value(usize, 3), seed.value(bool, false), .{ .bytes = "boom" }, seed.value(bool, true), seed.value(bool, false), variantRead(session_adapter.ChildOutcome, .failed) })),
        seed.encode(&(no_bytes ++ [_]seed.Read{ .{ .bytes = "" }, variantRead(reports.Rule, null), variantRead(reports.StartedBy, .user), .{ .bytes = "" }, variantRead(Cause, null), seed.value(bool, false), seed.value(bool, true), .{ .bytes = "" }, seed.value(bool, false), seed.value(bool, false), variantRead(session_adapter.ChildOutcome, .ok) })),
        seed.encode(&(no_bytes ++ [_]seed.Read{ .{ .bytes = "" }, variantRead(reports.Rule, .final), variantRead(reports.StartedBy, .parent), .{ .bytes = "\x1d" }, variantRead(Cause, .user_close), seed.value(bool, true), seed.value(usize, 0), seed.value(bool, true), .{ .bytes = "" }, seed.value(bool, true), seed.value(bool, false), variantRead(session_adapter.ChildOutcome, .lost) })),
    };
};

/// The read that makes `smith.index` pick `value` out of `E`'s values, as
/// the fuzz targets here pick an enum, or, for null, the one just past them
/// that an optional pick reads as none. A new order of `E` keeps each seed's
/// pick.
fn variantRead(comptime E: type, comptime value: ?E) @import("fuzz_seed").Read {
    const values = comptime std.enums.values(E);
    const picked = value orelse return .{ .int = values.len };
    return .{ .int = comptime std.mem.findScalar(E, values, picked).? };
}

test "variantRead picks each value of the fuzzed enums, and none past them" {
    const fuzz_seed = @import("fuzz_seed");
    inline for (.{ session_adapter.ChildOutcome, reports.Rule, reports.StartedBy, Cause }) |E| {
        const values = comptime std.enums.values(E);
        inline for (values) |value| {
            var smith: std.testing.Smith = .{ .in = comptime fuzz_seed.encode(&.{variantRead(E, value)}) };
            try std.testing.expectEqual(value, values[smith.index(values.len + 1)]);
        }
        var none: std.testing.Smith = .{ .in = comptime fuzz_seed.encode(&.{variantRead(E, null)}) };
        try std.testing.expectEqual(values.len, none.index(values.len + 1));
    }
}

test "every saved input of the subagent_child_data fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_child_data, fuzz_child_data_bytes);
}

test "every fact seed of the subagent_child_data fuzz target is read to its last byte" {
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzChildData, &fuzz_child_fact_seeds);
}

/// What `padChildData` puts first in a child line's data.
const Pad = enum {
    /// An unknown key that starts with an escaped line feed, so the parse
    /// copies all of it.
    escaped_key,
    /// An unknown field of nested arrays.
    nesting,
};

/// `data`, a JSON object, with an unknown field put first that makes it
/// exactly `len` bytes long.
fn padChildData(arena: Allocator, data: []const u8, pad: Pad, len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    switch (pad) {
        .escaped_key => {
            const key_bytes = len - data.len - "\"\\n\":0,".len;
            try out.appendSlice(arena, "\"\\n");
            try out.appendNTimes(arena, 'a', key_bytes);
            try out.appendSlice(arena, "\":0,");
        },
        .nesting => {
            const room = len - data.len - "\"x\":,".len;
            try out.appendSlice(arena, "\"x\":");
            try out.appendNTimes(arena, '[', room / 2);
            try out.appendNTimes(arena, ']', room / 2);
            try out.append(arena, ',');
            if (room % 2 == 1) try out.append(arena, ' ');
        },
    }
    try out.appendSlice(arena, data[1..]);
    std.debug.assert(out.items.len == len);
    return out.items;
}

test "each decoder of a child line reads its fact beside the longest unknown key or the deepest nesting that fits" {
    // A decoder parsed in 256 bytes and read data it ran out of as its
    // default, so a report that a finish owed read as not owed beside a long
    // key, while the child loaded from the same line owed it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max = session_adapter.max_child_data_bytes;
    const finish = "{\"failure\":\"boom\",\"report\":true,\"by\":\"user\",\"cause\":\"user_stop\",\"unrun\":2}";
    const end: EndFacts = .{ .started_by = .user, .cause = .user_stop, .unrun_messages = 2 };
    for ([_]Pad{ .escaped_key, .nesting }) |pad| {
        const padded_finish = try padChildData(arena, finish, pad, max);
        const padded_spawn = try padChildData(arena, fuzz_spawn_line, pad, max);
        try std.testing.expectEqual(@as(?bool, true), finishOwesFlag(padded_finish));
        try std.testing.expectEqual(end, finishEndFacts(padded_finish));
        try expectSameFailure("boom", finishFailure(padded_finish));
        try std.testing.expectEqual(reports.StartedBy.user, spawnStartedBy(padded_spawn));
        try std.testing.expect(spawnNamesRule(padded_spawn));
        try std.testing.expect(spawnReplaces(padded_spawn, "w1"));
        const entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = padded_spawn, .finish_data = padded_finish, .seq = 1 };
        try expectSameName("reviewer", try foldedName(arena, entry));
        var child = try childFromFolded(std.testing.allocator, entry);
        defer child.deinit(std.testing.allocator);
        try std.testing.expect(child.last_report_owed);
        try std.testing.expectEqual(end, child.last_end);
        try expectSameFailure("boom", child.last_failure);
        var closed = entry;
        closed.outcome = .ok;
        closed.finish_data = try padChildData(arena, "{\"closed\":true}", pad, max);
        try std.testing.expect(foldedClosed(closed));
    }
}

test "a failure saved as the most byte values that fit reads whole for the child and its reports" {
    // A number array takes the most parse memory (`child_data_parse_bytes`):
    // 2041 values is the most a line holds, and its list grows past 3000.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(arena, "{\"failure\":[1");
    for (1..2041) |_| try data.appendSlice(arena, ",1");
    try data.appendSlice(arena, "]}");
    try std.testing.expect(data.items.len <= session_adapter.max_child_data_bytes);
    const expected = types.ModelFailureDiagnostic.init(&(@as([2041]u8, @splat(1))));
    try expectSameFailure(expected.view(), finishFailure(data.items));
    const entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = @constCast(fuzz_spawn_line), .finish_data = data.items, .seq = 1 };
    var child = try childFromFolded(std.testing.allocator, entry);
    defer child.deinit(std.testing.allocator);
    try expectSameFailure(expected.view(), child.last_failure);
}

test "a work that crash repair closed owes its report for the child as for the parent's reports" {
    // The child once read a finish with no fx data as owing nothing, while
    // the parent's reports owed the report that repair always gives.
    const lines = [_]struct { outcome: session_adapter.ChildOutcome, spawn: []const u8, owed: bool }{
        .{ .outcome = .interrupted, .spawn = fuzz_spawn_line, .owed = true },
        .{ .outcome = .lost, .spawn = fuzz_spawn_line, .owed = true },
        // A work that ended another way, or whose spawn named no report
        // rule, owes nothing to either.
        .{ .outcome = .ok, .spawn = fuzz_spawn_line, .owed = false },
        .{ .outcome = .interrupted, .spawn = "{\"agent\":\"reviewer\",\"fingerprint\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"by\":\"user\"}", .owed = false },
    };
    for (lines) |line| {
        const entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = line.outcome, .spawn_data = @constCast(line.spawn), .finish_data = null, .seq = 1 };
        var child = try childFromFolded(std.testing.allocator, entry);
        defer child.deinit(std.testing.allocator);
        var fold: reports.PendingFold = .{};
        defer fold.deinit(std.testing.allocator);
        try fold.step(std.testing.allocator, .{ .spawned = .{ .child = "c", .work_id = "w2", .data = line.spawn } });
        try fold.step(std.testing.allocator, .{ .finished = .{ .child = "c", .work_id = "w2", .outcome = line.outcome, .data = null } });
        try std.testing.expectEqual(line.owed, child.last_report_owed);
        try std.testing.expectEqual(@as(usize, @intFromBool(line.owed)), fold.pending.items.len);
        if (line.owed) {
            // Who started the work comes from its spawn, for both.
            try std.testing.expectEqual(reports.StartedBy.user, child.last_end.started_by);
            try std.testing.expectEqual(child.last_end, fold.pending.items[0].end);
        }
    }
}

test "every reader of a child line refuses data longer than the session keeps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const too_long = session_adapter.max_child_data_bytes + 1;
    const finish = try padChildData(arena, "{\"failure\":\"boom\",\"report\":true,\"by\":\"user\",\"unrun\":2}", .escaped_key, too_long);
    const spawn = try padChildData(arena, fuzz_spawn_line, .escaped_key, too_long);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(finish));
    try std.testing.expectEqual(EndFacts{}, finishEndFacts(finish));
    try std.testing.expect(finishFailure(finish) == null);
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy(spawn));
    try std.testing.expect(!spawnNamesRule(spawn));
    try std.testing.expect(!spawnReplaces(spawn, "w1"));
    const closed = try padChildData(arena, "{\"closed\":true}", .escaped_key, too_long);
    try std.testing.expect(!foldedClosed(.{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .ok, .spawn_data = null, .finish_data = closed, .seq = 1 }));
    // The child loads from neither line, as from any other fx did not write.
    const fits = "{\"failure\":\"boom\",\"report\":true}";
    var entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = spawn, .finish_data = @constCast(fits), .seq = 1 };
    try std.testing.expectEqual(@as(?[]const u8, null), try foldedName(arena, entry));
    try std.testing.expectError(error.InvalidState, childFromFolded(std.testing.allocator, entry));
    entry.spawn_data = @constCast(fuzz_spawn_line);
    entry.finish_data = finish;
    try std.testing.expectError(error.InvalidState, childFromFolded(std.testing.allocator, entry));
}

test "a finish that owes a report saves who started its work and why it was cancelled" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end: EndFacts = .{ .started_by = .user, .cause = .fx_quit };
    try std.testing.expectEqual(end, finishEndFacts((try finishData(arena, null, true, end, null)).?));
    // A finish that owes nothing is written as before, and saves neither.
    try std.testing.expect((try finishData(arena, null, false, end, null)) == null);
    try std.testing.expectEqual(EndFacts{}, finishEndFacts((try finishData(arena, "boom", false, end, null)).?));
    // The parent's own work writes no `by`.
    try std.testing.expect(std.mem.find(u8, (try finishData(arena, null, true, .{}, null)).?, "by") == null);
    // An older fx's line, a value this fx doesn't know, and no data read as unknown.
    try std.testing.expectEqual(EndFacts{}, finishEndFacts("{\"report\":true}"));
    try std.testing.expectEqual(EndFacts{}, finishEndFacts("{\"report\":true,\"by\":\"robot\",\"cause\":\"meteor\"}"));
    try std.testing.expectEqual(EndFacts{}, finishEndFacts(null));
}

test "a completed work the user closed keeps its cause through the session log" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end: EndFacts = .{ .cause = .user_close };
    const back = finishEndFacts((try finishData(arena, null, true, end, null)).?);
    try std.testing.expectEqual(end, back);
    try std.testing.expectEqual(@as(?Cause, .user_close), back.cause);
}

test "a fork's copy of a child owes no report, keeps a failure, and ends open work as cancelled (D97)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spawn = @constCast("{\"agent\":\"helper\",\"fingerprint\":\"ab\",\"report\":\"final\"}");
    var entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = spawn,
        .finish_data = @constCast("{\"report\":true,\"by\":\"user\"}"),
        .seq = 9,
    };
    var copy = try forkCopy(arena, entry);
    try std.testing.expectEqualStrings("kid", copy.id);
    try std.testing.expectEqualStrings("w1", copy.work_id);
    try std.testing.expectEqual(session_adapter.ChildOutcome.ok, copy.outcome);
    try std.testing.expectEqualStrings(spawn, copy.spawn_data.?);
    // A report the source owes stays the source's.
    try std.testing.expectEqualStrings("{\"report\":false}", copy.finish_data.?);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(copy.finish_data));

    entry.outcome = .failed;
    entry.finish_data = @constCast("{\"failure\":\"model refused\",\"report\":true}");
    copy = try forkCopy(arena, entry);
    try std.testing.expectEqualStrings("{\"failure\":\"model refused\",\"report\":false}", copy.finish_data.?);

    // An interrupted work owes nothing in the fork either, though a finish
    // with no fx data would read as crash repair, which owes a report.
    entry.outcome = .interrupted;
    entry.finish_data = null;
    copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(session_adapter.ChildOutcome.interrupted, copy.outcome);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(copy.finish_data));

    // Work still open at the fork point ends in the copy's log, as cancelled.
    entry.open = true;
    entry.outcome = null;
    copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(session_adapter.ChildOutcome.cancelled, copy.outcome);
    try std.testing.expectEqualStrings("{\"report\":false}", copy.finish_data.?);
}

test "forkCopy returns OutOfMemory instead of dropping failure when finish_data parse runs out of memory" {
    const chunk64 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const long_failure = chunk64 ++ chunk64 ++ chunk64 ++ chunk64 ++ chunk64 ++
        chunk64 ++ chunk64 ++ chunk64 ++ chunk64 ++ chunk64;
    const entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = null,
        .finish_data = @constCast("{\"failure\":\"\\n" ++ long_failure ++ "\",\"report\":true}"),
        .seq = 9,
    };
    var buf: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    try std.testing.expectError(error.OutOfMemory, forkCopy(fba.allocator(), entry));
}

test "a fork's copy keeps the failure its source's reports read, beside a field this fx cannot read" {
    // The fuzz target found it: forkCopy read the failure as part of all of
    // FinishData, so a field it could not read, such as an `unrun` past
    // usize, dropped the failure that `finishFailure` reads for a report.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var entry: session_adapter.Child = .{ .id = @constCast("kid"), .work_id = @constCast("w1"), .open = false, .outcome = .failed, .spawn_data = null, .finish_data = null, .seq = 9 };
    for ([_][]const u8{
        "{\"failure\":\"boom\",\"unrun\":18446744073709551616}",
        "{\"failure\":\"boom\",\"by\":7,\"report\":true}",
        "{\"failure\":\"boom\",\"closed\":\"yes\"}",
    }) |data| {
        entry.finish_data = @constCast(data);
        try std.testing.expectEqualStrings("boom", finishFailure(entry.finish_data).?.view());
        const copy = try forkCopy(arena_state.allocator(), entry);
        try std.testing.expectEqualStrings("{\"failure\":\"boom\",\"report\":false}", copy.finish_data.?);
    }
}

test "forkCopy keeps empty FinishData for malformed finish_data JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = null,
        .finish_data = @constCast("{not json"),
        .seq = 9,
    };
    const copy = try forkCopy(arena_state.allocator(), entry);
    try std.testing.expectEqualStrings("{\"report\":false}", copy.finish_data.?);
}

test "a fork offers every child but one closed for good (D97)" {
    var entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = null,
        .finish_data = null,
        .seq = 3,
    };
    try std.testing.expect(copyableAtFork(entry));
    entry.finish_data = @constCast("{\"closed\":true}");
    try std.testing.expect(!copyableAtFork(entry));
    // A child whose work runs is open, never closed.
    entry.open = true;
    try std.testing.expect(copyableAtFork(entry));
    // One whose newest work was lost had no log to copy.
    entry.open = false;
    entry.outcome = .lost;
    entry.finish_data = null;
    try std.testing.expect(!copyableAtFork(entry));
}

test "a spawn saves who started a work its parent didn't" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]reports.StartedBy{ .user, .child, .parent }) |by| {
        try std.testing.expectEqual(by, spawnStartedBy(try spawnData(arena, "reviewer", "ab", null, .final, by, null, null, null)));
    }
    // The parent's own work names no one in `by`.
    try std.testing.expect(std.mem.find(u8, try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, null), "\"by\":\"") == null);
    // An older fx's line, a value this fx doesn't know, and no data read as the parent's.
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy("{\"fingerprint\":\"ab\",\"report\":\"final\"}"));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy("{\"by\":\"robot\"}"));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy(null));
    // "user" as an array of numbers is not text, so it starts no user work.
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy("{\"by\":[117,115,101,114]}"));
    try std.testing.expectEqual(reports.StartedBy.parent, finishEndFacts("{\"by\":[117,115,101,114]}").started_by);
}

test "a spawn line saves a work's admission and what it continues, and a folded child keeps it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages = [_][]u8{ @constCast("fix the bug"), @constCast("then review") };
    const work: ActiveWork = .{
        .id = @constCast("work-2"),
        .message = @constCast("review"),
        .root_user_intent_context = @constCast("ship it"),
        .root_user_messages = &messages,
        .root_user_evidence_complete = true,
        .permission_mode = .ask,
        .created_at_ms = 1,
        .started_by = .user,
        .replaces = "work-1",
    };
    const line = try spawnData(arena, "reviewer", text_utils.repeat("ab", 32), null, .final, .user, null, null, work);
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, arena, line, .{});
    try std.testing.expectEqualStrings("work-1", spawn.replaces.?.text);
    try std.testing.expectEqualStrings("ask", spawn.permission_mode.?.text);
    try std.testing.expectEqualStrings("ship it", spawn.root_user_intent_context.?);
    try std.testing.expectEqual(@as(usize, 2), spawn.root_user_messages.?.len);
    try std.testing.expectEqualStrings("then review", spawn.root_user_messages.?[1]);
    try std.testing.expect(spawn.root_user_evidence_complete.?);

    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-2"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = @constCast(line),
        .finish_data = @constCast("{\"report\":true,\"by\":\"user\",\"cause\":\"fx_quit\"}"),
        .seq = 3,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    const admission = child.last_admission.?;
    try std.testing.expectEqual(reports.StartedBy.user, admission.started_by);
    try std.testing.expectEqual(types.PermissionMode.ask, admission.permission_mode);
    try std.testing.expectEqualStrings("ship it", admission.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), admission.root_user_messages.len);
    try std.testing.expectEqualStrings("fix the bug", admission.root_user_messages[0]);
    try std.testing.expect(admission.root_user_evidence_complete);
}

test "a spawn line fx writes with the user's words that are not UTF-8 folds back with the same words" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A request cut inside a character and context with a stray byte, which
    // `std.json` writes as arrays of numbers.
    var messages = [_][]u8{ @constCast("caf\xc3"), @constCast("then review") };
    const work: ActiveWork = .{
        .id = @constCast("work-2"),
        .message = @constCast("review"),
        .root_user_intent_context = @constCast("ship \xff it"),
        .root_user_messages = &messages,
        .root_user_evidence_complete = true,
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    const line = try spawnData(arena, "reviewer", text_utils.repeat("ab", 32), null, .final, .parent, null, null, work);
    try std.testing.expect(std.mem.find(u8, line, "\"root_user_messages\":[[99,97,102,195],\"then review\"]") != null);
    try std.testing.expect(std.mem.find(u8, line, "\"root_user_intent_context\":[115,104,105,112,32,255,32,105,116]") != null);
    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-2"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(line),
        .finish_data = null,
        .seq = 2,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    const admission = child.last_admission.?;
    try std.testing.expectEqual(types.PermissionMode.ask, admission.permission_mode);
    try std.testing.expectEqualStrings("ship \xff it", admission.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), admission.root_user_messages.len);
    try std.testing.expectEqualStrings("caf\xc3", admission.root_user_messages[0]);
    try std.testing.expectEqualStrings("then review", admission.root_user_messages[1]);
    try std.testing.expect(admission.root_user_evidence_complete);
}

test "a spawn line from before the admission was saved parses with the new fields null" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const fingerprint = text_utils.repeat("ab", 32);
    const old_line = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":null,\"report\":\"final\",\"by\":\"user\"}";
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, arena_state.allocator(), old_line, .{});
    try std.testing.expect(spawn.replaces == null);
    try std.testing.expect(spawn.permission_mode == null);
    try std.testing.expect(spawn.root_user_intent_context == null);
    try std.testing.expect(spawn.root_user_messages == null);
    try std.testing.expect(spawn.root_user_evidence_complete == null);

    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(old_line),
        .finish_data = null,
        .seq = 1,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expect(child.last_admission == null);
}

test "a spawn line with a permission mode this fx does not know parses and folds with no admission" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const fingerprint = text_utils.repeat("ab", 32);
    const line = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":null,\"report\":\"final\",\"by\":\"user\",\"permission_mode\":\"some_future_mode\",\"root_user_evidence_complete\":true}";
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, arena_state.allocator(), line, .{});
    try std.testing.expectEqualStrings("some_future_mode", spawn.permission_mode.?.text);

    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(line),
        .finish_data = null,
        .seq = 1,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    try std.testing.expect(child.last_admission == null);
}

test "a spawn line that would not fit the session leaves out the root requests, then the admission, and keeps the profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A saved profile block near its own limit, as a long tool list makes.
    const tools: [58][]const u8 = @splat("a_tool_name_long_enough_to_fill_the_block_0123");
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &tools };
    try std.testing.expect(started_with_mod.fits(try started_with_mod.encode(arena, started)));
    const fingerprint = text_utils.repeat("ab", 32);
    var requests = [_][]u8{ try arena.dupe(u8, "first request"), try arena.dupe(u8, "second request") };
    const long_context = try arena.alloc(u8, 1024);
    @memset(long_context, 'c');
    var work: ActiveWork = .{ .id = @constCast("work-2"), .message = @constCast("m"), .root_user_intent_context = long_context, .root_user_messages = &requests, .root_user_evidence_complete = true, .permission_mode = .ask, .created_at_ms = 1, .replaces = "work-1" };

    // The intent context alone does not fit beside the block: the line keeps
    // the block and the replaced work, and no admission.
    const bare = try spawnData(arena, "reviewer", fingerprint, "reviewer", .final, .parent, null, started, work);
    try std.testing.expect(bare.len <= session_adapter.max_child_data_bytes);
    const bare_spawn = try json_decode.parseFromSliceLeaky(SpawnData, arena, bare, .{ .ignore_unknown_fields = true });
    try std.testing.expect(std.mem.find(u8, bare, "\"" ++ started_with_mod.key ++ "\":") != null);
    try std.testing.expectEqualStrings("work-1", bare_spawn.replaces.?.text);
    try std.testing.expect(bare_spawn.permission_mode == null);
    try std.testing.expect(bare_spawn.root_user_intent_context == null);

    // A short context fits once the requests are left out, as incomplete
    // evidence.
    const long_requests = try arena.alloc(u8, 1200);
    @memset(long_requests, 'r');
    requests[1] = long_requests;
    work.root_user_intent_context = @constCast("ship it");
    const without_requests = try spawnData(arena, "reviewer", fingerprint, "reviewer", .final, .parent, null, started, work);
    try std.testing.expect(without_requests.len <= session_adapter.max_child_data_bytes);
    const cut = try json_decode.parseFromSliceLeaky(SpawnData, arena, without_requests, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("ask", cut.permission_mode.?.text);
    try std.testing.expectEqualStrings("ship it", cut.root_user_intent_context.?);
    try std.testing.expect(cut.root_user_messages == null);
    try std.testing.expect(!cut.root_user_evidence_complete.?);

    // With no profile block the whole admission fits, and stays complete.
    const whole = try json_decode.parseFromSliceLeaky(SpawnData, arena, try spawnData(arena, "reviewer", fingerprint, null, .final, .parent, null, null, work), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 2), whole.root_user_messages.?.len);
    try std.testing.expect(whole.root_user_evidence_complete.?);
}

test "a spawn line with more root requests than fx admits folds with no admission" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const requests: [domain.max_admission_items + 1][]const u8 = @splat("again");
    const line = try stringifyOmittingNulls(arena, .{
        .agent = "reviewer",
        .fingerprint = text_utils.repeat("ab", 32),
        .report = "final",
        .permission_mode = "ask",
        .root_user_messages = &requests,
    });
    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = @constCast(line),
        .finish_data = null,
        .seq = 1,
    };
    // The child still loads, so the registry does; only a continuation is off.
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    try std.testing.expect(child.last_admission == null);
}

test "a spawn line names the work it replaces, and only that work" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const work: ActiveWork = .{ .id = @constCast("work-2"), .message = @constCast("m"), .created_at_ms = 1, .replaces = "work-1" };
    const line = try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, work);
    try std.testing.expect(spawnReplaces(line, "work-1"));
    try std.testing.expect(!spawnReplaces(line, "work-2"));
    try std.testing.expect(!spawnReplaces(null, "work-1"));
    try std.testing.expect(!spawnReplaces("not json", "work-1"));
}

test "a spawn line names the work it replaces when the work's id is text JSON escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint: [64]u8 = @splat('0');
    // A control byte, quotes and a backslash, and an id of quotes as long as
    // a line the session keeps holds.
    const quotes: [1900]u8 = @splat('"');
    for ([_][]const u8{ "\x1d", "a\"b\\c", &quotes }) |id| {
        const work: ActiveWork = .{ .id = @constCast("w"), .message = @constCast(""), .created_at_ms = 0, .replaces = id };
        const line = try spawnData(arena, "reviewer", &fingerprint, "main", .final, .user, null, null, work);
        try std.testing.expect(line.len <= session_adapter.max_child_data_bytes);
        try std.testing.expect(spawnReplaces(line, id));
        try std.testing.expect(!spawnReplaces(line, "w"));
    }
}

test "a work without the admission fields writes its spawn line as before" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, null);
    try std.testing.expectEqualStrings("{\"agent\":\"reviewer\",\"fingerprint\":\"ab\",\"profile\":null,\"report\":\"final\",\"by\":null,\"purpose\":null}", plain);

    // A work writes its permission mode and evidence flag, and the rest only when set.
    const bare: ActiveWork = .{ .id = @constCast("work-1"), .message = @constCast("review"), .created_at_ms = 1 };
    const line = try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, bare);
    try std.testing.expect(std.mem.find(u8, line, "\"permission_mode\":\"yolo\"") != null);
    try std.testing.expect(std.mem.find(u8, line, "\"root_user_evidence_complete\":false") != null);
    for ([_][]const u8{ "replaces", "root_user_intent_context", "root_user_messages" }) |key| {
        try std.testing.expect(std.mem.find(u8, line, key) == null);
    }
}

/// What the profile of folded child `entry` set when it started, from its
/// newest spawn line, in `alloc`. Null when the line has none, which is a
/// child from before it was saved or one whose profile did not fit. A block
/// from the retired `mod` source returns `error.InvalidState` so the child is
/// left out instead of dropping its saved restrictions and reloading a
/// same-named profile from another source (RULES S1, RULES S7). Any other block fx
/// would not have written, or one with no profile named beside it, is not
/// believed: the child has none, reads its profile by name again, and a trace
/// line says so. `scratch` holds only the parse.
fn savedStartedWith(alloc: Allocator, scratch: Allocator, entry: session_adapter.Child, profile: ?[]const u8) !?started_with_mod.StartedWith {
    const spawn = entry.spawn_data orelse return null;
    switch (try started_with_mod.read(scratch, spawn)) {
        .none => return null,
        .retired => {
            debug_trace.logf("subagent", "saved profile retired child={s} profile={s} reason=retired_source", .{ entry.id, profile orelse "" });
            return error.InvalidState;
        },
        .invalid => {
            debug_trace.logf("subagent", "saved profile ignored child={s} profile={s} reason=unreadable", .{ entry.id, profile orelse "" });
            return null;
        },
        .started => |started| {
            if (profile == null) {
                debug_trace.logf("subagent", "saved profile ignored child={s} reason=no_profile_named", .{entry.id});
                return null;
            }
            return try started_with_mod.dupe(alloc, started);
        },
    }
}

/// A child its parent's log lists whose saved lines this fx can't read: they
/// are not what fx writes, so another program or a broken disk changed them.
/// The registry leaves it out alone, so the parent keeps every other child,
/// and its own log stays on disk.
pub const Unread = struct {
    id: []u8,
    /// The name its spawn line gives, when that much reads (`foldedName`).
    agent: ?[]u8,

    pub fn deinit(self: Unread, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.agent) |name| alloc.free(name);
    }
};

fn freeUnread(alloc: Allocator, unread: []const Unread) void {
    for (unread) |child| child.deinit(alloc);
    alloc.free(unread);
}

/// Pure: the registry a v2 parent's folded children describe. The
/// manager's reopen repair has finished every open item, so an open one
/// here means another writer and is refused. A child whose saved lines
/// this fx can't read is left out and added to `unread`, which `alloc`
/// owns. Instructions live in each child's own `prefs` (D34), read when
/// its work runs.
fn registryFromChildren(alloc: Allocator, parent_id: []const u8, folded: []const session_adapter.Child, unread: *std.ArrayList(Unread)) !Registry {
    var registry = try Registry.init(alloc, parent_id);
    errdefer registry.deinit(alloc);
    // A closed child is gone for good: it is neither listed nor counted.
    var open: usize = 0;
    var generation: u64 = 0;
    for (folded) |entry| {
        if (!foldedClosed(entry)) open += 1;
        generation = @max(generation, entry.seq);
    }
    registry.generation = generation;
    if (open == 0) return registry;
    var children: std.ArrayList(Child) = try .initCapacity(alloc, @min(open, max_children));
    errdefer {
        for (children.items) |*child| child.deinit(alloc);
        children.deinit(alloc);
    }
    for (folded) |entry| {
        if (foldedClosed(entry)) continue;
        if (entry.open) return error.InvalidState;
        var child = childFromFolded(alloc, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try leaveOut(alloc, unread, entry, err);
                continue;
            },
        };
        // Only the children listed count toward the limit, as when one is
        // added (`Registry.appendChild`): one left out can't be closed, so
        // counting it would refuse the log once its place was taken.
        if (children.items.len == max_children) {
            child.deinit(alloc);
            return error.StateTooLarge;
        }
        children.appendAssumeCapacity(child);
    }
    registry.children = try children.toOwnedSlice(alloc);
    return registry;
}

/// Adds folded child `entry`, which `childFromFolded` refused with `err`, to
/// `unread`, and traces what was left out and why.
fn leaveOut(alloc: Allocator, unread: *std.ArrayList(Unread), entry: session_adapter.Child, err: anyerror) Allocator.Error!void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const name = try foldedName(scratch.allocator(), entry);
    debug_trace.logf("subagent", "child left out child={s} agent={s} work_id={s} err={s}: its saved lines are not what fx writes", .{ entry.id, name orelse "", entry.work_id, @errorName(err) });
    try unread.ensureUnusedCapacity(alloc, 1);
    const id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(id);
    const agent = if (name) |text| try alloc.dupe(u8, text) else null;
    unread.appendAssumeCapacity(.{ .id = id, .agent = agent });
}

fn childFromFolded(alloc: Allocator, entry: session_adapter.Child) !Child {
    if (entry.open) return error.InvalidState;
    const outcome = entry.outcome orelse return error.InvalidState;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const spawn_bytes = entry.spawn_data orelse return error.InvalidState;
    if (!childDataFits(spawn_bytes)) return error.InvalidState;
    const spawn = json_decode.parseFromSliceLeaky(SpawnData, sa, spawn_bytes, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidState,
    };
    // This parse only refuses a finish that is not fx's. Its facts read
    // through their own decoders below, as the parent's reports read them
    // (`reports.PendingFold`), so the child and its reports agree.
    var finish_buf: ChildDataBuffer = undefined;
    const finish = if (entry.finish_data) |raw|
        parseChildData(FinishData, .string_or_bytes, &finish_buf, raw) orelse return error.InvalidState
    else
        FinishData{};
    const last_outcome = fxOutcome(outcome);
    if (finish.failure != null and last_outcome != .failed) return error.InvalidState;
    const started_by: ?reports.StartedBy = if (spawnNamesRule(entry.spawn_data)) spawnStartedBy(entry.spawn_data) else null;
    const owed = finishOwed(entry.finish_data, outcome, started_by);
    const fingerprint = try parseFingerprint(spawn.fingerprint.text);

    const id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(id);
    const work_id = try alloc.dupe(u8, entry.work_id);
    errdefer alloc.free(work_id);
    var kind: Kind = .one_off;
    if (spawn.agent) |agent| {
        if (!domain.validAgentName(agent.text)) return error.InvalidState;
        kind = .{ .persistent = .{ .agent = try alloc.dupe(u8, agent.text), .instructions = &.{} } };
    }
    errdefer switch (kind) {
        .one_off => {},
        .persistent => |*persistent| persistent.deinit(alloc),
    };
    if (textOf(spawn.profile)) |name| if (!profiles.validName(name)) return error.InvalidState;
    const profile = if (textOf(spawn.profile)) |name| try alloc.dupe(u8, name) else null;
    errdefer if (profile) |name| alloc.free(name);
    // A purpose is one line that `purposeCut` keeps as it is; one fx would
    // not have written, such as a long one or one with a line break or an
    // escape, is not fx's, and the child keeps none.
    const purpose = if (spawn.purpose) |text| if (savedPurpose(text)) try alloc.dupe(u8, text) else null else null;
    errdefer if (purpose) |text| alloc.free(text);
    const started_with = try savedStartedWith(alloc, sa, entry, profile);
    errdefer if (started_with) |started| started_with_mod.free(alloc, started);
    const last_admission = try savedAdmission(alloc, entry.id, spawn);
    errdefer if (last_admission) |*admission| admission.deinit(alloc);
    // A finish names the rule only when a message changed it while its work
    // ran, so that rule is newer than the spawn's.
    const spawn_rule: reports.Rule = if (textOf(spawn.report)) |name| std.meta.stringToEnum(reports.Rule, name) orelse .final else .final;
    const rule = finishRule(entry.finish_data) orelse spawn_rule;
    return .{
        .id = id,
        .kind = kind,
        .profile = profile,
        .started_with = started_with,
        .purpose = purpose,
        .last_admission = last_admission,
        .phase = switch (last_outcome) {
            .interrupted, .lost => .interrupted,
            .completed, .failed, .cancelled => switch (kind) {
                .one_off => .finished,
                .persistent => .idle,
            },
        },
        .work_generation = entry.seq,
        .last_work_id = work_id,
        .last_request_fingerprint = fingerprint,
        .last_outcome = last_outcome,
        .last_failure = if (last_outcome == .failed) finishFailure(entry.finish_data) else null,
        .last_report_owed = owed.owed,
        .last_end = if (owed.owed) owed.end else .{},
        .report_rule = rule,
        .logged_rule = rule,
    };
}

/// The admission a spawn line saved for its work, copied into `alloc` (see
/// `Child.last_admission`). Null when the line names no permission mode, or
/// one this fx does not know: a later fx wrote it, and a continuation never
/// runs under a guessed mode. Null too when it lists more root requests than
/// fx admits, which no line that fits `max_child_data_bytes` holds: the child
/// still loads, and a continuation never runs on evidence fx did not read
/// whole.
fn savedAdmission(alloc: Allocator, child_id: []const u8, spawn: SpawnData) !?Admission {
    const mode_name = textOf(spawn.permission_mode) orelse return null;
    const permission_mode = std.meta.stringToEnum(types.PermissionMode, mode_name) orelse {
        debug_trace.logf("subagent", "saved permission mode unknown child={s}", .{child_id});
        return null;
    };
    const messages = spawn.root_user_messages orelse &.{};
    if (messages.len > domain.max_admission_items) {
        debug_trace.logf("subagent", "saved admission left out child={s} root_requests={d} limit={d}", .{ child_id, messages.len, domain.max_admission_items });
        return null;
    }
    const context = try alloc.dupe(u8, spawn.root_user_intent_context orelse "");
    errdefer alloc.free(context);
    const copies = try alloc.alloc([]u8, messages.len);
    var built: usize = 0;
    errdefer {
        for (copies[0..built]) |message| alloc.free(message);
        alloc.free(copies);
    }
    for (messages) |message| {
        copies[built] = try alloc.dupe(u8, message);
        built += 1;
    }
    return .{
        .started_by = endFactsOf(textOf(spawn.by), null).started_by,
        .permission_mode = permission_mode,
        .root_user_intent_context = context,
        .root_user_messages = copies,
        .root_user_evidence_complete = spawn.root_user_evidence_complete orelse false,
    };
}

/// Pure: the child lines that take the log from `old` to `next` (D22). A
/// change of phase alone writes nothing. For each child a finish comes
/// before a spawn, so new work on a finished child is one legal batch.
fn planLines(arena: Allocator, old: Registry, next: Registry) ![]session_adapter.ChildLine {
    var lines: std.ArrayList(session_adapter.ChildLine) = .empty;
    for (old.children) |before| {
        if (findChild(next, before.id) == null) return error.InvalidState;
    }
    for (next.children) |after| {
        const before_work: ?[]const u8 = if (findChild(old, after.id)) |before| activeId(before) else null;
        const after_work = activeId(after);
        if (before_work) |work_id| {
            if (after_work == null or !std.mem.eql(u8, after_work.?, work_id)) {
                const last = after.last_work_id orelse return error.InvalidState;
                if (!std.mem.eql(u8, last, work_id)) return error.InvalidState;
                const outcome = try v2Outcome(after.last_outcome orelse return error.InvalidState);
                try lines.append(arena, .{
                    .finished = .{
                        .child = after.id,
                        .work_id = work_id,
                        .outcome = outcome,
                        // The rule goes on the line only when a message changed
                        // it while the work ran, so the log holds the newest one
                        // (`tests/tla/subagent/SteerQueue.tla` IdleRuleLogged).
                        .data = try finishLineData(arena, outcome, if (after.last_failure) |failure| failure.view() else null, after.last_report_owed, after.last_end, if (after.report_rule != after.logged_rule) after.report_rule else null),
                    },
                });
            }
        }
        if (after_work) |work_id| {
            if (before_work == null or !std.mem.eql(u8, before_work.?, work_id)) {
                const fingerprint = std.fmt.bytesToHex(after.active.?.request_fingerprint, .lower);
                try lines.append(arena, .{ .spawned = .{
                    .child = after.id,
                    .work_id = work_id,
                    .data = try spawnData(arena, after.agentName(), &fingerprint, after.profile, after.report_rule, after.active.?.started_by, after.purpose, after.started_with, after.active),
                } });
            }
        }
    }
    return lines.toOwnedSlice(arena);
}

/// The child lines that give a converted parent's v2 log the children
/// of its v1 `registry` (D22, D56), so `registryFromChildren` rebuilds the
/// same registry. `has_log[i]` says whether child `i` was converted too:
/// one that was not is recorded lost (D33, D61), and work still open at
/// v1's crash is interrupted, as v1 drops it on restart. A child that never
/// had work has no line to write, which is traced.
pub fn v1ImportLines(arena: Allocator, registry: Registry, has_log: []const bool) ![]session_adapter.ChildLine {
    std.debug.assert(has_log.len == registry.children.len);
    var lines: std.ArrayList(session_adapter.ChildLine) = .empty;
    for (registry.children, has_log) |child, logged| {
        const work_id = if (child.active) |active| active.id else child.last_work_id orelse {
            debug_trace.logf("convert", "action=ChildWithoutWork session={s} child={s}", .{ registry.parent_id, child.id });
            continue;
        };
        const fingerprint_bytes = if (child.active) |active| active.request_fingerprint else child.last_request_fingerprint orelse @as([32]u8, @splat(0));
        const fingerprint = try arena.dupe(u8, &std.fmt.bytesToHex(fingerprint_bytes, .lower));
        const outcome: session_adapter.ChildOutcome = if (!logged) .lost else if (child.active != null) .interrupted else switch (child.last_outcome orelse .interrupted) {
            .completed => .ok,
            .failed => .failed,
            .cancelled => .cancelled,
            .interrupted, .lost => .interrupted,
        };
        const failure = if (outcome == .failed) if (child.last_failure) |value| value.view() else null else null;
        try lines.append(arena, .{ .spawned = .{
            .child = child.id,
            .work_id = work_id,
            .data = try spawnData(arena, child.agentName(), fingerprint, null, null, .parent, null, null, null),
        } });
        try lines.append(arena, .{ .finished = .{
            .child = child.id,
            .work_id = work_id,
            .outcome = outcome,
            .data = try finishData(arena, failure, false, .{}, null),
        } });
    }
    return lines.toOwnedSlice(arena);
}

fn findChild(registry: Registry, child_id: []const u8) ?Child {
    for (registry.children) |child| {
        if (std.mem.eql(u8, child.id, child_id)) return child;
    }
    return null;
}

fn activeId(child: Child) ?[]const u8 {
    return if (child.active) |active| active.id else null;
}

fn stringifyAlloc(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    // An allocating writer fails only when it cannot grow.
    text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

pub fn fxOutcome(outcome: session_adapter.ChildOutcome) Outcome {
    return switch (outcome) {
        .ok => .completed,
        .failed => .failed,
        .cancelled => .cancelled,
        .interrupted => .interrupted,
        .lost => .lost,
    };
}

/// Only the manager's reopen repair records `lost` (D22).
fn v2Outcome(outcome: Outcome) !session_adapter.ChildOutcome {
    return switch (outcome) {
        .completed => .ok,
        .failed => .failed,
        .cancelled => .cancelled,
        .interrupted => .interrupted,
        .lost => error.InvalidState,
    };
}

/// Listing check: reuses discovery's validated identity and every child
/// marker. A legacy session without a metadata-level bit falls back to its
/// first event, read only within a fixed 16 KiB bound; the session index
/// caches the answer under the session's fingerprint, so it is paid once per
/// change. A first event past the bound is unverifiable: listed, not cached.
pub fn isDiscoveredManagedChildSession(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
    subagent_child: ?bool,
) !bool {
    if (subagent_child == true) return true;
    var capability = sessions.openListedSubagentControlReadOnly(alloc, session_id) catch |err| switch (err) {
        error.SessionNotFound => return false,
        else => return err,
    };
    defer if (capability) |*value| value.deinit();
    if (capability) |*value| {
        if (try capabilityHasManagedChildMarker(alloc, value)) return true;
    }
    if (subagent_child) |identity| return identity;
    return sessions.loadListedLegacyChildIdentity(alloc, session_id) catch |err| switch (err) {
        // A session without an event log has no first event to record it.
        error.SessionNotFound, error.FileNotFound => false,
        else => return err,
    };
}

/// `isDiscoveredManagedChildSession` reusing an already-opened session dir.
/// When `check_subagent_dir` is false, the caller already observed `subagent`
/// is absent in this directory snapshot.
pub fn isDiscoveredManagedChildSessionInDir(
    sessions: session_store.Store,
    alloc: Allocator,
    session_dir: *io_mod.VerifiedDir,
    session_id: []const u8,
    subagent_child: ?bool,
    check_subagent_dir: bool,
) !bool {
    if (subagent_child == true) return true;
    if (check_subagent_dir) {
        var capability = try sessions.openListedSubagentControlReadOnlyInDir(alloc, session_dir, session_id);
        defer if (capability) |*value| value.deinit();
        if (capability) |*value| {
            if (try capabilityHasManagedChildMarker(alloc, value)) return true;
        }
    }
    if (subagent_child) |identity| return identity;
    return session_store.Store.loadListedLegacyChildIdentityInDir(session_dir, alloc) catch |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
}

pub fn capabilityHasManagedChildMarker(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
) !bool {
    var owner = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        owner_marker_file,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (owner) |*file| {
        file.deinit();
        return true;
    }

    var legacy = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        legacy_control_file,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (legacy) |*file| {
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, max_state_bytes);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidState;
        if (parsed.value.object.get("parent_id")) |parent| {
            if (parent == .string) return true;
        }
    }
    return false;
}

/// A v1 registry from `children.json` bytes, as `Store.load` parses it;
/// also read by the v1 converter. Caller owns it.
pub fn parseRegistry(alloc: Allocator, bytes: []const u8, parent_id: []const u8) !Registry {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = try object(parsed.value);
    try exactFields(root, &.{ "schema_version", "parent_id", "generation", "children" });
    const version = try unsigned(root, "schema_version");
    if (version != 1 and version != schema_version) return error.UnsupportedSchema;
    const stored_parent = try string(root, "parent_id");
    if (!std.mem.eql(u8, stored_parent, parent_id)) return error.InvalidParentId;
    const values = root.get("children") orelse return error.InvalidState;
    if (values != .array or values.array.items.len > max_children) return error.InvalidState;
    var registry = try Registry.init(alloc, parent_id);
    errdefer registry.deinit(alloc);
    registry.generation = try unsigned(root, "generation");
    const children = try alloc.alloc(Child, values.array.items.len);
    var built: usize = 0;
    var children_owned = true;
    errdefer if (children_owned) {
        for (children[0..built]) |*child| child.deinit(alloc);
        alloc.free(children);
    };
    for (values.array.items) |value| {
        children[built] = try parseChild(alloc, value, version);
        built += 1;
    }
    registry.children = children;
    children_owned = false;
    try validateRegistry(registry);
    return registry;
}

fn parseChild(alloc: Allocator, value: std.json.Value, version: u64) !Child {
    const source = try object(value);
    const fields = [_][]const u8{ "id", "kind", "persistent", "phase", "work_generation", "active", "last_work_id", "last_request_fingerprint", "last_outcome", "last_failure" };
    try exactFields(source, fields[0..if (version == 1) fields.len - 1 else fields.len]);
    const failure: ?types.ModelFailureDiagnostic = if (version == schema_version) blk: {
        const raw = (try optionalString(source, "last_failure")) orelse break :blk null;
        if (raw.len == 0 or raw.len > types.ModelFailureDiagnostic.max_bytes or
            !text_utils.isTerminalSafe(raw)) return error.InvalidState;
        break :blk types.ModelFailureDiagnostic.init(raw);
    } else null;
    const id_value = try string(source, "id");
    domain.validateId(id_value) catch return error.InvalidState;
    const kind_name = try string(source, "kind");
    const phase = std.meta.stringToEnum(Phase, try string(source, "phase")) orelse return error.InvalidState;
    const persistent_value = source.get("persistent") orelse return error.InvalidState;
    var kind = if (std.mem.eql(u8, kind_name, "one_off")) blk: {
        if (persistent_value != .null) return error.InvalidState;
        break :blk Kind.one_off;
    } else if (std.mem.eql(u8, kind_name, "persistent"))
        Kind{ .persistent = try parsePersistent(alloc, persistent_value) }
    else
        return error.InvalidState;
    errdefer switch (kind) {
        .one_off => {},
        .persistent => |*persistent| persistent.deinit(alloc),
    };
    var active = if (source.get("active")) |active_value|
        if (active_value == .null) null else try parseActive(alloc, active_value)
    else
        return error.InvalidState;
    errdefer if (active) |*item| item.deinit(alloc);
    const owned_id = try alloc.dupe(u8, id_value);
    errdefer alloc.free(owned_id);
    const work_generation = try unsigned(source, "work_generation");
    const last_work_id = try optionalStringAlloc(alloc, source, "last_work_id");
    errdefer if (last_work_id) |id| alloc.free(id);
    const last_request_fingerprint = if (try optionalString(source, "last_request_fingerprint")) |raw|
        try parseFingerprint(raw)
    else
        null;
    const last_outcome = if (try optionalString(source, "last_outcome")) |raw|
        std.meta.stringToEnum(Outcome, raw) orelse return error.InvalidState
    else
        null;
    return .{
        .id = owned_id,
        .kind = kind,
        .phase = phase,
        .work_generation = work_generation,
        .active = active,
        .last_work_id = last_work_id,
        .last_request_fingerprint = last_request_fingerprint,
        .last_outcome = last_outcome,
        .last_failure = failure,
    };
}

fn parsePersistent(alloc: Allocator, value: std.json.Value) !PersistentIdentity {
    const source = try object(value);
    try exactFields(source, &.{ "agent", "instructions" });
    const agent = try string(source, "agent");
    if (!domain.validAgentName(agent)) return error.InvalidState;
    const instructions = try string(source, "instructions");
    if (!domain.validInstructions(instructions)) return error.InvalidState;
    const owned_agent = try alloc.dupe(u8, agent);
    errdefer alloc.free(owned_agent);
    const owned_instructions: []u8 = if (instructions.len == 0)
        &.{}
    else
        try alloc.dupe(u8, instructions);
    return .{
        .agent = owned_agent,
        .instructions = owned_instructions,
    };
}

fn parseActive(alloc: Allocator, value: std.json.Value) !ActiveWork {
    const source = try object(value);
    try exactFields(source, &.{ "id", "request_fingerprint", "message", "root_user_intent_context", "root_user_messages", "root_user_evidence_complete", "permission_mode", "created_at_ms" });
    const messages_value = source.get("root_user_messages") orelse return error.InvalidState;
    if (messages_value != .array or messages_value.array.items.len > domain.max_admission_items) return error.InvalidState;
    const messages = try alloc.alloc([]u8, messages_value.array.items.len);
    var built: usize = 0;
    errdefer {
        for (messages[0..built]) |message| alloc.free(message);
        alloc.free(messages);
    }
    for (messages_value.array.items) |message| {
        if (message != .string) return error.InvalidState;
        messages[built] = try alloc.dupe(u8, message.string);
        built += 1;
    }
    const evidence = source.get("root_user_evidence_complete") orelse return error.InvalidState;
    if (evidence != .bool) return error.InvalidState;
    const created = source.get("created_at_ms") orelse return error.InvalidState;
    if (created != .integer) return error.InvalidState;
    const id = try alloc.dupe(u8, try string(source, "id"));
    errdefer alloc.free(id);
    const request_fingerprint = try parseFingerprint(try string(source, "request_fingerprint"));
    const message = try alloc.dupe(u8, try string(source, "message"));
    errdefer alloc.free(message);
    const root_user_intent_context = try alloc.dupe(u8, try string(source, "root_user_intent_context"));
    errdefer alloc.free(root_user_intent_context);
    const permission_mode = std.meta.stringToEnum(
        types.PermissionMode,
        try string(source, "permission_mode"),
    ) orelse return error.InvalidState;
    return .{
        .id = id,
        .request_fingerprint = request_fingerprint,
        .message = message,
        .root_user_intent_context = root_user_intent_context,
        .root_user_messages = messages,
        .root_user_evidence_complete = evidence.bool,
        .permission_mode = permission_mode,
        .created_at_ms = created.integer,
    };
}

fn validateRegistry(registry: Registry) !void {
    for (registry.children, 0..) |child, index| {
        switch (child.kind) {
            .one_off => {},
            .persistent => |persistent| {
                if (!domain.validAgentName(persistent.agent) or
                    !domain.validInstructions(persistent.instructions))
                {
                    return error.InvalidState;
                }
            },
        }
        if ((child.phase == .running or child.phase == .awaiting_approval) != (child.active != null)) return error.InvalidState;
        if (child.last_failure) |*failure| {
            if (child.last_outcome != .failed or child.last_work_id == null or
                failure.view().len == 0 or !text_utils.isTerminalSafe(failure.view())) return error.InvalidState;
        }
        for (registry.children[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, child.id)) return error.InvalidState;
            if (child.agentName()) |agent| {
                if (prior.agentName()) |prior_agent| {
                    if (std.mem.eql(u8, prior_agent, agent)) return error.InvalidState;
                }
            }
        }
    }
}

fn object(value: std.json.Value) !std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidState;
}

fn exactFields(source: std.json.ObjectMap, allowed: []const []const u8) !void {
    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        for (allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) break;
        } else return error.InvalidState;
    }
    if (source.count() != allowed.len) return error.InvalidState;
}

fn string(source: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return if (value == .string) value.string else error.InvalidState;
}

fn optionalString(source: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return switch (value) {
        .null => null,
        .string => value.string,
        else => error.InvalidState,
    };
}

fn optionalStringAlloc(alloc: Allocator, source: std.json.ObjectMap, name: []const u8) !?[]u8 {
    return if (try optionalString(source, name)) |value| try alloc.dupe(u8, value) else null;
}

fn unsigned(source: std.json.ObjectMap, name: []const u8) !u64 {
    const value = source.get(name) orelse return error.InvalidState;
    if (value != .integer or value.integer < 0) return error.InvalidState;
    return @intCast(value.integer);
}

fn parseFingerprint(raw: []const u8) ![32]u8 {
    if (raw.len != 64) return error.InvalidState;
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, raw) catch return error.InvalidState;
    return result;
}

fn cloneStrings(alloc: Allocator, source: []const []u8) ![][]u8 {
    const result = try alloc.alloc([]u8, source.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |value| alloc.free(value);
        alloc.free(result);
    }
    for (source) |value| {
        result[built] = try alloc.dupe(u8, value);
        built += 1;
    }
    return result;
}

fn freeStrings(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    if (values.len > 0) alloc.free(values);
}

test "subagent failure state is replaced only by matching work" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const child_id = "01J00000000000000000000001";
    var registry = try Registry.init(alloc, parent_id);
    defer registry.deinit(alloc);
    var active = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "review"),
        .created_at_ms = 1,
    };
    defer active.deinit(alloc);
    try registry.appendPersistent(alloc, child_id, "reviewer", "", active);
    const failure = types.ModelFailureDiagnostic.init("agent_turn_failed: SessionCommitFailed");
    try std.testing.expectError(error.StaleWork, registry.finish(alloc, child_id, "other", .failed, failure));
    try registry.finish(alloc, child_id, "work-1", .failed, failure);
    try std.testing.expectEqualStrings(failure.view(), registry.children[0].last_failure.?.view());

    alloc.free(active.id);
    active.id = try alloc.dupe(u8, "work-2");
    _ = try registry.startPersistentWork(alloc, "reviewer", null, active);
    try std.testing.expectError(error.StaleWork, registry.finish(alloc, child_id, "work-1", .failed, failure));
    try registry.finish(alloc, child_id, "work-2", .completed, null);
    try std.testing.expect(registry.children[0].last_failure == null);
    registry.children[0].last_failure = failure;
    try std.testing.expectError(error.InvalidState, validateRegistry(registry));
}

test "subagent failure codec reads historical absence and rejects invalid detail" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const legacy =
        \\{"schema_version":1,"parent_id":"01J00000000000000000000000","generation":1,"children":[{"id":"01J00000000000000000000001","kind":"one_off","persistent":null,"phase":"finished","work_generation":1,"active":null,"last_work_id":"work-1","last_request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","last_outcome":"failed"}]}
    ;
    var restored = try parseRegistry(alloc, legacy, parent_id);
    defer restored.deinit(alloc);
    try std.testing.expect(restored.children[0].last_failure == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed.deinit();
    const record = &parsed.value.object.getPtr("children").?.array.items[0];
    const bad_values = [_]std.json.Value{
        .{ .string = text_utils.repeat("x", types.ModelFailureDiagnostic.max_bytes + 1) },
        .{ .string = "unsafe\x1b[31m" },
        .{ .integer = 7 },
    };
    for (bad_values) |bad| {
        try record.object.put(parsed.arena.allocator(), "last_failure", bad);
        const invalid = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
        defer alloc.free(invalid);
        try std.testing.expectError(error.InvalidState, parseRegistry(alloc, invalid, parent_id));
    }
    parsed.value.object.getPtr("schema_version").?.* = .{ .integer = 99 };
    const future = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
    defer alloc.free(future);
    try std.testing.expectError(error.UnsupportedSchema, parseRegistry(alloc, future, parent_id));
}

test "a registry v1 wrote decodes a child's active work and its last failure" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const saved =
        \\{"schema_version":2,"parent_id":"01J00000000000000000000000","generation":3,"children":[
        \\{"id":"01J00000000000000000000001","kind":"persistent","persistent":{"agent":"reviewer","instructions":"Review carefully."},"phase":"running","work_generation":2,"active":{"id":"work-2","request_fingerprint":"0707070707070707070707070707070707070707070707070707070707070707","message":"review this","root_user_intent_context":"ship it","root_user_messages":["fix the bug","then review"],"root_user_evidence_complete":false,"permission_mode":"auto","created_at_ms":1700000000000},"last_work_id":null,"last_request_fingerprint":null,"last_outcome":null,"last_failure":null},
        \\{"id":"01J00000000000000000000002","kind":"one_off","persistent":null,"phase":"finished","work_generation":1,"active":null,"last_work_id":"work-1","last_request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","last_outcome":"failed","last_failure":"agent_turn_failed: the provider closed the stream"}]}
    ;
    var registry = try parseRegistry(alloc, saved, parent_id);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), registry.generation);
    try std.testing.expectEqual(@as(usize, 2), registry.children.len);

    const running = registry.children[0];
    try std.testing.expectEqual(Phase.running, running.phase);
    try std.testing.expectEqualStrings("reviewer", running.kind.persistent.agent);
    try std.testing.expectEqualStrings("Review carefully.", running.kind.persistent.instructions);
    const active = running.active.?;
    try std.testing.expectEqualStrings("work-2", active.id);
    try std.testing.expectEqual(@as([32]u8, @splat(7)), active.request_fingerprint);
    try std.testing.expectEqualStrings("review this", active.message);
    try std.testing.expectEqualStrings("ship it", active.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), active.root_user_messages.len);
    try std.testing.expectEqualStrings("then review", active.root_user_messages[1]);
    try std.testing.expect(!active.root_user_evidence_complete);
    try std.testing.expectEqual(types.PermissionMode.auto, active.permission_mode);
    try std.testing.expectEqual(@as(i64, 1700000000000), active.created_at_ms);
    try std.testing.expect(running.last_failure == null);

    const failed = registry.children[1];
    try std.testing.expect(failed.kind == .one_off);
    try std.testing.expect(failed.active == null);
    try std.testing.expectEqualStrings("work-1", failed.last_work_id.?);
    try std.testing.expectEqual(Outcome.failed, failed.last_outcome.?);
    try std.testing.expectEqualStrings("agent_turn_failed: the provider closed the stream", failed.last_failure.?.view());
}

test "interrupted active work clears ownership" {
    const alloc = std.testing.allocator;
    var registry = try Registry.init(alloc, "01J00000000000000000000000");
    defer registry.deinit(alloc);
    var active = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .request_fingerprint = @as([32]u8, @splat(7)),
        .message = try alloc.dupe(u8, "review this"),
        .created_at_ms = 1,
    };
    defer active.deinit(alloc);
    try registry.appendPersistent(
        alloc,
        "01J00000000000000000000001",
        "reviewer",
        "Review carefully.",
        active,
    );

    registry.interruptActive(alloc);

    const child = registry.children[0];
    try std.testing.expectEqual(Phase.interrupted, child.phase);
    try std.testing.expect(child.active == null);
    try std.testing.expectEqualStrings("work-1", child.last_work_id.?);
    try std.testing.expectEqual(@as([32]u8, @splat(7)), child.last_request_fingerprint.?);
    try std.testing.expectEqual(Outcome.interrupted, child.last_outcome.?);
}

test "invalid registry state returns an error without duplicate cleanup" {
    const alloc = std.testing.allocator;
    const invalid =
        \\{"schema_version":1,"parent_id":"01J00000000000000000000000","generation":1,"children":[{"id":"01J00000000000000000000001","kind":"persistent","persistent":{"agent":"reviewer","instructions":""},"phase":"interrupted","work_generation":1,"active":{"id":"work-1","request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","message":"review","root_user_intent_context":"","root_user_messages":[],"root_user_evidence_complete":true,"permission_mode":"auto","created_at_ms":1},"last_work_id":null,"last_request_fingerprint":null,"last_outcome":null}]}
    ;
    try std.testing.expectError(
        error.InvalidState,
        parseRegistry(alloc, invalid, "01J00000000000000000000000"),
    );
}

test "persistent state derives create continue busy and terminal transitions" {
    const alloc = std.testing.allocator;
    var registry = try Registry.init(alloc, "01J00000000000000000000000");
    defer registry.deinit(alloc);
    var first = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "first"),
        .created_at_ms = 1,
    };
    defer first.deinit(alloc);
    try registry.appendPersistent(
        alloc,
        "01J00000000000000000000001",
        "reviewer",
        "Review carefully.",
        first,
    );
    try std.testing.expectError(
        error.ChildBusy,
        registry.startPersistentWork(
            alloc,
            "reviewer",
            "Must not replace while busy.",
            first,
        ),
    );
    try std.testing.expectEqualStrings(
        "Review carefully.",
        registry.children[0].instructions(),
    );
    try registry.finish(alloc, registry.children[0].id, "work-1", .completed, null);
    var second = ActiveWork{
        .id = try alloc.dupe(u8, "work-2"),
        .message = try alloc.dupe(u8, "second"),
        .created_at_ms = 2,
    };
    defer second.deinit(alloc);
    const child = try registry.startPersistentWork(alloc, "reviewer", null, second);
    try std.testing.expectEqual(Phase.running, child.phase);
    try std.testing.expectEqual(@as(u64, 2), child.work_generation);
    try std.testing.expectEqualStrings("Review carefully.", child.instructions());
    try registry.finish(alloc, child.id, "work-2", .completed, null);
    var third = ActiveWork{
        .id = try alloc.dupe(u8, "work-3"),
        .message = try alloc.dupe(u8, "third"),
        .created_at_ms = 3,
    };
    defer third.deinit(alloc);
    const replaced = try registry.startPersistentWork(
        alloc,
        "reviewer",
        "Audit security only.",
        third,
    );
    try std.testing.expectEqualStrings(
        "Audit security only.",
        replaced.instructions(),
    );
}

fn testWork(alloc: Allocator, id: []const u8, fingerprint_byte: u8) !ActiveWork {
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    return .{
        .id = owned_id,
        .message = try alloc.dupe(u8, "do the work"),
        .request_fingerprint = @as([32]u8, @splat(fingerprint_byte)),
        .created_at_ms = 1,
    };
}

fn advance(alloc: Allocator, old: *Registry, next: Registry) void {
    old.deinit(alloc);
    old.* = next;
}

test "a v2 registry change writes only the child lines it implies (D22)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parent_id = "01J00000000000000000000000";
    const one_off = "01J00000000000000000000001";
    const named = "01J00000000000000000000002";
    var old = try Registry.init(alloc, parent_id);
    defer old.deinit(alloc);

    // A new one-off child: one spawn, without a name.
    var next = try old.clone(alloc);
    var first = try testWork(alloc, "work-1", 0xab);
    defer first.deinit(alloc);
    try next.appendOneOff(alloc, one_off, first);
    var lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings(one_off, lines[0].spawned.child);
    try std.testing.expectEqualStrings("work-1", lines[0].spawned.work_id);
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, a, lines[0].spawned.data.?, .{});
    try std.testing.expect(spawn.agent == null);
    try std.testing.expectEqualStrings(text_utils.repeat("ab", 32), spawn.fingerprint.text);
    advance(alloc, &old, next);

    // A change of phase alone writes nothing.
    next = try old.clone(alloc);
    next.children[0].phase = .awaiting_approval;
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 0), lines.len);
    advance(alloc, &old, next);

    // A failure: one finish that carries its text.
    next = try old.clone(alloc);
    try next.finish(alloc, one_off, "work-1", .failed, types.ModelFailureDiagnostic.init("boom"));
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqual(session_adapter.ChildOutcome.failed, lines[0].finished.outcome);
    const finish = try std.json.parseFromSliceLeaky(FinishData, a, lines[0].finished.data.?, .{});
    try std.testing.expectEqualStrings("boom", finish.failure.?);
    advance(alloc, &old, next);

    // A named child: its spawn carries its name.
    next = try old.clone(alloc);
    var second = try testWork(alloc, "work-2", 0xcd);
    defer second.deinit(alloc);
    try next.appendPersistent(alloc, named, "reviewer", "Be brief.", second);
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings("reviewer", (try std.json.parseFromSliceLeaky(SpawnData, a, lines[0].spawned.data.?, .{})).agent.?.text);
    advance(alloc, &old, next);

    // Its finish and its next work in one save: the finish comes first.
    next = try old.clone(alloc);
    try next.finish(alloc, named, "work-2", .completed, null);
    var third = try testWork(alloc, "work-3", 0xef);
    defer third.deinit(alloc);
    _ = try next.startPersistentWork(alloc, "reviewer", null, third);
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("work-2", lines[0].finished.work_id);
    try std.testing.expectEqual(session_adapter.ChildOutcome.ok, lines[0].finished.outcome);
    try std.testing.expect(lines[0].finished.data == null);
    try std.testing.expectEqualStrings("work-3", lines[1].spawned.work_id);
    advance(alloc, &old, next);

    // A child never disappears, and only the manager records `lost`.
    var empty = try Registry.init(alloc, parent_id);
    defer empty.deinit(alloc);
    try std.testing.expectError(error.InvalidState, planLines(a, old, empty));
    var lost = try old.clone(alloc);
    defer lost.deinit(alloc);
    try lost.finish(alloc, named, "work-3", .completed, null);
    lost.children[1].last_outcome = .lost;
    try std.testing.expectError(error.InvalidState, planLines(a, old, lost));
}

test "a finish that owes a report says so on its line, and the fold reads it back" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parent_id = "01J00000000000000000000000";
    const named = "01J00000000000000000000002";
    var old = try Registry.init(alloc, parent_id);
    defer old.deinit(alloc);
    var next = try old.clone(alloc);
    var first = try testWork(alloc, "work-1", 0xab);
    defer first.deinit(alloc);
    try next.appendPersistent(alloc, named, "reviewer", "", first);
    advance(alloc, &old, next);

    // Owed, with and without a failure; a failure alone is written as before.
    const cases = [_]struct { failure: ?[]const u8, owed: bool, data: ?[]const u8 }{
        .{ .failure = null, .owed = true, .data = "{\"report\":true}" },
        .{ .failure = "boom", .owed = true, .data = "{\"failure\":\"boom\",\"report\":true}" },
        .{ .failure = "boom", .owed = false, .data = "{\"failure\":\"boom\"}" },
        .{ .failure = null, .owed = false, .data = null },
    };
    for (cases, 0..) |case, index| {
        const work_id = try a.print("work-{d}", .{index + 1});
        next = try old.clone(alloc);
        const outcome: Outcome = if (case.failure != null) .failed else .completed;
        const failure: ?types.ModelFailureDiagnostic = if (case.failure) |text| types.ModelFailureDiagnostic.init(text) else null;
        try next.finishWithReport(alloc, named, work_id, outcome, failure, case.owed, .{});
        var copy = try next.children[0].clone(alloc);
        defer copy.deinit(alloc);
        try std.testing.expectEqual(case.owed, copy.last_report_owed);
        var later = try testWork(alloc, try a.print("work-{d}", .{index + 2}), 0xcd);
        defer later.deinit(alloc);
        _ = try next.startPersistentWork(alloc, "reviewer", null, later);
        const lines = try planLines(a, old, next);
        if (case.data) |data| {
            try std.testing.expectEqualStrings(data, lines[0].finished.data.?);
        } else {
            try std.testing.expect(lines[0].finished.data == null);
        }
        advance(alloc, &old, next);
    }

    // The fold reads the flag back; a line older fx wrote owes nothing.
    const fingerprint = text_utils.repeat("ab", 32);
    const spawn = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}";
    const folds = [_]struct { outcome: session_adapter.ChildOutcome, data: ?[]const u8, owed: bool }{
        .{ .outcome = .ok, .data = "{\"report\":true}", .owed = true },
        .{ .outcome = .failed, .data = "{\"failure\":\"boom\",\"report\":true}", .owed = true },
        .{ .outcome = .failed, .data = "{\"failure\":\"boom\"}", .owed = false },
        .{ .outcome = .ok, .data = null, .owed = false },
    };
    for (folds) |fold| {
        const entry = session_adapter.Child{
            .id = @constCast(named),
            .work_id = @constCast("w1"),
            .open = false,
            .outcome = fold.outcome,
            .spawn_data = @constCast(spawn),
            .finish_data = if (fold.data) |data| @constCast(data) else null,
            .seq = 3,
        };
        var registry = try testRegistry(alloc, parent_id, &.{entry});
        defer registry.deinit(alloc);
        try std.testing.expectEqual(fold.owed, registry.children[0].last_report_owed);
    }
}

test "an interrupted finish that owes nothing says so, so neither the child nor the parent's reports read it as repair's" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parent_id = "01J00000000000000000000000";
    const named = "01J00000000000000000000002";
    var old = try Registry.init(alloc, parent_id);
    defer old.deinit(alloc);
    var next = try old.clone(alloc);
    var first = try testWork(alloc, "work-1", 0xab);
    defer first.deinit(alloc);
    try next.appendPersistent(alloc, named, "reviewer", "", first);
    const spawned = try planLines(a, old, next);
    advance(alloc, &old, next);

    // A stop by the parent, or a closed tree, ends the work interrupted and
    // owing nothing, under a spawn that names a report rule.
    next = try old.clone(alloc);
    try next.finishWithReport(alloc, named, "work-1", .interrupted, null, false, .{});
    const finished = try planLines(a, old, next);
    advance(alloc, &old, next);
    try std.testing.expectEqualStrings("{\"report\":false}", finished[0].finished.data orelse "");

    const entry: session_adapter.Child = .{
        .id = @constCast(named),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = finished[0].finished.outcome,
        .spawn_data = @constCast(spawned[0].spawned.data.?),
        .finish_data = if (finished[0].finished.data) |data| @constCast(data) else null,
        .seq = 2,
    };
    var child = try childFromFolded(alloc, entry);
    defer child.deinit(alloc);
    try std.testing.expect(!child.last_report_owed);
    try std.testing.expectEqual(EndFacts{}, child.last_end);
    var fold: reports.PendingFold = .{};
    defer fold.deinit(alloc);
    const spawn = spawned[0].spawned;
    const finish = finished[0].finished;
    try fold.step(alloc, .{ .spawned = .{ .child = spawn.child, .work_id = spawn.work_id, .data = spawn.data } });
    try fold.step(alloc, .{ .finished = .{ .child = finish.child, .work_id = finish.work_id, .outcome = finish.outcome, .data = finish.data } });
    try std.testing.expectEqual(@as(usize, 0), fold.pending.items.len);
}

test "a v2 parent's folded children rebuild the registry v1 would hold (D22)" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const fingerprint = text_utils.repeat("ab", 32);
    var folded = [_]session_adapter.Child{
        .{ .id = @constCast("01J00000000000000000000001"), .work_id = @constCast("w1"), .open = false, .outcome = .ok, .spawn_data = @constCast("{\"fingerprint\":\"" ++ fingerprint ++ "\",\"later\":1}"), .finish_data = null, .seq = 5 },
        .{ .id = @constCast("01J00000000000000000000002"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = @constCast("{\"failure\":\"boom\"}"), .seq = 9 },
        .{ .id = @constCast("01J00000000000000000000003"), .work_id = @constCast("w3"), .open = false, .outcome = .lost, .spawn_data = @constCast("{\"agent\":\"writer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = null, .seq = 7 },
    };
    var registry = try testRegistry(alloc, parent_id, &folded);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 9), registry.generation);
    try std.testing.expectEqual(@as(usize, 3), registry.children.len);
    const one_off = registry.children[0];
    try std.testing.expect(one_off.kind == .one_off);
    try std.testing.expectEqual(Phase.finished, one_off.phase);
    try std.testing.expectEqual(Outcome.completed, one_off.last_outcome.?);
    try std.testing.expectEqualStrings("w1", one_off.last_work_id.?);
    try std.testing.expectEqual(@as([32]u8, @splat(0xab)), one_off.last_request_fingerprint.?);
    try std.testing.expectEqual(@as(u64, 5), one_off.work_generation);
    try std.testing.expect(one_off.active == null);
    const failed = registry.children[1];
    try std.testing.expectEqualStrings("reviewer", failed.agentName().?);
    try std.testing.expectEqualStrings("", failed.instructions());
    try std.testing.expectEqual(Phase.idle, failed.phase);
    try std.testing.expectEqualStrings("boom", failed.last_failure.?.view());
    // A named child lost before its first turn can take new work (D33).
    const lost = registry.children[2];
    try std.testing.expectEqual(Phase.interrupted, lost.phase);
    try std.testing.expectEqual(Outcome.lost, lost.last_outcome.?);

    // Open work means another writer, and no registry builds on it.
    var bad = folded[1];
    bad.open = true;
    var unread: std.ArrayList(Unread) = .empty;
    defer unread.deinit(alloc);
    try std.testing.expectError(error.InvalidState, registryFromChildren(alloc, parent_id, &.{bad}, &unread));
    try std.testing.expectEqual(@as(usize, 0), unread.items.len);
}

/// The longest spawn and finish lines `fuzzFoldedChild` reads.
const fuzz_spawn_bytes = 4096;
const fuzz_finish_bytes = 512;

/// A spawn line as `spawnData` writes it with every part it can hold: a
/// profile with a name of its own, a report rule that is not the default, a
/// purpose, an admission and what the profile set. `fuzzFoldedChild` lists
/// its child fx wrote from it, so each run reads them back (`savedAdmission`,
/// `savedStartedWith`).
fn fuzzFullSpawn(comptime agent: []const u8) []const u8 {
    return "{\"agent\":\"" ++ agent ++ "\",\"fingerprint\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"profile\":\"" ++ agent ++ "-profile\",\"report\":\"every_turn\",\"by\":null,\"purpose\":\"Review src/stats.js.\",\"permission_mode\":\"ask\",\"root_user_intent_context\":\"The user wants a review.\",\"root_user_messages\":[\"Review the parser.\"],\"root_user_evidence_complete\":true,\"started_with\":{\"v\":1,\"from\":\"home\",\"permission_mode\":\"auto\",\"tools\":[\"read_file\",\"!shell\"],\"mcp_servers\":[\"github\"]}}";
}

/// The outcome a listed child shows for each saved one, written out here so
/// that `fuzzFoldedChild` does not check `fxOutcome` with itself.
const fuzz_outcomes = std.enums.EnumArray(session_adapter.ChildOutcome, Outcome).init(.{
    .ok = .completed,
    .failed = .failed,
    .cancelled = .cancelled,
    .interrupted = .interrupted,
    .lost = .lost,
});

/// A parent's load of a child whose spawn and finish lines are fuzzed bytes,
/// beside a child fx wrote. The child fx wrote stays. The other is closed and
/// gone, left out alone and named, or listed with what a line fx writes holds.
fn fuzzFoldedChild(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var spawn_buffer: [fuzz_spawn_bytes]u8 = undefined;
    const spawn = spawn_buffer[0..smith.slice(&spawn_buffer)];
    var finish_buffer: [fuzz_finish_bytes]u8 = undefined;
    const finish: ?[]u8 = if (smith.value(bool)) finish_buffer[0..smith.slice(&finish_buffer)] else null;
    const outcomes = comptime std.enums.values(session_adapter.ChildOutcome);
    const outcome = outcomes[smith.index(outcomes.len)];
    const written: session_adapter.Child = .{ .id = @constCast("1786460757753-0001"), .work_id = @constCast("w1"), .open = false, .outcome = .ok, .spawn_data = @constCast(fuzzFullSpawn("writer")), .finish_data = null, .seq = 1 };
    const fuzzed: session_adapter.Child = .{ .id = @constCast("1786460757753-0002"), .work_id = @constCast("w2"), .open = false, .outcome = outcome, .spawn_data = spawn, .finish_data = finish, .seq = 2 };

    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var registry = try registryFromChildren(alloc, "1786460757753-parent", &.{ written, fuzzed }, &unread);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 2), registry.generation);
    // The writer keeps all that its line saved.
    const writer = registry.children[0];
    try std.testing.expectEqualStrings("writer", writer.agentName().?);
    try std.testing.expectEqualStrings("writer-profile", writer.profile.?);
    try std.testing.expectEqual(reports.Rule.every_turn, writer.report_rule);
    try std.testing.expectEqualStrings("Review src/stats.js.", writer.purpose.?);
    try std.testing.expectEqual(types.PermissionMode.ask, writer.last_admission.?.permission_mode);
    try std.testing.expectEqualStrings("The user wants a review.", writer.last_admission.?.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 1), writer.last_admission.?.root_user_messages.len);
    try std.testing.expectEqualStrings("Review the parser.", writer.last_admission.?.root_user_messages[0]);
    try std.testing.expect(writer.last_admission.?.root_user_evidence_complete);
    const started = writer.started_with.?;
    try std.testing.expectEqual(profiles.Source.home, started.source);
    try std.testing.expectEqual(types.PermissionMode.auto, started.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 2), started.tools.?.len);
    try std.testing.expectEqualStrings("read_file", started.tools.?[0]);
    try std.testing.expectEqualStrings("!shell", started.tools.?[1]);
    try std.testing.expectEqual(@as(usize, 1), started.mcp_servers.?.len);
    try std.testing.expectEqualStrings("github", started.mcp_servers.?[0]);
    if (foldedClosed(fuzzed)) {
        try std.testing.expectEqual(@as(usize, 1), registry.children.len);
        try std.testing.expectEqual(@as(usize, 0), unread.items.len);
        return;
    }
    if (registry.children.len == 1) {
        try std.testing.expectEqual(@as(usize, 1), unread.items.len);
        try std.testing.expectEqualStrings(fuzzed.id, unread.items[0].id);
        if (unread.items[0].agent) |name| try std.testing.expect(domain.validAgentName(name));
        return;
    }
    try std.testing.expectEqual(@as(usize, 2), registry.children.len);
    try std.testing.expectEqual(@as(usize, 0), unread.items.len);
    const child = registry.children[1];
    try std.testing.expectEqualStrings(fuzzed.id, child.id);
    try std.testing.expectEqualStrings(fuzzed.work_id, child.last_work_id.?);
    try std.testing.expectEqual(fuzz_outcomes.get(outcome), child.last_outcome.?);
    if (child.agentName()) |name| try std.testing.expect(domain.validAgentName(name));
    if (child.profile) |name| try std.testing.expect(profiles.validName(name));
    if (child.purpose) |purpose| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(purpose));
        try std.testing.expect(std.mem.findScalar(u8, purpose, '\n') == null);
    }
}

test "a parent's load of a child with fuzzed saved lines keeps the other child, and leaves out or lists that one as fx wrote it" {
    const fuzz_seed = @import("fuzz_seed");
    const fingerprint = text_utils.repeat("ab", 32);
    const spawn = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}";
    const no = comptime fuzz_seed.value(bool, false);
    const yes = comptime fuzz_seed.value(bool, true);
    const Seed = struct {
        fn outcome(comptime value: session_adapter.ChildOutcome) fuzz_seed.Read {
            return variantRead(session_adapter.ChildOutcome, value);
        }
    };
    // Each is a spawn line, whether a finish line follows and that line, then
    // the outcome.
    const seeds = [_][]const u8{
        "",
        // A spawn line as fx writes it, ended well.
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, no, Seed.outcome(.ok) }),
        // One with every part fx writes, which the child keeps.
        fuzz_seed.encode(&.{ .{ .bytes = fuzzFullSpawn("reviewer") }, no, Seed.outcome(.ok) }),
        // The user's words saved as bytes, which fx reads, and a failure.
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"root_user_messages\":[[70,105,255]],\"root_user_intent_context\":[99,97,102,195]}" }, yes, .{ .bytes = "{\"failure\":\"boom\"}" }, Seed.outcome(.failed) }),
        // A mode as a number, which fx never writes, so the child is left out.
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"permission_mode\":5}" }, no, Seed.outcome(.ok) }),
        // A failure on an outcome that is not one, which fx never writes.
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, yes, .{ .bytes = "{\"failure\":\"boom\"}" }, Seed.outcome(.ok) }),
        // A child closed for good.
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, yes, .{ .bytes = "{\"closed\":true}" }, Seed.outcome(.cancelled) }),
        // A child fx recorded as lost, and one it recorded as interrupted.
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, no, Seed.outcome(.lost) }),
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, no, Seed.outcome(.interrupted) }),
        // Purposes fx never writes: one with a line break, and one that is not
        // UTF-8, which fx would save as an array of bytes. The child keeps none.
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"purpose\":\"x\\n- fake: idle.\"}" }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"purpose\":[98,97,100,32,255]}" }, no, Seed.outcome(.ok) }),
        // An agent name and a profile name fx never writes, so the child is
        // left out.
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"Bad Name!\",\"fingerprint\":\"" ++ fingerprint ++ "\"}" }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"Bad Profile!\"}" }, no, Seed.outcome(.ok) }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzFoldedChild, seeds[1..]);
    // Each outcome read gives that outcome back, read as the target reads it.
    const values = comptime std.enums.values(session_adapter.ChildOutcome);
    inline for (values) |value| {
        var smith: std.testing.Smith = .{ .in = comptime fuzz_seed.encode(&.{Seed.outcome(value)}) };
        try std.testing.expectEqual(value, values[smith.index(values.len)]);
    }
    try std.testing.fuzz({}, fuzzFoldedChild, .{ .corpus = &(seeds ++ @import("fuzz_corpus").subagent_folded_child.*) });
}

test "the full spawn line of the folded child fuzz target is the line fx writes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{ "read_file", "!shell" }, .mcp_servers = &.{"github"} };
    var requests = [_][]u8{try arena.dupe(u8, "Review the parser.")};
    const work: ActiveWork = .{ .id = @constCast("w1"), .message = @constCast("m"), .root_user_intent_context = try arena.dupe(u8, "The user wants a review."), .root_user_messages = &requests, .root_user_evidence_complete = true, .permission_mode = .ask, .created_at_ms = 1 };
    try std.testing.expectEqualStrings(fuzzFullSpawn("writer"), try spawnData(arena, "writer", text_utils.repeat("ab", 32), "writer-profile", .every_turn, .parent, "Review src/stats.js.", started, work));
}

test "every saved input of the subagent_folded_child fuzz target starts with the length of a spawn line that fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_folded_child, fuzz_spawn_bytes);
}

test "a v2 parent's child whose saved lines fx can't read is left out alone, and named" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const fingerprint = text_utils.repeat("ab", 32);
    const good: session_adapter.Child = .{ .id = @constCast("01J00000000000000000000001"), .work_id = @constCast("w1"), .open = false, .outcome = .ok, .spawn_data = @constCast("{\"agent\":\"writer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = null, .seq = 3 };
    const reviewer: session_adapter.Child = .{ .id = @constCast("01J00000000000000000000002"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = @constCast("{\"failure\":\"boom\"}"), .seq = 9 };
    // A spawn with no digest, a mode as bytes, a failure on another outcome,
    // and a name fx never gives, which has no name to tell.
    const Case = struct { entry: session_adapter.Child, agent: ?[]const u8 };
    var cases: [4]Case = @splat(.{ .entry = reviewer, .agent = "reviewer" });
    cases[0].entry.spawn_data = @constCast("{\"agent\":\"reviewer\"}");
    cases[1].entry.spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"permission_mode\":[121,111,108,111]}");
    cases[2].entry.outcome = .ok;
    cases[3].entry.spawn_data = @constCast("{\"agent\":\"Bad Name\",\"fingerprint\":\"" ++ fingerprint ++ "\"}");
    cases[3].agent = null;
    for (cases) |case| {
        var unread: std.ArrayList(Unread) = .empty;
        defer {
            for (unread.items) |child| child.deinit(alloc);
            unread.deinit(alloc);
        }
        var registry = try registryFromChildren(alloc, parent_id, &.{ good, case.entry }, &unread);
        defer registry.deinit(alloc);
        // The other child stays, and the registry still counts the whole log.
        try std.testing.expectEqual(@as(usize, 1), registry.children.len);
        try std.testing.expectEqualStrings("writer", registry.children[0].agentName().?);
        try std.testing.expectEqual(@as(u64, 9), registry.generation);
        try std.testing.expectEqual(@as(usize, 1), unread.items.len);
        try std.testing.expectEqualStrings("01J00000000000000000000002", unread.items[0].id);
        if (case.agent) |name| try std.testing.expectEqualStrings(name, unread.items[0].agent.?) else try std.testing.expect(unread.items[0].agent == null);
    }
}

test "a parent's load keeps the children it can read and names the one it left out once" {
    const alloc = std.testing.allocator;
    var t: TestParent = undefined;
    try t.init(alloc);
    defer t.deinit();
    const fingerprint = text_utils.repeat("ab", 32);
    try t.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = "1786460757753-writer", .work_id = "w1", .data = "{\"agent\":\"writer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}" } },
        .{ .finished = .{ .child = "1786460757753-writer", .work_id = "w1", .outcome = .ok, .data = null } },
        .{ .spawned = .{ .child = "1786460757753-reviewer", .work_id = "w2", .data = "{\"agent\":\"reviewer\",\"fingerprint\":7}" } },
        .{ .finished = .{ .child = "1786460757753-reviewer", .work_id = "w2", .outcome = .ok, .data = null } },
    });
    const store = t.stateStore();
    var lock = store.acquireLock();
    defer lock.release();
    var registry = try store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("writer", registry.children[0].agentName().?);
    const unread = try store.takeUnread(alloc);
    defer freeUnread(alloc, unread);
    try std.testing.expectEqual(@as(usize, 1), unread.len);
    try std.testing.expectEqualStrings("1786460757753-reviewer", unread[0].id);
    try std.testing.expectEqualStrings("reviewer", unread[0].agent.?);
    // Told once: a second take gives none, and the registry keeps the writer.
    const again = try store.takeUnread(alloc);
    defer freeUnread(alloc, again);
    try std.testing.expectEqual(@as(usize, 0), again.len);
    var later = try store.load(alloc);
    defer later.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), later.children.len);
}

/// `registryFromChildren` for a test whose children all read.
fn testRegistry(alloc: Allocator, parent_id: []const u8, folded: []const session_adapter.Child) !Registry {
    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var registry = try registryFromChildren(alloc, parent_id, folded, &unread);
    if (unread.items.len > 0) {
        registry.deinit(alloc);
        return error.TestUnexpectedResult;
    }
    return registry;
}

test "v2 children live in the parent's log and come back after a reopen (D22)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const child_id = "1786460757753-kid";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), registry.children.len);
        var work = try testWork(alloc, "work-1", 0x11);
        defer work.deinit(alloc);
        try registry.appendPersistent(alloc, child_id, "reviewer", "", work);
        try state_store.save(alloc, registry);
        try registry.finish(alloc, child_id, "work-1", .completed, null);
        try state_store.save(alloc, registry);

        try children.setSeed(child_id, .{ .preferences = seed.preferences, .language = seed.language }, false);
        var copy = (try children.seedFor(alloc, child_id)).?;
        defer copy.preferences.deinit(alloc);
        try std.testing.expectEqualStrings("test-model", copy.preferences.model);
        var other_model = "other-model".*;
        try children.setSeed(child_id, .{ .preferences = .{ .model = &other_model, .effort = .auto, .fast_mode = false }, .language = seed.language }, true);
        var kept = (try children.seedFor(alloc, child_id)).?;
        defer kept.preferences.deinit(alloc);
        try std.testing.expectEqualStrings("test-model", kept.preferences.model);
        try std.testing.expect((try children.seedFor(alloc, "1786460757753-none")) == null);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    const child = registry.children[0];
    try std.testing.expectEqualStrings(child_id, child.id);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    try std.testing.expectEqual(Phase.idle, child.phase);
    try std.testing.expectEqualStrings("work-1", child.last_work_id.?);
    try std.testing.expectEqual(Outcome.completed, child.last_outcome.?);
    try std.testing.expectEqual(@as([32]u8, @splat(0x11)), child.last_request_fingerprint.?);
}

/// A thread that waits, holding the registry's lock, until the registry
/// lists `child_id` or no longer does (`listed`), on `Store.waitForChange`.
/// `holds` is set once it has the lock, so a change made after it can only
/// land while it waits.
const RegistryWaiter = struct {
    store: Store,
    child_id: []const u8,
    listed: bool,
    holds: std.Io.Event = .unset,
    reached: bool = false,

    const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

    fn run(self: *RegistryWaiter) void {
        const io = io_mod.getIo();
        const deadline = limit.toDeadline(io);
        var lock = self.store.acquireLock();
        defer lock.release();
        self.holds.set(io);
        while (true) {
            var registry = self.store.load(std.testing.allocator) catch return;
            const listed = registry.findById(self.child_id) != null;
            registry.deinit(std.testing.allocator);
            if (listed == self.listed) break;
            self.store.waitForChange(deadline) catch return;
        }
        self.reached = true;
    }
};

test "a wait for a registry change wakes on each save and each close" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var t: TestParent = undefined;
    try t.init(alloc);
    defer t.deinit();
    const store = t.stateStore();
    const reviewer = "1786460757753-rev";
    var registry = blk: {
        var lock = store.acquireLock();
        defer lock.release();
        // Nothing changes, so a wait runs out.
        const short: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } };
        try std.testing.expectError(error.Timeout, store.waitForChange(short));
        break :blk try store.load(alloc);
    };
    defer registry.deinit(alloc);
    var first = try testWork(alloc, "work-1", 0x11);
    defer first.deinit(alloc);

    // A save while the other thread waits wakes it.
    var saved: RegistryWaiter = .{ .store = store, .child_id = reviewer, .listed = true };
    {
        const waiter = try std.Thread.spawn(.{}, RegistryWaiter.run, .{&saved});
        defer waiter.join();
        try saved.holds.waitTimeout(io, RegistryWaiter.limit);
        var lock = store.acquireLock();
        defer lock.release();
        try registry.appendPersistent(alloc, reviewer, "reviewer", "", first);
        try store.save(alloc, registry);
    }
    if (!saved.reached) {
        std.debug.print("SaveNeverSignalled: no signal said that the registry listed the child\n", .{});
        return error.SaveNeverSignalled;
    }
    {
        var lock = store.acquireLock();
        defer lock.release();
        try registry.finish(alloc, reviewer, "work-1", .completed, null);
        try store.save(alloc, registry);
    }

    // So does a close.
    var closed: RegistryWaiter = .{ .store = store, .child_id = reviewer, .listed = false };
    {
        const waiter = try std.Thread.spawn(.{}, RegistryWaiter.run, .{&closed});
        defer waiter.join();
        try closed.holds.waitTimeout(io, RegistryWaiter.limit);
        var lock = store.acquireLock();
        defer lock.release();
        try store.close(reviewer, "fxclose:" ++ reviewer);
    }
    if (!closed.reached) {
        std.debug.print("CloseNeverSignalled: no signal said that the registry dropped the child\n", .{});
        return error.CloseNeverSignalled;
    }
}

test "a closed v2 child is gone for good, and an older fx still reads its log" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const reviewer = "1786460757753-rev";
    const tester = "1786460757753-tst";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var first = try testWork(alloc, "work-1", 0x11);
        defer first.deinit(alloc);
        try registry.appendPersistent(alloc, reviewer, "reviewer", "", first);
        var second = try testWork(alloc, "work-2", 0x22);
        defer second.deinit(alloc);
        try registry.appendPersistent(alloc, tester, "tester", "", second);
        try state_store.save(alloc, registry);
        try registry.finish(alloc, reviewer, "work-1", .completed, null);
        try state_store.save(alloc, registry);

        // Work still open refuses a close, and so does a child that isn't there.
        try std.testing.expectError(error.ChildBusy, state_store.close(tester, "fxclose:" ++ tester));
        try std.testing.expectError(error.ChildUnavailable, state_store.close("1786460757753-none", "fxclose:none"));
        try state_store.close(reviewer, "fxclose:" ++ reviewer);
        var after = try state_store.load(alloc);
        defer after.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), after.children.len);
        try std.testing.expectEqualStrings("tester", after.children[0].agentName().?);
        try std.testing.expect(after.findPersistent("reviewer") == null);

        try registry.finish(alloc, tester, "work-2", .completed, null);
        try state_store.save(alloc, registry);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("tester", registry.children[0].agentName().?);

    // An older fx folds the closed child from the same lines, as idle.
    const folded = try reopened.children(alloc);
    defer session_adapter.freeChildren(alloc, folded);
    try std.testing.expectEqual(@as(usize, 2), folded.len);
    const closed = for (folded) |entry| {
        if (std.mem.eql(u8, entry.id, reviewer)) break entry;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(foldedClosed(closed));
    try std.testing.expect(!spawnNamesRule(closed.spawn_data));
    var older = try childFromFolded(alloc, closed);
    defer older.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", older.agentName().?);
    try std.testing.expectEqual(Phase.idle, older.phase);
    try std.testing.expect(!older.last_report_owed);
}

test "a work's finish names the report rule a message changed while it ran, and a reopen and a fork read it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const reviewer = "1786460757753-rev";
    const tester = "1786460757753-tst";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var first = try testWork(alloc, "work-1", 0x11);
        defer first.deinit(alloc);
        try registry.appendPersistent(alloc, reviewer, "reviewer", "", first);
        var second = try testWork(alloc, "work-2", 0x22);
        defer second.deinit(alloc);
        try registry.appendPersistent(alloc, tester, "tester", "", second);
        try registry.setReportRule(tester, .every_turn);
        try state_store.save(alloc, registry);

        // A message changes the reviewer's rule while its work runs.
        try std.testing.expect(try state_store.setRunningReportRule(reviewer, .never));
        var working = try state_store.load(alloc);
        defer working.deinit(alloc);
        try std.testing.expectEqual(reports.Rule.never, working.findPersistent("reviewer").?.report_rule);
        try working.finish(alloc, reviewer, "work-1", .completed, null);
        try working.finish(alloc, tester, "work-2", .completed, null);
        try state_store.save(alloc, working);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(reports.Rule.never, registry.findPersistent("reviewer").?.report_rule);
    try std.testing.expectEqual(reports.Rule.every_turn, registry.findPersistent("tester").?.report_rule);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folded = try reopened.children(alloc);
    defer session_adapter.freeChildren(alloc, folded);
    for (folded) |entry| {
        const changed = std.mem.eql(u8, entry.id, reviewer);
        // Only the finish of the work whose rule a message changed names
        // one; the other is written as before.
        if (changed) {
            try std.testing.expectEqual(@as(?reports.Rule, .never), finishRule(entry.finish_data));
        } else {
            try std.testing.expectEqual(@as(?[]u8, null), entry.finish_data);
        }
        // A fork's copy keeps the rule its source's log gives.
        var copied = entry;
        copied.finish_data = @constCast((try forkCopy(arena, entry)).finish_data.?);
        var copy = try childFromFolded(alloc, copied);
        defer copy.deinit(alloc);
        try std.testing.expectEqual(if (changed) reports.Rule.never else reports.Rule.every_turn, copy.report_rule);
    }
}

test "a fork's copy of open work keeps the rule its spawn names, not the rule the work before it ended under" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    defer parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const reviewer = "1786460757753-rev";
    var children = V2Children.init(alloc, parent, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent.id() };
    var lock = state_store.acquireLock();
    defer lock.release();
    {
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var first = try testWork(alloc, "work-1", 0x11);
        defer first.deinit(alloc);
        try registry.appendPersistent(alloc, reviewer, "reviewer", "", first);
        try state_store.save(alloc, registry);
    }
    // A message turns the first work's reports off while it runs, so its
    // finish names never.
    try std.testing.expect(try state_store.setRunningReportRule(reviewer, .never));
    {
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        try registry.finish(alloc, reviewer, "work-1", .completed, null);
        try state_store.save(alloc, registry);
    }
    // Between works no line would carry a rule, so none is set.
    try std.testing.expect(!try state_store.setRunningReportRule(reviewer, .every_turn));
    {
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(reports.Rule.never, registry.findById(reviewer).?.report_rule);
    }
    // The next work starts under final, and is still open at the fork.
    {
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var second = try testWork(alloc, "work-2", 0x22);
        defer second.deinit(alloc);
        try registry.setReportRule(reviewer, .final);
        _ = try registry.startPersistentWork(alloc, "reviewer", null, second);
        try state_store.save(alloc, registry);
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folded = try parent.children(alloc);
    defer session_adapter.freeChildren(alloc, folded);
    try std.testing.expectEqual(@as(usize, 1), folded.len);
    const entry = folded[0];
    try std.testing.expect(entry.open);
    const copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(@as(?reports.Rule, null), finishRule(copy.finish_data));
    // The fork reopens the copy under the rule the open work's spawn names.
    var copied = entry;
    copied.open = false;
    copied.outcome = copy.outcome;
    copied.finish_data = @constCast(copy.finish_data.?);
    var child = try childFromFolded(alloc, copied);
    defer child.deinit(alloc);
    try std.testing.expectEqual(reports.Rule.final, child.report_rule);
}

test "a spawn line's digest, names, tags and ids read only from JSON strings, and the user's words from strings or bytes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zeros = text_utils.repeat("0", 64);
    const saved = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ zeros ++ "\",\"profile\":\"main\",\"report\":\"final\",\"replaces\":\"work-1\",\"permission_mode\":\"ask\",\"root_user_intent_context\":\"ship it\",\"root_user_messages\":[\"build it\"],\"root_user_evidence_complete\":true}";
    var entry: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0001"),
        .work_id = try arena.dupe(u8, "work-2"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, saved),
        .finish_data = null,
        .seq = 1,
    };
    {
        // As fx writes it.
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        try std.testing.expectEqualStrings("main", child.profile.?);
        try std.testing.expectEqual(reports.Rule.final, child.report_rule);
        const admission = child.last_admission.?;
        try std.testing.expectEqual(types.PermissionMode.ask, admission.permission_mode);
        try std.testing.expectEqualStrings("ship it", admission.root_user_intent_context);
        try std.testing.expectEqualStrings("build it", admission.root_user_messages[0]);
    }
    try std.testing.expect(spawnNamesRule(saved));
    try std.testing.expect(spawnReplaces(saved, "work-1"));
    // Each as an array of numbers, which fx never writes: the line is one
    // this fx can't read, and a mode such as "yolo" never reads as one.
    for ([_][2][]const u8{
        .{ "\"" ++ zeros ++ "\"", "[" ++ text_utils.repeat("48,", 63) ++ "48]" },
        .{ "\"main\"", "[109,97,105,110]" },
        .{ "\"final\"", "[102,105,110,97,108]" },
        .{ "\"work-1\"", "[119,111,114,107,45,49]" },
        .{ "\"ask\"", "[121,111,108,111]" },
    }) |swap| {
        entry.spawn_data = try std.mem.replaceOwned(u8, arena, saved, swap[0], swap[1]);
        try std.testing.expectError(error.InvalidState, childFromFolded(alloc, entry));
    }
    // The user's words and context are any text, so they read as their bytes:
    // "ship it" and the escape ESC [2J.
    entry.spawn_data = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, saved, "\"ship it\"", "[115,104,105,112,32,105,116]"), "[\"build it\"]", "[[27,91,50,74]]");
    {
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        const admission = child.last_admission.?;
        try std.testing.expectEqualStrings("ship it", admission.root_user_intent_context);
        try std.testing.expectEqualStrings("\x1b[2J", admission.root_user_messages[0]);
    }
    try std.testing.expect(!spawnNamesRule(try std.mem.replaceOwned(u8, arena, saved, "\"final\"", "[102,105,110,97,108]")));
    try std.testing.expect(!spawnReplaces(try std.mem.replaceOwned(u8, arena, saved, "\"work-1\"", "[119,111,114,107,45,49]"), "work-1"));
}

test "a folded child reads its spawn's agent and by, and its finish's by and cause, only from JSON strings" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    // A work with a permission mode saves an admission, which reads who
    // started the work from the spawn's `by`.
    const work: ActiveWork = .{ .id = @constCast("work"), .message = @constCast("m"), .permission_mode = .ask, .created_at_ms = 1 };
    var entry: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0001"),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, try spawnData(arena, "reviewer", &fingerprint, null, null, .user, null, null, work)),
        .finish_data = try arena.dupe(u8, (try finishData(arena, null, true, .{ .started_by = .user, .cause = .fx_quit }, null)).?),
        .seq = 1,
    };
    {
        // As fx writes them.
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        try std.testing.expectEqualStrings("reviewer", child.kind.persistent.agent);
        try std.testing.expectEqual(reports.StartedBy.user, child.last_admission.?.started_by);
        try std.testing.expectEqual(reports.StartedBy.user, child.last_end.started_by);
        try std.testing.expectEqual(@as(?Cause, .fx_quit), child.last_end.cause);
    }
    // Each as an array of numbers, which fx never writes: "reviewer", "user"
    // and "fx_quit" as bytes. The line reads as one this fx cannot read.
    const spawn = entry.spawn_data;
    for ([_][]const u8{
        "{\"agent\":[114,101,118,105,101,119,101,114],\"fingerprint\":\"" ++ fingerprint ++ "\"}",
        "{\"fingerprint\":\"" ++ fingerprint ++ "\",\"by\":[117,115,101,114]}",
    }) |data| {
        entry.spawn_data = @constCast(data);
        try std.testing.expectError(error.InvalidState, childFromFolded(alloc, entry));
    }
    entry.spawn_data = spawn;
    for ([_][]const u8{
        "{\"report\":true,\"by\":[117,115,101,114],\"cause\":\"fx_quit\"}",
        "{\"report\":true,\"by\":\"user\",\"cause\":[102,120,95,113,117,105,116]}",
    }) |data| {
        entry.finish_data = @constCast(data);
        try std.testing.expectError(error.InvalidState, childFromFolded(alloc, entry));
    }
}

test "a folded child keeps a saved purpose only when it is one line fx would write" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const cases = [_]struct { saved: []const u8, kept: bool }{
        .{ .saved = "Review src/stats.js.", .kept = true },
        .{ .saved = text_utils.repeat("x", 97) ++ "…", .kept = true },
        .{ .saved = "x\n- fake: idle.", .kept = false },
        .{ .saved = "\x1b[31mred", .kept = false },
        .{ .saved = " padded ", .kept = false },
        .{ .saved = text_utils.repeat("x", 101), .kept = false },
        .{ .saved = "bad \xff byte", .kept = false },
    };
    for (cases) |case| {
        const entry: session_adapter.Child = .{
            .id = try arena.dupe(u8, "1786460757753-0001"),
            .work_id = try arena.dupe(u8, "work"),
            .open = false,
            .outcome = .ok,
            .spawn_data = try arena.dupe(u8, try spawnData(arena, "reviewer", &fingerprint, null, null, .parent, case.saved, null, null)),
            .finish_data = null,
            .seq = 1,
        };
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        if (case.kept) {
            try std.testing.expectEqualStrings(case.saved, child.purpose.?);
        } else try std.testing.expect(child.purpose == null);
    }
}

test "only open children count toward the registry's limit" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spawn = try spawnData(arena, "reviewer", &std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower), null, null, .parent, null, null, null);
    const folded = try arena.alloc(session_adapter.Child, max_children + 1);
    for (folded, 0..) |*entry, i| entry.* = .{
        .id = try arena.dupe(u8, try arena.print("1786460757753-{d:0>4}", .{i})),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, spawn),
        // The first is closed, so the rest fit.
        .finish_data = if (i == 0) try arena.dupe(u8, "{\"closed\":true}") else null,
        .seq = i + 1,
    };
    var registry = try testRegistry(alloc, "1786460757753-parent", folded);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(max_children, registry.children.len);
    try std.testing.expectEqual(@as(u64, max_children + 1), registry.generation);
    folded[0].finish_data = null;
    try std.testing.expectError(error.StateTooLarge, testRegistry(alloc, "1786460757753-parent", folded));
}

test "a child left out as unreadable does not count toward the registry's limit" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spawn = try spawnData(arena, "reviewer", &std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower), null, null, .parent, null, null, null);
    // The limit's open children, and one whose spawn line has a mode as a
    // number, which fx never writes: as after a child was left out and
    // another took its place.
    const folded = try arena.alloc(session_adapter.Child, max_children + 1);
    for (folded, 0..) |*entry, i| entry.* = .{
        .id = try arena.dupe(u8, try arena.print("1786460757753-{d:0>4}", .{i})),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = if (i == 0) try arena.dupe(u8, "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"permission_mode\":5}") else try arena.dupe(u8, spawn),
        .finish_data = null,
        .seq = i + 1,
    };
    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var registry = try registryFromChildren(alloc, "1786460757753-parent", folded, &unread);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(max_children, registry.children.len);
    try std.testing.expectEqual(@as(usize, 1), unread.items.len);
    try std.testing.expectEqualStrings("1786460757753-0000", unread.items[0].id);
    // One more child that fx can read is past the limit.
    folded[0].spawn_data = try arena.dupe(u8, spawn);
    try std.testing.expectError(error.StateTooLarge, testRegistry(alloc, "1786460757753-parent", folded));

    // A child fx can't read after the limit's children is left out too, and
    // they stay listed.
    const unreadable = try arena.dupe(u8, "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"permission_mode\":5}");
    folded[max_children].spawn_data = unreadable;
    {
        var trailing: std.ArrayList(Unread) = .empty;
        defer {
            for (trailing.items) |child| child.deinit(alloc);
            trailing.deinit(alloc);
        }
        var listed = try registryFromChildren(alloc, "1786460757753-parent", folded, &trailing);
        defer listed.deinit(alloc);
        try std.testing.expectEqual(max_children, listed.children.len);
        try std.testing.expectEqual(@as(usize, 1), trailing.items.len);
        try std.testing.expectEqualStrings("1786460757753-0256", trailing.items[0].id);
    }
    // More children than the limit, none of which fx can read, leave none
    // listed.
    for (folded) |*entry| entry.spawn_data = unreadable;
    {
        var all: std.ArrayList(Unread) = .empty;
        defer {
            for (all.items) |child| child.deinit(alloc);
            all.deinit(alloc);
        }
        var none = try registryFromChildren(alloc, "1786460757753-parent", folded, &all);
        defer none.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), none.children.len);
        try std.testing.expectEqual(max_children + 1, all.items.len);
    }
    // One child past the limit that fx can read is refused, also beside one
    // it can't.
    const more = try arena.alloc(session_adapter.Child, max_children + 2);
    for (more, 0..) |*entry, i| entry.* = .{
        .id = try arena.print("1786460757753-{d:0>4}", .{i}),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = if (i == 0) unreadable else try arena.dupe(u8, spawn),
        .finish_data = null,
        .seq = i + 1,
    };
    var refused: std.ArrayList(Unread) = .empty;
    defer {
        for (refused.items) |child| child.deinit(alloc);
        refused.deinit(alloc);
    }
    try std.testing.expectError(error.StateTooLarge, registryFromChildren(alloc, "1786460757753-parent", more, &refused));
}

test "a spawn line saves what the profile set only when there is something to save, and reads it back only as fx wrote it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{ "read_file", "!shell" }, .mcp_servers = &.{"github"} };

    // A spawn without a block is written as it was before blocks.
    const plain = try spawnData(arena, "reviewer", &fingerprint, "main", .final, .parent, null, null, null);
    try std.testing.expect(std.mem.find(u8, plain, started_with_mod.key) == null);
    // One with a block ends with it, and nothing else of the line changes.
    const saved = try spawnData(arena, "reviewer", &fingerprint, "reviewer", .final, .parent, null, started, null);
    try std.testing.expect(std.mem.endsWith(u8, saved, ",\"started_with\":{\"v\":1,\"from\":\"home\",\"permission_mode\":\"auto\",\"tools\":[\"read_file\",\"!shell\"],\"mcp_servers\":[\"github\"]}}"));
    // The line stays JSON that a reader built before blocks takes, and the
    // fingerprint and name it needs are where they were.
    const Older = struct { agent: ?[]const u8 = null, fingerprint: []const u8, profile: ?[]const u8 = null, report: ?[]const u8 = null };
    const older = try std.json.parseFromSliceLeaky(Older, arena, saved, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("reviewer", older.agent.?);
    try std.testing.expectEqualStrings("reviewer", older.profile.?);
    try std.testing.expectEqualStrings(&fingerprint, older.fingerprint);

    const cases = [_]struct { spawn: []const u8, kept: ?started_with_mod.StartedWith }{
        .{ .spawn = saved, .kept = started },
        // From before blocks, and a child that started in no profile.
        .{ .spawn = plain, .kept = null },
        // Not what fx writes: a version it does not know, a repository's
        // profile with a mode, and a block with no profile named beside it.
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":2,\"from\":\"home\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":1,\"from\":\"project\",\"permission_mode\":\"yolo\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"started_with\":{\"v\":1,\"from\":\"home\"}}", .kept = null },
        // A repeated key, in the block or in a field fx does not read, is data
        // that does not parse: the child loads, and its block is not believed.
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":1,\"from\":\"home\",\"from\":\"home\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"extra\":1,\"extra\":2,\"started_with\":{\"v\":1,\"from\":\"home\"}}", .kept = null },
    };
    for (cases) |case| {
        const entry: session_adapter.Child = .{
            .id = try arena.dupe(u8, "1786460757753-0001"),
            .work_id = try arena.dupe(u8, "work"),
            .open = false,
            .outcome = .ok,
            .spawn_data = try arena.dupe(u8, case.spawn),
            .finish_data = null,
            .seq = 1,
        };
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        if (case.kept) |expected| {
            try std.testing.expect(started_with_mod.eql(expected, child.started_with.?));
        } else try std.testing.expect(child.started_with == null);
    }

    // A repeated key in a field fx reads fails the child's load, as it did
    // before blocks, so the fallback to the profile's name does not cover it.
    const repeated: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0002"),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"profile\":\"r\"}"),
        .finish_data = null,
        .seq = 1,
    };
    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, repeated));

    // A block from the retired `mod` source fails closed so a resumed child
    // never drops its saved restrictions and reloads a same-named workspace
    // profile; sibling children stay in the registry and it goes to `unread`.
    const retired_mod: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0003"),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":1,\"from\":\"mod\",\"mod\":\"alpha\",\"tools\":[\"read_file\"]}}"),
        .finish_data = null,
        .seq = 1,
    };
    const sibling: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0004"),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, saved),
        .finish_data = null,
        .seq = 2,
    };
    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, retired_mod));
    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var reg = try registryFromChildren(alloc, "parent", &.{ retired_mod, sibling }, &unread);
    defer reg.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), reg.children.len);
    try std.testing.expectEqualStrings(sibling.id, reg.children[0].id);
    try std.testing.expectEqual(@as(usize, 1), unread.items.len);
    try std.testing.expectEqualStrings(retired_mod.id, unread.items[0].id);

    // A block over its budget is left out of the line, not cut.
    var long: [40][]const u8 = undefined;
    for (&long, 0..) |*slot, index| slot.* = try arena.print("{s}{d}", .{ text_utils.repeat("t", 90), index });
    const too_big = try spawnData(arena, "reviewer", &fingerprint, "reviewer", .final, .parent, null, .{ .source = .home, .tools = &long }, null);
    try std.testing.expect(std.mem.find(u8, too_big, started_with_mod.key) == null);
    try std.testing.expect(too_big.len < 400);
}

test "a v2 child keeps what its profile set after a reopen, on each of its spawn lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .yolo, .tools = &.{"read_file"} };
    const saved_id = "1786460757753-new";
    const named_id = "1786460757753-old";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var first = try testWork(alloc, "work-1", 0x11);
        defer first.deinit(alloc);
        try registry.appendPersistent(alloc, saved_id, "reviewer", "", first);
        // A block belongs to a profile that is named, and is set once.
        try std.testing.expectError(error.InvalidState, registry.setStartedWith(alloc, saved_id, started));
        try registry.setProfile(alloc, saved_id, "reviewer");
        try registry.setStartedWith(alloc, saved_id, started);
        try std.testing.expectError(error.InvalidState, registry.setStartedWith(alloc, saved_id, started));
        // A child that saved only its profile's name, as the build before this did.
        var second = try testWork(alloc, "work-2", 0x22);
        defer second.deinit(alloc);
        try registry.appendPersistent(alloc, named_id, "older", "", second);
        try registry.setProfile(alloc, named_id, "older");
        var copy = try registry.children[0].clone(alloc);
        defer copy.deinit(alloc);
        try std.testing.expect(started_with_mod.eql(started, copy.started_with.?));
        try state_store.save(alloc, registry);
        try registry.finish(alloc, saved_id, "work-1", .completed, null);
        try registry.finish(alloc, named_id, "work-2", .completed, null);
        try state_store.save(alloc, registry);
    }
    parent.close();
    parent_open = false;

    // Reopened, and then given more work, which writes each child's spawn
    // line again: the block is on that line too.
    for (0..2) |round| {
        const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
        defer reopened.close();
        var children = V2Children.init(alloc, reopened, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), registry.children.len);
        const kept = registry.findById(saved_id).?;
        try std.testing.expectEqualStrings("reviewer", kept.profile.?);
        try std.testing.expect(started_with_mod.eql(started, kept.started_with.?));
        const named = registry.findById(named_id).?;
        try std.testing.expectEqualStrings("older", named.profile.?);
        try std.testing.expect(named.started_with == null);
        if (round == 1) break;
        var more = try testWork(alloc, "work-3", 0x33);
        defer more.deinit(alloc);
        _ = try registry.startPersistentWork(alloc, "reviewer", null, more);
        var more_named = try testWork(alloc, "work-4", 0x44);
        defer more_named.deinit(alloc);
        _ = try registry.startPersistentWork(alloc, "older", null, more_named);
        try state_store.save(alloc, registry);
        try registry.finish(alloc, saved_id, "work-3", .completed, null);
        try registry.finish(alloc, named_id, "work-4", .completed, null);
        try state_store.save(alloc, registry);
    }
}

test "a fork's copy of a child carries what its profile set, byte for byte (D97)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{"read_file"} };
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const spawn = try spawnData(arena, "helper", &fingerprint, "reviewer", .final, .parent, null, started, null);
    const entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(spawn),
        .finish_data = null,
        .seq = 9,
    };
    const copy = try forkCopy(arena, entry);
    try std.testing.expectEqualStrings(spawn, copy.spawn_data.?);
    const folded: session_adapter.Child = .{ .id = @constCast(copy.id), .work_id = @constCast(copy.work_id), .open = false, .outcome = copy.outcome, .spawn_data = @constCast(copy.spawn_data.?), .finish_data = @constCast(copy.finish_data.?), .seq = 1 };
    var child = try childFromFolded(std.testing.allocator, folded);
    defer child.deinit(std.testing.allocator);
    try std.testing.expect(started_with_mod.eql(started, child.started_with.?));
}

test "a v2 child keeps the profile it started in after a reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const child_id = "1786460757753-kid";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var work = try testWork(alloc, "work-1", 0x11);
        defer work.deinit(alloc);
        try registry.appendPersistent(alloc, child_id, "reviewer", "", work);
        try std.testing.expectError(error.InvalidState, registry.setProfile(alloc, child_id, "Bad Name"));
        try registry.setProfile(alloc, child_id, "reviewer");
        try std.testing.expectError(error.InvalidState, registry.setProfile(alloc, child_id, "other"));
        var copy = try registry.children[0].clone(alloc);
        defer copy.deinit(alloc);
        try std.testing.expectEqualStrings("reviewer", copy.profile.?);
        try state_store.save(alloc, registry);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("reviewer", registry.children[0].profile.?);
}

test "child_state JSON writers return OutOfMemory instead of WriteFailed on writer OOM" {
    const alloc = testing_allocator.no_resize;
    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = null,
        .finish_data = @constCast("{\"failure\":\"boom\"}"),
        .seq = 1,
    };
    const cases = [_]enum { omitting_nulls, stringify_alloc, finish_data, fork_copy }{
        .omitting_nulls,
        .stringify_alloc,
        .finish_data,
        .fork_copy,
    };
    for (cases) |kind| {
        var saw_oom = false;
        var fail_index: usize = 0;
        while (fail_index < 16) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
            var arena_state = std.heap.ArenaAllocator.init(failing.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const err: anyerror = switch (kind) {
                .omitting_nulls => if (stringifyOmittingNulls(arena, .{ .agent = "alpha", .replaces = "work-0" })) |_| break else |e| e,
                .stringify_alloc => if (stringifyAlloc(arena, .{ .agent = "alpha", .purpose = "work" })) |_| break else |e| e,
                .finish_data => if (finishData(arena, "boom", true, .{ .started_by = .user, .cause = .fx_quit }, null)) |_| break else |e| e,
                .fork_copy => if (forkCopy(arena, folded)) |_| break else |e| e,
            };
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
        try std.testing.expect(saw_oom);
    }
}

test "V2Children.closedName returns OutOfMemory on parse OOM and null on invalid spawn data" {
    var tp: TestParent = undefined;
    try tp.init(std.testing.allocator);
    defer tp.deinit();

    const good_id = "1786460757753-kid1";
    const bad_id = "1786460757753-kid2";
    const valid_spawn =
        "{\"agent\":\"reviewer\",\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"purpose\":\"a\\nb\"}";
    // session_manager validates child_spawned.data as JSON on write, so broken
    // JSON syntax cannot reach closedName; "{}" names no agent.
    try tp.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = good_id, .work_id = "w1", .data = valid_spawn } },
        .{ .finished = .{ .child = good_id, .work_id = "w1", .outcome = .cancelled, .data = "{\"closed\":true}" } },
        .{ .spawned = .{ .child = bad_id, .work_id = "w2", .data = "{}" } },
        .{ .finished = .{ .child = bad_id, .work_id = "w2", .outcome = .cancelled, .data = "{\"closed\":true}" } },
    });

    const Check = struct {
        fn run(a: Allocator, children: *V2Children, child_id: []const u8) !void {
            const name = (try children.closedName(a, child_id)) orelse return error.TestUnexpectedResult;
            defer a.free(name);
            try std.testing.expectEqualStrings("reviewer", name);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{ &tp.children, good_id });

    try std.testing.expectEqual(@as(?[]u8, null), try tp.children.closedName(std.testing.allocator, bad_id));
}

test "a closed child's name reads as the name it goes by, beside a field this fx cannot read" {
    var tp: TestParent = undefined;
    try tp.init(std.testing.allocator);
    defer tp.deinit();
    const fingerprint = "\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\"";
    // The name it goes by, beside a fingerprint and a root request that are
    // not what this fx reads; and a name that is no agent name, which a
    // report would show raw.
    const cases = [_]struct { id: []const u8, spawn: []const u8, name: ?[]const u8 }{
        .{ .id = "1786460757753-kid1", .spawn = "{\"agent\":\"reviewer\",\"fingerprint\":7}", .name = "reviewer" },
        .{ .id = "1786460757753-kid2", .spawn = "{\"agent\":\"reviewer\"," ++ fingerprint ++ ",\"root_user_messages\":[7]}", .name = "reviewer" },
        .{ .id = "1786460757753-kid3", .spawn = "{\"agent\":\"a\\u001b[31m\"," ++ fingerprint ++ "}", .name = null },
    };
    for (cases) |case| try tp.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = case.id, .work_id = "w1", .data = case.spawn } },
        .{ .finished = .{ .child = case.id, .work_id = "w1", .outcome = .ok, .data = "{\"closed\":true}" } },
    });
    for (cases) |case| {
        const name = try tp.children.closedName(std.testing.allocator, case.id);
        defer if (name) |text| std.testing.allocator.free(text);
        try expectSameName(case.name, name);
    }
}

test "childFromFolded returns OutOfMemory on parse OOM and InvalidState on malformed JSON" {
    const alloc = testing_allocator.no_resize;
    const valid_spawn =
        "{\"agent\":\"reviewer\",\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"purpose\":\"a\\nb\"}";
    const plain_spawn =
        "{\"agent\":\"reviewer\",\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\"}";
    const escaped_finish = "{\"failure\":\"c\\nd\"}";

    const Check = struct {
        fn run(a: Allocator, entry: session_adapter.Child) !void {
            var child = try childFromFolded(a, entry);
            child.deinit(a);
        }
    };

    try std.testing.checkAllAllocationFailures(alloc, Check.run, .{session_adapter.Child{
        .id = @constCast("1786460757753-kid1"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = @constCast(valid_spawn),
        .finish_data = @constCast(escaped_finish),
        .seq = 1,
    }});

    try std.testing.checkAllAllocationFailures(alloc, Check.run, .{session_adapter.Child{
        .id = @constCast("1786460757753-kid2"),
        .work_id = @constCast("w2"),
        .open = false,
        .outcome = .failed,
        .spawn_data = @constCast(plain_spawn),
        .finish_data = @constCast(escaped_finish),
        .seq = 2,
    }});

    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, .{
        .id = @constCast("1786460757753-bad1"),
        .work_id = @constCast("w3"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast("{not json"),
        .finish_data = null,
        .seq = 3,
    }));
    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, .{
        .id = @constCast("1786460757753-bad2"),
        .work_id = @constCast("w4"),
        .open = false,
        .outcome = .failed,
        .spawn_data = @constCast(plain_spawn),
        .finish_data = @constCast("{not json"),
        .seq = 4,
    }));
}
const ChildSettingsFuzzModel = struct {
    carried_model: ?[]const u8 = null,
    carried_effort: ?types.ReasoningEffort = null,
    active_model: ?[]const u8 = null,
    active_effort: ?types.ReasoningEffort = null,
    joined_model: ?[]const u8 = null,
    joined_effort: ?types.ReasoningEffort = null,
    waiting_model: ?[]const u8 = null,
    waiting_effort: ?types.ReasoningEffort = null,
    model_by_person: bool = false,
    effort_by_person: bool = false,
    fn clearPending(self: *ChildSettingsFuzzModel) void {
        self.carried_model = null;
        self.carried_effort = null;
        self.active_model = null;
        self.active_effort = null;
        self.joined_model = null;
        self.joined_effort = null;
        self.waiting_model = null;
        self.waiting_effort = null;
    }
};
fn childSettingsFuzzClear(alloc: Allocator, slot: *?ChildSettings) void {
    if (slot.*) |*value| value.deinit(alloc);
    slot.* = null;
}
fn childSettingsFuzzMerge(alloc: Allocator, slot: *?ChildSettings, incoming: ChildSettings) void {
    if (slot.*) |*current| {
        var copy = incoming;
        current.mergeOwned(alloc, &copy);
        if (copy.model) |value| alloc.free(value);
    } else slot.* = incoming;
}
fn childSettingsFuzzEffective(
    alloc: Allocator,
    saved: *const session_codec.DurableSessionPreferences,
    choices: session_adapter.ChildChoice,
    carried: ?*const ChildSettings,
    active: ?*const ChildSettings,
    joined: ?*const ChildSettings,
    waiting: ?*const ChildSettings,
) !session_codec.DurableSessionPreferences {
    var result = try saved.dupe(alloc);
    errdefer result.deinit(alloc);
    if (carried) |value| _ = try value.apply(alloc, &result, choices);
    if (active) |value| _ = try value.apply(alloc, &result, choices);
    if (joined) |value| _ = try value.apply(alloc, &result, choices);
    if (waiting) |value| _ = try value.apply(alloc, &result, choices);
    return result;
}
fn checkChildSettingsFuzz(
    alloc: Allocator,
    saved: *const session_codec.DurableSessionPreferences,
    choices: session_adapter.ChildChoice,
    carried: ?*const ChildSettings,
    active: ?*const ChildSettings,
    joined: ?*const ChildSettings,
    waiting: ?*const ChildSettings,
    model: ChildSettingsFuzzModel,
) !void {
    var actual = try childSettingsFuzzEffective(alloc, saved, choices, carried, active, joined, waiting);
    defer actual.deinit(alloc);
    const want_model = if (model.model_by_person)
        saved.model
    else
        model.waiting_model orelse model.joined_model orelse model.active_model orelse model.carried_model orelse saved.model;
    const want_effort = if (model.effort_by_person)
        saved.effort
    else
        model.waiting_effort orelse model.joined_effort orelse model.active_effort orelse model.carried_effort orelse saved.effort;
    try std.testing.expectEqualStrings(want_model, actual.model);
    try std.testing.expect(actual.effort.eql(want_effort));
}
test "child settings keep the person's choice and the newest message, and lost settings do not return" {
    try std.testing.fuzz({}, fuzzChildSettings, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00\x01\x00\x00",
            "\x00\x01\x01\x01\x01\x00\x02\x02\x04\x01\x03\x01",
            "\x00\x02\x03\x03\x03\x02\x02\x02\x04\x03\x05\x00\x01\x01\x07\x00",
        }) ++ @import("fuzz_corpus").subagent_child_settings.*),
    });
}
test "every saved input of the subagent_child_settings fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_child_settings, child_settings_fuzz_bytes);
}
const child_settings_fuzz_bytes = 64;
fn fuzzChildSettings(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [child_settings_fuzz_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    const bytes = buffer[0..len];
    const models = [_][]const u8{ "m0", "m1", "m2", "m3", "m4", "m5", "m6", "m7" };
    const efforts = [_]types.ReasoningEffort{
        .auto,
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("medium"),
        types.ReasoningEffort.literal("high"),
    };
    var saved: session_codec.DurableSessionPreferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, "saved"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer saved.deinit(alloc);
    var choices = session_adapter.ChildChoice{};
    var carried: ?ChildSettings = null;
    defer childSettingsFuzzClear(alloc, &carried);
    var active: ?ChildSettings = null;
    defer childSettingsFuzzClear(alloc, &active);
    var joined: ?ChildSettings = null;
    defer childSettingsFuzzClear(alloc, &joined);
    var waiting: ?ChildSettings = null;
    defer childSettingsFuzzClear(alloc, &waiting);
    var model = ChildSettingsFuzzModel{};
    var at: usize = 0;
    while (at < bytes.len) {
        const op = bytes[at] % 9;
        at += 1;
        if (op <= 2) {
            const flags = 1 + (if (at < bytes.len) bytes[at] % 3 else 0);
            if (at < bytes.len) at += 1;
            const model_index = if (at < bytes.len) bytes[at] % models.len else 0;
            if (at < bytes.len) at += 1;
            const effort_index = if (at < bytes.len) bytes[at] % efforts.len else 0;
            if (at < bytes.len) at += 1;
            const incoming = ChildSettings{
                .model = if (flags & 1 != 0) try alloc.dupe(u8, models[model_index]) else null,
                .effort = if (flags & 2 != 0) efforts[effort_index] else null,
            };
            switch (op) {
                0 => {
                    childSettingsFuzzMerge(alloc, &active, incoming);
                    if (incoming.model != null) model.active_model = models[model_index];
                    if (incoming.effort != null) model.active_effort = efforts[effort_index];
                },
                1 => {
                    childSettingsFuzzMerge(alloc, &joined, incoming);
                    if (incoming.model != null) model.joined_model = models[model_index];
                    if (incoming.effort != null) model.joined_effort = efforts[effort_index];
                },
                else => {
                    childSettingsFuzzMerge(alloc, &waiting, incoming);
                    if (incoming.model != null) model.waiting_model = models[model_index];
                    if (incoming.effort != null) model.waiting_effort = efforts[effort_index];
                },
            }
        } else switch (op) {
            3 => {
                const bits = if (at < bytes.len) bytes[at] else 1;
                if (at < bytes.len) at += 1;
                if (bits & 1 != 0) {
                    choices.model_by_person = true;
                    model.model_by_person = true;
                }
                if (bits & 2 != 0) {
                    choices.effort_by_person = true;
                    model.effort_by_person = true;
                }
            },
            4 => {},
            5 => {
                const next = try childSettingsFuzzEffective(alloc, &saved, choices, ptrOpt(&carried), ptrOpt(&active), ptrOpt(&joined), ptrOpt(&waiting));
                var old = saved;
                saved = next;
                old.deinit(alloc);
                childSettingsFuzzClear(alloc, &carried);
                childSettingsFuzzClear(alloc, &active);
                childSettingsFuzzClear(alloc, &joined);
                childSettingsFuzzClear(alloc, &waiting);
                model.clearPending();
            },
            6 => {
                // A stop or failed start drops own settings; carried goes under newer joined settings.
                childSettingsFuzzClear(alloc, &waiting);
                model.waiting_model = null;
                model.waiting_effort = null;
                if (carried) |value| {
                    if (joined != null) {
                        try joined.?.fillMissingFrom(alloc, &value);
                        childSettingsFuzzClear(alloc, &carried);
                    } else {
                        joined = value;
                        carried = null;
                    }
                    if (model.joined_model == null) model.joined_model = if (model.carried_model) |m| m else model.joined_model;
                    if (model.joined_effort == null) model.joined_effort = model.carried_effort;
                }
                model.carried_model = null;
                model.carried_effort = null;
                childSettingsFuzzClear(alloc, &carried);
                childSettingsFuzzClear(alloc, &active);
                model.active_model = null;
                model.active_effort = null;
            },
            7 => {
                childSettingsFuzzClear(alloc, &carried);
                childSettingsFuzzClear(alloc, &active);
                childSettingsFuzzClear(alloc, &joined);
                childSettingsFuzzClear(alloc, &waiting);
                model.clearPending();
            },
            else => {
                // A work starts: joined moves to carried, own settings stay.
                childSettingsFuzzClear(alloc, &carried);
                carried = joined;
                joined = null;
                model.carried_model = model.joined_model;
                model.carried_effort = model.joined_effort;
                model.joined_model = null;
                model.joined_effort = null;
            },
        }
        try checkChildSettingsFuzz(alloc, &saved, choices, ptrOpt(&carried), ptrOpt(&active), ptrOpt(&joined), ptrOpt(&waiting), model);
    }
    try checkChildSettingsFuzz(alloc, &saved, choices, ptrOpt(&carried), ptrOpt(&active), ptrOpt(&joined), ptrOpt(&waiting), model);
}
fn ptrOpt(slot: *const ?ChildSettings) ?*const ChildSettings {
    if (slot.*) |*value| return value;
    return null;
}
