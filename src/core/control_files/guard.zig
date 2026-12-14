//! The one owner of the guard's state in this process: the accepted state of each control file, what is held or
//! waiting for the person's answer, and the agent activity since the last check. One instance per process, because
//! one process has one profile folder and every agent, loader and person step in it must agree (`RULES.md` R1.8).
//! Every decision comes from `plan.zig`; this file reads, carries out, and reports
//! (`tests/tla/control_files/ControlGuard.tla`).

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const text_utils = @import("../shared/text_utils.zig");
const items = @import("items.zig");
const keys = @import("keys.zig");
const observe = @import("observe.zig");
const compare = @import("compare.zig");
const plan = @import("plan.zig");
const put_back = @import("put_back.zig");
const meet = @import("meet.zig");
const record = @import("record.zig");
const run_id = @import("run_id.zig");
const live_runs = @import("live_runs.zig");
const live_answer = @import("live_answer.zig");

const Allocator = std.mem.Allocator;
const Item = items.Item;
const item_count = items.all.len;

pub const NoticeAction = enum { put_back, ignored, held, narrowed };

/// One line the person sees. Strings belong to the arena the caller passed.
pub const Notice = struct {
    action: NoticeAction,
    item: Item,
    /// The absolute path of the control file.
    file: []const u8,
    /// The guarded keys that changed, for a settings file.
    keys: []const []const u8 = &.{},
    /// The absolute path of the changed copy fx kept, for a put-back.
    held_copy: ?[]const u8 = null,
    text: []const u8,
};

/// A change only the person may keep. Strings belong to the arena the caller passed.
pub const Question = struct {
    id: u32,
    item: Item,
    /// The question itself, naming the file and the keys that changed.
    label: []const u8,
    /// Two lines, split by a line break: where the change came from, and what the second choice does.
    detail: []const u8 = "",
    /// A start could not tell who changed the item: the choices are Keep this change and Not now, and Not now writes
    /// nothing.
    uncertain: bool = false,
};

pub const Outcome = struct {
    notices: []const Notice = &.{},
    questions: []const Question = &.{},
    /// What fx applied from a file whose accepted state changed, or which fx wrote back or held, since the last check:
    /// the surface derives it again (`items.Applied`).
    reapply: items.AppliedSet = .empty,
    /// What of `reapply` the person's own "keep" changed.
    person_kept: items.AppliedSet = .empty,
};

/// A narrowing of the configured permission rules was taken while fx runs. fx cannot swap the rules a running session
/// copied into its checks, so until fx starts again no configured allow rule lets an action through: the narrower
/// rules apply at once, and so do all the others' asks and reviews (`RULES.md` R4.3).
var allow_rules_paused = std.atomic.Value(bool).init(false);

pub fn allowRulesPaused() bool {
    return allow_rules_paused.load(.acquire);
}

/// At the guard's stop: the next run reads the accepted rules at its start.
pub fn resumeAllowRules() void {
    allow_rules_paused.store(false, .release);
    actions_need_person.store(false, .release);
    hooks_load_pending.store(false, .release);
    requests_held.store(false, .release);
}

/// A start could not tell which place to send prompts the person chose (`meet.Narrower.holds_requests`). fx reads its
/// provider once, at the start, and the narrower settings name none, so their default, the Gateway, may be one the
/// person never allowed: no model request goes out for the rest of this run, even after the person answers. The
/// answer is saved, and the next start uses it.
var requests_held = std.atomic.Value(bool).init(false);

pub fn requestsHeld() bool {
    return requests_held.load(.acquire);
}

/// Tests only: sets what a held start sets, so callers' handling of it can be tested alone.
pub fn setRequestsHeldForTest(value: bool) void {
    if (!@import("builtin").is_test) @compileError("tests only");
    requests_held.store(value, .release);
}

/// A start could not tell which state of a hook item, or of the permission rules, the person accepted, and the person
/// has not decided yet: every action needs their approval, so no action evades a hook that fx may not load.
var actions_need_person = std.atomic.Value(bool).init(false);

/// The person's answer changed what fx applies from a hook item, and the hooks are not loaded from the accepted state
/// yet: actions stay held until the surface's re-apply loaded them (`hooksLoaded`), so no action runs between an answer
/// that lifts a start's hold and the hooks it now has (`tests/tla/control_files/ControlGuard.tla`
/// KeptHooksGuardActions).
var hooks_load_pending = std.atomic.Value(bool).init(false);

pub fn actionsNeedPerson() bool {
    return actions_need_person.load(.acquire) or hooks_load_pending.load(.acquire);
}

/// The surface loaded the hooks from the accepted state after an answer: the answer's hold, if any, ends.
pub fn hooksLoaded() void {
    if (hooks_load_pending.swap(false, .acq_rel)) debug_trace.logf("control_files", "hooks loaded after the answer: actions go on", .{});
}

/// Tests only: sets what a held start sets, so callers' handling of it can be tested alone.
pub fn setActionsNeedPersonForTest(value: bool) void {
    if (!@import("builtin").is_test) @compileError("tests only");
    actions_need_person.store(value, .release);
}

fn noteNarrowingTaken(item: Item, changed_keys: []const []const u8) void {
    if (!items.appliedBy(item, changed_keys).contains(.permission_rules)) return;
    if (!allow_rules_paused.swap(true, .acq_rel)) debug_trace.logf("control_files", "allow rules paused: the permission rules narrowed outside this session", .{});
}

const State = enum { accepted, held, asking };

/// The two versions of an item a start could not choose between.
const Uncertain = struct {
    /// The record's version: what the record keeps for the next start, so it asks again.
    record: observe.Observation,
    /// `record` holds the record's fingerprints (`record.fingerprint`), as read from disk, not a live run's entries.
    record_fingerprinted: bool = false,
    /// The disk's version at the start: the file stays as it is, and a put-back restores it.
    disk: observe.Observation,

    fn deinit(self: *Uncertain) void {
        self.record.deinit();
        self.disk.deinit();
    }
};

const Slot = struct {
    path: []u8,
    /// `path` with its folder resolved, as a loader that resolved its own folder names it.
    real_path: []u8,
    accepted: ?observe.Observation = null,
    /// Bumped each time `accepted` is set, so a run publishes its answer again only when one changed.
    accepted_changes: u64 = 0,
    state: State = .accepted,
    /// What fx found while the item is held or asked about, so the same change is reported once.
    pending: ?observe.Observation = null,
    question_id: u32 = 0,
    /// A load's check saw the file move since the last full check: loaders use the accepted state until a full check
    /// plans the change.
    stale: bool = false,
    /// For mods: the names held until the person keeps them. Owned.
    held_mods: std.ArrayList([]u8) = .empty,
    /// A load held a mod whose files changed, in this window: the next full check reads the mods whole, trees too, and
    /// plans the change in the window the load found it in, even when the mods folder itself did not change, as when
    /// a tree is rewritten in place, and even when that check runs inside the agent's next step.
    held_unplanned: ?plan.Window = null,
    /// The start served what the record and the disk both allow, which drops a guard, until the person decides.
    blocks_actions: bool = false,
    /// The start's narrower state of this item names no place to send prompts that both versions allow: this run
    /// sends no model request (`requests_held`), whatever the person answers, since fx picks its provider once.
    holds_requests: bool = false,
    /// A start that could not tell who changed this item (an unclean exit, or another run alive) holds it until the
    /// person keeps the disk's version. Loaders use what both versions allow (`accepted`), in memory only: fx never
    /// writes that state, and a put-back restores the disk as it was at the start (`RULES.md` R3.8).
    uncertain: ?Uncertain = null,
    /// A person's step wrote this undecided item: the next full check says why its change does not apply yet.
    person_write_deferred: bool = false,
    /// What the person's last step wrote, until a check takes it. Guarded by `Guard.person_mutex`, not the guard's.
    person_write: ?PersonWrite = null,

    fn deinit(self: *Slot, gpa: Allocator) void {
        self.clearUncertain();
        if (self.person_write) |*written| written.deinit();
        gpa.free(self.real_path);
        gpa.free(self.path);
        if (self.accepted) |*value| value.deinit();
        if (self.pending) |*value| value.deinit();
        for (self.held_mods.items) |name| gpa.free(name);
        self.held_mods.deinit(gpa);
    }

    fn names(self: *const Slot, path: []const u8) bool {
        return std.mem.eql(u8, path, self.path) or std.mem.eql(u8, path, self.real_path);
    }

    /// The form of this tree item's folder that `path` lies in, or null.
    fn rootOf(self: *const Slot, path: []const u8) ?[]const u8 {
        if (isInside(self.path, path)) return self.path;
        if (isInside(self.real_path, path)) return self.real_path;
        return null;
    }

    fn replaceAccepted(self: *Slot, value: observe.Observation) void {
        if (self.accepted) |*old| old.deinit();
        self.accepted = value;
        self.accepted_changes +%= 1;
    }

    fn clearUncertain(self: *Slot) void {
        if (self.uncertain) |*value| value.deinit();
        self.uncertain = null;
    }

    fn clearPending(self: *Slot, gpa: Allocator) void {
        if (self.pending) |*value| value.deinit();
        self.pending = null;
        self.state = .accepted;
        for (self.held_mods.items) |name| gpa.free(name);
        self.held_mods.clearRetainingCapacity();
    }
};

pub const Config = struct {
    surface: plan.Surface,
    writers: put_back.Writers = .{},
    /// The profile root (`~/.fx` or `$FX_HOME`), resolved.
    profile_root: []const u8,
    home: []const u8,
    fx_home_set: bool = false,
    /// Tests only: the start does not look for other live runs, as one unit test process holds many guards.
    alone: bool = false,
};

/// Why a start that found an older live run of its profile did not take its answer, and which run it asked.
pub const UnsurePeer = struct {
    pid: std.posix.pid_t,
    why: live_answer.Unsure,
};

/// Agent tool steps begun in this process. A step bumps it before it runs.
var agent_steps = std.atomic.Value(u64).init(0);
/// Agent tool steps running now. A check while one runs, as a loader's in the middle of a step, keeps the window the
/// agent's (`tests/tla/control_files/ControlGuard.tla` mutant-no-step-counter).
var agent_steps_running = std.atomic.Value(u32).init(0);

/// What a person's step wrote, handed over by the writer that wrote it (`accept`).
pub const Written = union(enum) {
    /// The whole file as the step wrote it, or null when the step removed it.
    file: ?[]const u8,
    /// The mod whose links the step changed. fx reads its two links right after the step, on the step's thread.
    mod: []const u8,
};

/// What one person's step wrote, waiting for the guard to take it. Owns its memory.
const PersonWrite = struct {
    observation: observe.Observation,
    /// For mods: the link names the step covered, present or not. Owned by the observation's arena.
    rels: []const []const u8 = &.{},

    fn deinit(self: *PersonWrite) void {
        self.observation.deinit();
    }
};

pub fn noteAgentStep() void {
    _ = agent_steps_running.fetchAdd(1, .seq_cst);
    _ = agent_steps.fetchAdd(1, .seq_cst);
}

pub fn noteAgentStepEnd() void {
    var running = agent_steps_running.load(.seq_cst);
    while (running > 0) running = agent_steps_running.cmpxchgWeak(running, running - 1, .seq_cst, .seq_cst) orelse return;
}

pub const Guard = struct {
    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    /// Guards each slot's `person_write`. A person's step takes it under its file's writer lock and takes nothing
    /// else, so it never waits on a check, and a check (guard mutex, then this) never waits on a writer lock here.
    person_mutex: std.Io.Mutex = .init,
    config: Config,
    profile_root: []u8,
    home: []u8,
    record_folder: []u8,
    slots: [item_count]Slot,
    started: bool = false,
    /// This process's run, which names its marker and its claim to write the record.
    run: run_id.RunId,
    /// This run holds the claim to write `accepted.json`; a run that does not tries again at each check.
    writer: bool = false,
    /// Another run lived when this one started, as a nested fx in an agent's terminal does: this run never writes the
    /// record and never marks a clean exit, so nothing it accepted becomes the next start's baseline
    /// (`tests/tla/control_files/RecordWriter.tla` writer-mutant-secondary-writes).
    secondary: bool = false,
    marker: ?[]u8 = null,
    /// The run has not written its marker or the record yet. A run with no agent step has nothing of the agent's to
    /// judge at the next start, so it writes neither until its first agent step, or a change it holds, needs them: a
    /// run that only reads, as `fx status` or a TUI that only ran commands, leaves the profile as it was. Changed only
    /// under the guard's mutex; read without it to skip the lock once it is false.
    marker_deferred: std.atomic.Value(bool) = .init(true),
    /// Startup found a run that did not end cleanly; its markers go once nothing is held.
    unclean_past: bool = false,
    /// The window of the start's look, and the agent counters then: a mod tree the start did not walk is judged in it
    /// while no agent step ran since.
    start_window: plan.Window = .after_clean_exit,
    start_steps: u64 = 0,
    start_child_starts: u64 = 0,
    /// The mods whose tree digest the start took from the record without walking the tree. Owned.
    unverified_mods: std.ArrayList([]u8) = .empty,
    seen_steps: u64 = 0,
    seen_child_starts: u64 = 0,
    children_alive_at_check: bool = false,
    held_sequence: u32 = 0,
    /// A load's check took a change in memory; the next full check saves the record.
    record_dirty: bool = false,
    next_question_id: u32 = 1,
    /// Notices from checks a loader ran, which has no place to show them; the next `check` returns them. Owned.
    kept_notices: std.heap.ArenaAllocator,
    kept: std.ArrayList(Notice) = .empty,
    /// The items those checks changed, for the next `check` to report.
    kept_reapply: items.AppliedSet = .empty,
    /// The profile root as a real path, which a live run's answer names. Owned.
    profile_real: []u8,
    /// What this run answers a run that starts beside it: the accepted state after the last look.
    published: live_answer.Published = .{},
    /// The slots' `accepted_changes` and `person_writes` when the answer was last published; null before the first.
    published_changes: ?u64 = null,
    /// Bumped each time a person's step hands the guard what it wrote, so the answer is published again.
    person_writes: std.atomic.Value(u64) = .init(0),
    server: ?*live_answer.Server = null,
    /// The start found an older live run of this profile and could not take its answer: every item was compared with
    /// nothing accepted (`tests/tla/control_files/AskLiveRun.tla` ask-mutant-unsure-uses-disk).
    unsure_peer: ?UnsurePeer = null,

    pub fn init(gpa: Allocator, config: Config) !*Guard {
        const self = try gpa.create(Guard);
        errdefer gpa.destroy(self);
        const profile_root = try gpa.dupe(u8, config.profile_root);
        errdefer gpa.free(profile_root);
        const home = try gpa.dupe(u8, config.home);
        errdefer gpa.free(home);
        const record_folder = try record.folder(gpa, profile_root);
        errdefer gpa.free(record_folder);
        const profile_real = io_mod.realpathAlloc(gpa, profile_root) catch try gpa.dupe(u8, profile_root);
        errdefer gpa.free(profile_real);
        var slots: [item_count]Slot = undefined;
        var made: usize = 0;
        errdefer for (slots[0..made]) |*slot| slot.deinit(gpa);
        for (items.all, 0..) |item, index| {
            const path = try items.path(gpa, item, profile_root, home);
            errdefer gpa.free(path);
            slots[index] = .{ .path = path, .real_path = try resolvedFolder(gpa, path) };
            made += 1;
        }
        self.* = .{
            .gpa = gpa,
            .config = config,
            .profile_root = profile_root,
            .home = home,
            .record_folder = record_folder,
            .slots = slots,
            .run = run_id.current(),
            .kept_notices = .init(gpa),
            .profile_real = profile_real,
        };
        self.config.profile_root = profile_root;
        self.config.home = home;
        return self;
    }

    /// Ends the guard. A run with no agent-owned process alive is a clean exit: its marker goes.
    pub fn deinit(self: *Guard) void {
        const gpa = self.gpa;
        // First, so no run that starts now takes this run's answer while it ends.
        if (self.server) |server| server.stop();
        self.server = null;
        if (self.started) {
            // The exit is clean only when no agent process lives and every file is as accepted: a change fx did not
            // see yet makes the next start ask (`tests/tla/control_files/ControlGuard.tla` mutant-stop-no-compare).
            const clean = !self.secondary and process_group.liveAgentChildren() == 0 and self.allAsAccepted();
            // A run that took no agent step has written neither yet. When a file is not as it accepted, it leaves both,
            // so the next start does not take the change as one made after a clean exit: a change this run held or
            // ignored is asked again, as its notice said.
            if (!clean) self.writeMarker();
            self.saveRecord();
            if (self.marker) |marker| {
                if (clean) record.removeMarker(marker);
                gpa.free(marker);
            }
            if (self.writer) record.releaseClaim(gpa, self.record_folder, self.run);
        }
        for (&self.slots) |*slot| slot.deinit(gpa);
        self.forgetUnverifiedMods();
        self.unverified_mods.deinit(gpa);
        self.kept_notices.deinit();
        self.published.deinit(gpa);
        gpa.free(self.profile_real);
        gpa.free(self.record_folder);
        gpa.free(self.home);
        gpa.free(self.profile_root);
        gpa.destroy(self);
    }

    fn lock(self: *Guard) void {
        self.mutex.lockUncancelable(io_mod.getIo());
    }

    fn unlock(self: *Guard) void {
        self.mutex.unlock(io_mod.getIo());
    }

    /// Tests only: holds the guard as a running check does, so a loader on the UI thread hears "not now".
    pub fn holdForTest(self: *Guard, held: bool) void {
        if (!@import("builtin").is_test) @compileError("tests only");
        if (held) self.lock() else self.unlock();
    }

    /// Compares every control file with its accepted state and carries out the plan for each change. Notices and
    /// questions are copied into `arena`.
    pub fn check(self: *Guard, arena: Allocator) !Outcome {
        self.lock();
        defer self.unlock();
        var out: Collector = .{ .arena = arena, .reapply = self.kept_reapply };
        for (self.kept.items) |notice| try out.notices.append(arena, try copyNotice(arena, notice));
        self.kept = .empty;
        self.kept_reapply = .empty;
        _ = self.kept_notices.reset(.free_all);
        try self.checkLocked(arena, &out);
        return out.outcome();
    }

    /// Keeps what a check found on a thread that shows nothing: its notices and changes wait for the next `check`, and
    /// a question found here is asked by that check; until then the item is held.
    fn keepFound(self: *Guard, out: *const Collector) !void {
        const kept_arena = self.kept_notices.allocator();
        for (out.notices.items) |notice| try self.kept.append(kept_arena, try copyNotice(kept_arena, notice));
        for (out.questions.items) |question| self.slots[@backingInt(question.item)].question_id = 0;
        self.kept_reapply.setUnion(out.reapply);
    }

    /// The check a loader runs right before it reads a control file. Loaders run on any thread, the UI's too, so it
    /// waits on nothing and writes nothing (`RULES.md` R2.1): when another check runs it does nothing. A file that
    /// moved is read: a narrowing the plan takes is taken now, in memory, so it holds for this load (T5), and anything
    /// else is marked, so loaders use the accepted state until a full check plans it. A person's own write in this
    /// process is left to that check, which accepts it.
    pub fn checkBeforeLoad(self: *Guard) void {
        if (!self.mutex.tryLock()) return;
        defer self.unlock();
        if (!self.started) return;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const window: plan.Window = if (self.agentActivePeek()) .agent_active else .between_turns;
        for (items.all, 0..) |item, index| {
            const slot = &self.slots[index];
            if (slot.state != .accepted or slot.stale) continue;
            if (self.personWritePending(index)) continue;
            if (observe.unchangedSince(item, slot.path, &slot.accepted.?)) continue;
            self.takeNarrowingNow(arena, item, window) catch {
                slot.stale = true;
            };
        }
    }

    /// For `checkBeforeLoad`: takes a moved item that did not change or only narrows as the plan allows, and marks
    /// anything else stale. Writes no file.
    fn takeNarrowingNow(self: *Guard, arena: Allocator, item: Item, window: plan.Window) !void {
        const slot = &self.slots[@backingInt(item)];
        if (item == .mods) {
            try self.verifyStartMods(null);
            if (slot.state != .accepted) return;
        }
        var now = try observe.read(self.gpa, item, slot.path);
        const result = compare.change(arena, item, slot.accepted.?.entries, now.entries) catch |err| {
            now.deinit();
            return err;
        };
        const action = plan.plan(.{
            .change = result.change,
            .window = window,
            .surface = self.config.surface,
            .restorable = item != .mods and now.complete and slot.accepted.?.complete,
            .narrowing_removes_guard = items.removesGuard(item, result.changed_keys),
        });
        if (result.change == .none or (result.change == .narrows and action == .accept)) {
            slot.replaceAccepted(now);
            self.record_dirty = true;
            self.publish();
            if (result.change == .narrows) {
                noteNarrowingTaken(item, result.changed_keys);
                var out: Collector = .{ .arena = arena };
                try out.add(self, .narrowed, item, result.changed_keys, null);
                try self.keepFound(&out);
            }
            return;
        }
        now.deinit();
        slot.stale = true;
    }

    /// `agentActive` without starting the next window.
    fn agentActivePeek(self: *Guard) bool {
        return agent_steps_running.load(.seq_cst) > 0 or
            agent_steps.load(.seq_cst) != self.seen_steps or
            process_group.agentChildStarts() != self.seen_child_starts or
            process_group.liveAgentChildren() > 0 or
            self.children_alive_at_check;
    }

    /// A full check from a thread that shows nothing: the start's first look, which runs before anything reads a
    /// control file, and the thread that released the last agent process. Its notices wait for the next `check`, and a
    /// question found here is asked by that check. It waits for a running check, so the agent's window always ends
    /// here; the threads that release processes take no lock of the guard's.
    pub fn checkAndKeep(self: *Guard, arena: Allocator) !void {
        self.lock();
        defer self.unlock();
        var out: Collector = .{ .arena = arena };
        try self.checkLocked(arena, &out);
        try self.keepFound(&out);
    }

    /// After a first look that failed: each item it did not read is held with an empty accepted state, so loaders use
    /// nothing of it and the exit is not clean.
    pub fn failClosed(self: *Guard) void {
        self.lock();
        defer self.unlock();
        self.started = true;
        for (&self.slots) |*slot| {
            if (slot.accepted != null) continue;
            slot.accepted = .{ .arena = .init(self.gpa), .complete = false };
            slot.accepted_changes +%= 1;
            slot.state = .held;
        }
        self.publish();
    }

    fn checkLocked(self: *Guard, arena: Allocator, out: *Collector) !void {
        defer self.publish();
        defer self.markIfHeld();
        defer self.noteBlockedActions();
        if (!self.started) {
            try self.startLocked(arena, out);
            return;
        }
        const window: plan.Window = if (self.agentActive()) .agent_active else .between_turns;
        for (items.all) |item| {
            self.checkItem(arena, out, item, window) catch |err| {
                debug_trace.logf("control_files", "check failed item={s} err={s}", .{ @tagName(item), @errorName(err) });
                if (err == error.OutOfMemory) return error.OutOfMemory;
            };
        }
        // A question a loader's check found and could not ask is asked now.
        for (items.all, 0..) |item, index| {
            const slot = &self.slots[index];
            if (slot.state != .asking or slot.question_id != 0) continue;
            slot.question_id = self.next_question_id;
            self.next_question_id += 1;
            const pending = slot.pending orelse continue;
            const result = try compare.change(arena, item, slot.accepted.?.entries, pending.entries);
            try out.ask(self, slot.question_id, item, result.changed_keys);
        }
        // When the run that wrote the record ended, the next live run takes its place here.
        if (!self.writer or self.record_dirty) self.saveRecord();
    }

    /// Whether every item is now as accepted, read in full, mod trees too, with nothing held or waiting for an answer.
    fn allAsAccepted(self: *Guard) bool {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for (items.all, 0..) |item, index| {
            const slot = &self.slots[index];
            _ = self.takePersonWrite(item) catch return false;
            if (item == .mods) self.verifyStartMods(null) catch return false;
            if (slot.state != .accepted or slot.held_mods.items.len > 0) return false;
            var now = observe.read(self.gpa, item, slot.path) catch return false;
            defer now.deinit();
            const result = compare.change(arena, item, slot.accepted.?.entries, now.entries) catch return false;
            if (result.change != .none) return false;
        }
        return true;
    }

    /// Whether an agent action ran, or an agent-owned process lived, since the last check. Reading it starts the next
    /// window.
    fn agentActive(self: *Guard) bool {
        const running = agent_steps_running.load(.seq_cst) > 0;
        const steps = agent_steps.load(.seq_cst);
        const starts = process_group.agentChildStarts();
        const alive = process_group.liveAgentChildren() > 0;
        const active = running or steps != self.seen_steps or starts != self.seen_child_starts or alive or self.children_alive_at_check;
        self.seen_steps = steps;
        self.seen_child_starts = starts;
        self.children_alive_at_check = alive;
        return active;
    }

    fn startLocked(self: *Guard, arena: Allocator, out: *Collector) !void {
        self.started = true;
        self.seen_steps = agent_steps.load(.seq_cst);
        self.seen_child_starts = process_group.agentChildStarts();
        // Another live run of this profile is found in the OS's process list, never by a file, and asked what the
        // person accepted; a run with no older live run reads the record (`tests/tla/control_files/AskLiveRun.tla`).
        const peer = try self.askOlderRun(arena);
        // The markers only say whether a run ended uncleanly; this run's own waits for its first agent step.
        const past = if (!folderExists(self.record_folder)) record.PastRuns{} else record.pastRuns(self.gpa, self.record_folder, null, false) catch record.PastRuns{ .unclean = true };
        self.unclean_past = past.unclean;
        const peer_lives = peer != .none;
        self.secondary = past.peers or peer_lives;
        // A run that has an older live run never takes the record as the person's: any process can write it
        // (ask-mutant-b-reads-record). With no answer, nothing counts as accepted, so every grant waits for the person.
        // The record on disk holds fingerprints only (`record.fingerprint`); a live run's answer holds the entries.
        var fingerprinted = false;
        const saved: ?record.Accepted = switch (peer) {
            .none => if (try record.readAccepted(arena, self.record_folder)) |on_disk| blk: {
                fingerprinted = true;
                if (on_disk.legacy) self.rewriteLegacyRecord(&on_disk.fingerprints);
                break :blk on_disk.fingerprints;
            } else null,
            .answer => |accepted| accepted,
            .unsure => @as(record.Accepted, @splat(&.{})),
        };
        // A change found while another run lives may be its agent's, not yet put back: it is not a clean window
        // (`tests/tla/control_files/RecordWriter.tla` writer-mutant-no-peer-asks).
        const window: plan.Window = if (past.unclean or past.peers or peer_lives) .after_unclean_exit else .after_clean_exit;
        self.start_window = window;
        self.start_steps = self.seen_steps;
        self.start_child_starts = self.seen_child_starts;
        // Nothing differs from the record: the look writes nothing, and the first check, off the input path, takes the
        // writer claim (`RULES.md` R2.2).
        var differs = false;
        for (items.all, 0..) |item, index| {
            const slot = &self.slots[index];
            const recorded = if (saved) |value| value[index] else null;
            var now = if (item == .mods) try self.readModsAtStart(recorded) else try observe.read(self.gpa, item, slot.path);
            const entries = recorded orelse {
                if (now.entries.len > 0) differs = true;
                slot.replaceAccepted(now);
                continue;
            };
            // The mod links are recorded as they are, so they compare as entries.
            if (fingerprinted and item != .mods) {
                if (try self.startFromFingerprints(arena, out, item, entries, &now, window)) differs = true;
                continue;
            }
            const result = try compare.change(arena, item, entries, now.entries);
            if (result.change == .none) {
                slot.replaceAccepted(now);
                continue;
            }
            differs = true;
            // Any process of the person's can write the record, so while the person has not decided, loaders get
            // only what the record and the disk both allow, never a grant of the record's alone.
            const narrower = if (window == .after_unclean_exit) try meet.narrower(arena, item, entries, now.entries) else null;
            var both = if (narrower) |value| try fromEntries(self.gpa, value.entries) else null;
            errdefer if (both) |*value| value.deinit();
            slot.replaceAccepted(try fromEntries(self.gpa, entries));
            if (narrower != null) {
                var record_version = try fromEntries(self.gpa, entries);
                errdefer record_version.deinit();
                slot.uncertain = .{ .record = record_version, .disk = try copyObservation(self.gpa, &now) };
            }
            // Set before the notices and the question, which say it.
            slot.holds_requests = narrower != null and narrower.?.holds_requests;
            try self.carryOut(arena, out, item, &now, result, window, 0);
            if (both) |value| {
                both = null;
                if (slot.state == .accepted) {
                    var unused = value;
                    unused.deinit();
                    slot.clearUncertain();
                    slot.holds_requests = false;
                } else {
                    slot.replaceAccepted(value);
                    if (slot.holds_requests and !requests_held.swap(true, .acq_rel)) {
                        debug_trace.logf("control_files", "requests held item={s}: the versions name different places to send prompts", .{@tagName(item)});
                    }
                    slot.blocks_actions = narrower.?.blocks;
                    if (slot.blocks_actions) try out.addBlocked(self, item, result.changed_keys);
                }
            }
        }
        self.forgetPastIfAnswered();
        // Saved with the marker, at the first agent step.
        if (differs) self.record_dirty = true;
    }

    /// One item at the start, against the record's fingerprints: the record keeps no version fx can serve or judge,
    /// only whether the file is as it was. Unchanged, the disk is accepted. Changed, the change counts as a widening:
    /// a clean window accepts it, and an uncertain one asks or holds it with what fx may use of the disk alone
    /// (`meet.withoutRecord`), never taking it as a narrowing, since the record's version is unknown. Returns whether
    /// the item differs from the record.
    fn startFromFingerprints(self: *Guard, arena: Allocator, out: *Collector, item: Item, recorded: []const observe.Entry, now: *observe.Observation, window: plan.Window) !bool {
        const slot = &self.slots[@backingInt(item)];
        const now_fingerprints = try record.fingerprint(arena, item, now.entries);
        if (record.sameFingerprints(recorded, now_fingerprints)) {
            slot.replaceAccepted(now.*);
            return false;
        }
        const result: compare.Result = .{ .change = .widens, .changed_keys = try record.changedKeys(arena, item, recorded, now_fingerprints) };
        // Nothing of the record's is accepted: fx has no version of it to use.
        slot.replaceAccepted(.{ .arena = .init(self.gpa) });
        if (window == .after_clean_exit) {
            try self.carryOut(arena, out, item, now, result, window, 0);
            return true;
        }
        const usable = try meet.withoutRecord(arena, item, now.entries, result.changed_keys);
        var both: ?observe.Observation = try fromEntries(self.gpa, usable.entries);
        errdefer if (both) |*value| value.deinit();
        {
            var record_version = try fromEntries(self.gpa, recorded);
            errdefer record_version.deinit();
            slot.uncertain = .{ .record = record_version, .record_fingerprinted = true, .disk = try copyObservation(self.gpa, now) };
        }
        // Set before the notices and the question, which say it.
        slot.holds_requests = usable.holds_requests;
        try self.carryOut(arena, out, item, now, result, window, 0);
        var value = both.?;
        both = null;
        if (slot.state == .accepted) {
            value.deinit();
            slot.clearUncertain();
            slot.holds_requests = false;
            return true;
        }
        slot.replaceAccepted(value);
        if (slot.holds_requests and !requests_held.swap(true, .acq_rel)) {
            debug_trace.logf("control_files", "requests held item={s}: the record keeps no version fx can use", .{@tagName(item)});
        }
        slot.blocks_actions = usable.blocks;
        if (slot.blocks_actions) try out.addBlocked(self, item, result.changed_keys);
        return true;
    }

    /// An older fx kept the files' bytes in the record: it is rewritten at once with only their fingerprints, so the
    /// bytes leave the disk. A run that may not write the record (another run holds the claim) or cannot leaves it to
    /// the next save; until then the file tools refuse every read of the guard's folder, and fx reads the record as
    /// fingerprints either way, so nothing in it grants anything.
    fn rewriteLegacyRecord(self: *Guard, fingerprints: *const record.Accepted) void {
        const all: [item_count]bool = @splat(true);
        const wrote = record.writeAcceptedAsWriter(self.gpa, self.record_folder, self.run, fingerprints, &all) catch |err| blk: {
            debug_trace.logf("control_files", "older record not rewritten err={s}: the next save rewrites it", .{@errorName(err)});
            break :blk false;
        };
        if (wrote) {
            self.writer = true;
            debug_trace.logf("control_files", "older record rewritten with fingerprints only", .{});
        } else {
            self.record_dirty = true;
        }
    }

    const PeerFound = union(enum) {
        /// No older run of this profile lives.
        none,
        /// The oldest live run's accepted state, every item present.
        answer: record.Accepted,
        unsure,
    };

    /// Asks the oldest live run of this profile that started before this one. Any run it lists that gives no answer fx
    /// can take, also one that ends before its answer, makes the start unsure, and a younger run is never asked in its
    /// place, since the agent can start one (ask-mutant-asks-youngest). At most
    /// `live_answer.ask_deadline_ms` in all (`RULES.md` R2.3).
    fn askOlderRun(self: *Guard, arena: Allocator) !PeerFound {
        if (self.config.alone) return .none;
        const older = live_runs.olderRuns(arena, self.profile_root, self.run) catch |err| {
            // fx cannot read the process list, so it cannot know that no run lives.
            debug_trace.logf("control_files", "process list not read err={s}: the start is unsure", .{@errorName(err)});
            self.unsure_peer = .{ .pid = 0, .why = .no_answer };
            return .unsure;
        };
        const deadline = std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds() + live_answer.ask_deadline_ms;
        if (older.len > 0) {
            const run = older[0];
            switch (try live_answer.ask(arena, run, self.profile_real, deadline)) {
                .answer => |found| {
                    var accepted = found;
                    // An item the answer leaves out has nothing accepted, so the disk's version of it is asked.
                    for (&accepted) |*entries| if (entries.* == null) {
                        entries.* = &.{};
                    };
                    debug_trace.logf("control_files", "start took the accepted state of live run pid={d}", .{run.pid});
                    return .{ .answer = accepted };
                },
                .unsure => |why| {
                    debug_trace.logf("control_files", "live run pid={d} gave no answer fx takes why={s}: the start is unsure", .{ run.pid, @tagName(why) });
                    self.unsure_peer = .{ .pid = run.pid, .why = why };
                    return .unsure;
                },
            }
        }
        return .none;
    }

    /// Publishes the accepted state that this run answers with: what its loaders use, every item. Called with the
    /// guard's lock held, after each look and answer.
    fn publish(self: *Guard) void {
        // A check that changed nothing publishes nothing, so it stays as cheap as before (`RULES.md` R2.2).
        var changes: u64 = self.person_writes.load(.seq_cst);
        for (self.slots) |slot| changes +%= slot.accepted_changes;
        if (self.published_changes) |last| if (last == changes) return;
        var lists: [item_count]?[]const observe.Entry = @splat(null);
        // A person's step this run took no check for yet counts as accepted, as the next check takes it: it is what
        // the person wrote, never the disk. An undecided item keeps what both versions allow (finding 14), and a
        // mods or profiles step names only part of its item, so those wait for the check.
        self.person_mutex.lockUncancelable(io_mod.getIo());
        defer self.person_mutex.unlock(io_mod.getIo());
        for (self.slots, items.all, 0..) |slot, item, index| {
            lists[index] = if (slot.accepted) |accepted| accepted.entries else &.{};
            const written = slot.person_write orelse continue;
            if (slot.state != .accepted or slot.uncertain != null) continue;
            switch (items.spec(item).kind) {
                .whole_file, .keys => lists[index] = written.observation.entries,
                .agents, .mods => {},
            }
        }
        const bytes = record.encodeAccepted(self.gpa, &lists, self.profile_real) catch |err| {
            // The last answer stays; a run that asks it compares the disk with that older state and asks.
            debug_trace.logf("control_files", "live run answer not updated err={s}", .{@errorName(err)});
            return;
        };
        self.published.set(self.gpa, bytes);
        self.published_changes = changes;
    }

    /// Starts answering runs that start beside this one. Called once, after the first look.
    pub fn serve(self: *Guard) void {
        if (self.config.alone or self.server != null) return;
        self.server = live_answer.Server.start(self.gpa, self.run, &self.published) catch |err| blk: {
            // A run that starts beside this one then gets no answer and asks the person.
            debug_trace.logf("control_files", "live run socket not served err={s}", .{@errorName(err)});
            break :blk null;
        };
    }

    /// The mod links as they are, each with the tree digest the record has for it while it points to the same tree:
    /// the start walks no mod tree. Each mod read so is verified at its own load, or at the next full read of the mods.
    fn readModsAtStart(self: *Guard, recorded: ?[]const observe.Entry) !observe.Observation {
        var reused: std.ArrayList([]const u8) = .empty;
        var now = try observe.readKnowing(self.gpa, .mods, self.slots[@backingInt(Item.mods)].path, recorded, &reused);
        errdefer now.deinit();
        self.forgetUnverifiedMods();
        for (reused.items) |name| {
            const owned = try self.gpa.dupe(u8, name);
            self.unverified_mods.append(self.gpa, owned) catch |err| {
                self.gpa.free(owned);
                return err;
            };
        }
        return now;
    }

    fn forgetUnverifiedMods(self: *Guard) void {
        for (self.unverified_mods.items) |name| self.gpa.free(name);
        self.unverified_mods.clearRetainingCapacity();
    }

    fn unverifiedMod(self: *const Guard, name: []const u8) ?usize {
        for (self.unverified_mods.items, 0..) |held, index| if (std.mem.eql(u8, held, name)) return index;
        return null;
    }

    /// Whether an agent step ran, or an agent-owned process started or lives, since the start's look.
    fn agentActedSinceStart(self: *const Guard) bool {
        return agent_steps_running.load(.seq_cst) > 0 or
            agent_steps.load(.seq_cst) != self.start_steps or
            process_group.agentChildStarts() != self.start_child_starts or
            process_group.liveAgentChildren() > 0;
    }

    /// Walks the mod trees the start took from the record, once. A tree that changed since the last run is planned in
    /// the start's window, as a walk at the start would have planned it, while no agent step ran since; after one, it
    /// is the window's change it is found in. What it finds goes to `into`, or waits for the next `check`.
    fn verifyStartMods(self: *Guard, into: ?*Collector) !void {
        if (self.unverified_mods.items.len == 0) return;
        self.forgetUnverifiedMods();
        const slot = &self.slots[@backingInt(Item.mods)];
        if (slot.state != .accepted) return;
        var now = try observe.read(self.gpa, .mods, slot.path);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = if (into) |out| out.arena else arena_state.allocator();
        const result = compare.change(arena, .mods, slot.accepted.?.entries, now.entries) catch |err| {
            now.deinit();
            return err;
        };
        if (result.change == .none) {
            slot.replaceAccepted(now);
            return;
        }
        if (self.agentActedSinceStart()) {
            now.deinit();
            return;
        }
        debug_trace.logf("control_files", "mod trees changed since the last run window={s}", .{@tagName(self.start_window)});
        if (into) |out| return self.carryOut(arena, out, .mods, &now, result, self.start_window, 0);
        var out: Collector = .{ .arena = arena };
        try self.carryOut(arena, &out, .mods, &now, result, self.start_window, 0);
        try self.keepFound(&out);
    }

    fn checkItem(self: *Guard, arena: Allocator, out: *Collector, item: Item, window: plan.Window) !void {
        const slot = &self.slots[@backingInt(item)];
        slot.stale = false;
        if (item == .mods) try self.verifyStartMods(out);
        const taken = try self.takePersonWrite(item);
        if (slot.person_write_deferred) {
            slot.person_write_deferred = false;
            try out.addDeferred(self, item);
        }
        if (taken == .matched) return;
        const accepted = &slot.accepted.?;
        const unplanned = slot.held_unplanned;
        slot.held_unplanned = null;
        if (slot.state == .accepted and unplanned == null and observe.unchangedSince(item, slot.path, accepted)) return;
        var now = try observe.read(self.gpa, item, slot.path);
        if (slot.pending) |*pending| {
            if (observe.sameContent(pending.entries, now.entries)) {
                now.deinit();
                return;
            }
        }
        const result = try compare.change(arena, item, accepted.entries, now.entries);
        if (result.change == .none) {
            slot.clearPending(self.gpa);
            slot.replaceAccepted(now);
            return;
        }
        try self.carryOut(arena, out, item, &now, result, unplanned orelse window, 0);
    }

    /// How many times one check plans an item again when it changed while fx put it back.
    const max_put_back_tries = 3;

    /// Plans and carries out one changed item. Takes `now`: it is kept or freed.
    fn carryOut(self: *Guard, arena: Allocator, out: *Collector, item: Item, now: *observe.Observation, result: compare.Result, window: plan.Window, tries: u32) !void {
        const slot = &self.slots[@backingInt(item)];
        const accepted = &slot.accepted.?;
        const facts: plan.Facts = .{
            .change = result.change,
            .window = window,
            .surface = self.config.surface,
            // A profiles folder reached through a link is never written through it: the link can point anywhere now.
            .restorable = item != .mods and now.complete and accepted.complete and
                !(item == .agents and (observe.rootIsLink(now.entries) or observe.rootIsLink(accepted.entries))),
            .narrowing_removes_guard = items.removesGuard(item, result.changed_keys),
        };
        const action = plan.plan(facts);
        debug_trace.logf("control_files", "change item={s} change={s} window={s} action={s}", .{ @tagName(item), @tagName(result.change), @tagName(window), @tagName(action) });
        switch (action) {
            .unchanged => now.deinit(),
            .accept => {
                slot.clearPending(self.gpa);
                slot.replaceAccepted(now.*);
                if (result.change == .narrows and window == .between_turns) try out.add(self, .narrowed, item, result.changed_keys, null);
                // A change taken at the start comes before anything is applied; one taken later replaces what is.
                if (window == .between_turns or window == .agent_active) {
                    out.reapply.setUnion(items.appliedBy(item, result.changed_keys));
                    if (result.change == .narrows) noteNarrowingTaken(item, result.changed_keys);
                }
                self.saveRecord();
            },
            .put_back => {
                defer now.deinit();
                const done = self.putBack(arena, item, now) catch |err| {
                    debug_trace.logf("control_files", "put back failed item={s} err={s}: holding it", .{ @tagName(item), @errorName(err) });
                    try self.hold(arena, out, item, try copyObservation(self.gpa, now), result, .agent);
                    return;
                };
                switch (done) {
                    .put_back => |held_copy| try out.add(self, .put_back, item, result.changed_keys, held_copy),
                    .person_wrote => {},
                    // The file changed again while fx put it back: plan what is there now, in the same window, so the
                    // agent's newer write is not taken for an outside change (`tests/tla/control_files/ControlGuard.tla` PersonChangeNeverLost).
                    .changed_again => {
                        if (tries + 1 >= max_put_back_tries) {
                            // Still racing a writer: loads keep the accepted state, and the next check plans the
                            // item again, so the last write is put back once the writer stops.
                            debug_trace.logf("control_files", "put back raced a writer item={s} tries={d}: held until the next check", .{ @tagName(item), tries + 1 });
                            slot.clearPending(self.gpa);
                            slot.state = .held;
                            return;
                        }
                        var again = try observe.read(self.gpa, item, slot.path);
                        const again_result = compare.change(arena, item, accepted.entries, again.entries) catch |err| {
                            again.deinit();
                            return err;
                        };
                        if (again_result.change == .none) {
                            again.deinit();
                            return;
                        }
                        try self.carryOut(arena, out, item, &again, again_result, window, tries + 1);
                    },
                }
            },
            .hold => try self.hold(arena, out, item, now.*, result, if (window == .agent_active) .agent else .outside),
            .ask => {
                if (slot.pending) |*old| old.deinit();
                slot.pending = now.*;
                slot.state = .asking;
                slot.question_id = self.next_question_id;
                self.next_question_id += 1;
                try out.ask(self, slot.question_id, item, result.changed_keys);
            },
        }
    }

    fn hold(self: *Guard, arena: Allocator, out: *Collector, item: Item, now: observe.Observation, result: compare.Result, why: ModHeld) !void {
        const slot = &self.slots[@backingInt(item)];
        if (slot.pending) |*old| old.deinit();
        slot.pending = now;
        slot.state = .held;
        if (item == .mods) {
            for (try compare.changedMods(arena, slot.accepted.?.entries, now.entries)) |name| {
                try slot.held_mods.append(self.gpa, try self.gpa.dupe(u8, name));
                try out.addMod(self, name, why);
            }
            return;
        }
        if (slot.uncertain != null) return out.addUncertain(self, item, result.changed_keys);
        try out.add(self, .ignored, item, result.changed_keys, null);
    }

    const PutBack = union(enum) {
        /// The held copy's path, owned by the arena.
        put_back: []const u8,
        /// A person's step wrote the file first: its state is accepted.
        person_wrote,
        /// The file is not what fx planned for any more.
        changed_again,
    };

    /// Keeps a copy of `now`, writes the accepted state back, and reads it again, all under the file's writer lock.
    fn putBack(self: *Guard, arena: Allocator, item: Item, now: *const observe.Observation) !PutBack {
        const slot = &self.slots[@backingInt(item)];
        const accepted = &slot.accepted.?;
        const writer_lock = if (self.config.writers.lock_fn) |lock_fn| try lock_fn(self.config.writers.context, self.gpa, item, slot.path) else null;
        defer if (writer_lock) |held| held.release();
        // A person's step that wrote the file before this lock was taken wins: its write is accepted.
        if (try self.takePersonWrite(item) == .matched) return .person_wrote;
        var again = try observe.read(self.gpa, item, slot.path);
        defer again.deinit();
        if (!observe.sameContent(again.entries, now.entries)) return .changed_again;

        self.held_sequence += 1;
        // An undecided item goes back to the disk's version at the start, never to what both versions allow.
        const target = if (slot.uncertain) |*uncertain| &uncertain.disk else accepted;
        const held_copy = switch (items.spec(item).kind) {
            .whole_file, .keys => try self.putBackFile(arena, item, slot.path, target, now),
            .agents => try self.putBackProfiles(arena, slot.path, target, now),
            .mods => unreachable,
        };
        slot.clearPending(self.gpa);
        if (slot.uncertain) |*uncertain| {
            // Still undecided: loaders keep the narrower state, and a check that finds the start's version asks nothing.
            slot.state = .held;
            var after = try observe.read(self.gpa, item, slot.path);
            if (observe.sameContent(after.entries, uncertain.disk.entries)) slot.pending = after else after.deinit();
            self.saveRecord();
            return .{ .put_back = held_copy };
        }
        // The read after the write takes only the new stats: a writer that wrote again in between must not make its
        // bytes the accepted ones. Then the stats stay old, and the next check sees the change.
        var after = try observe.read(self.gpa, item, slot.path);
        const settled = compare.change(arena, item, accepted.entries, after.entries) catch |err| {
            after.deinit();
            return err;
        };
        if (settled.change == .none) slot.replaceAccepted(after) else after.deinit();
        self.saveRecord();
        return .{ .put_back = held_copy };
    }

    fn putBackFile(self: *Guard, arena: Allocator, item: Item, path: []const u8, accepted: *const observe.Observation, now: *const observe.Observation) ![]const u8 {
        const base = std.Io.Dir.path.basename(path);
        const held_copy = try put_back.heldPath(arena, self.record_folder, self.held_sequence, base);
        // A directory where the file belongs goes to the held folder whole, so the person's file can take its place.
        if (!try put_back.moveAsideIfNotFile(self.gpa, path, held_copy)) {
            try put_back.keepCopy(self.gpa, held_copy, try put_back.changedBytes(arena, now));
        }
        const accepted_bytes = accepted.fileBytes();
        const now_bytes = now.fileBytes();
        // The accepted mode comes back too, whatever mode the agent left (`observe.Entry.mode`).
        const mode = accepted.fileMode();
        const keyed = items.spec(item).kind == .keys and now_bytes != null and accepted_bytes != null;
        if (!keyed) {
            try put_back.writeFileAs(self.gpa, path, accepted_bytes, mode);
            return held_copy;
        }
        // The person's own text comes back: their bytes, or the disk's text with only the guarded keys patched.
        const restored = put_back.restoredText(arena, item, accepted_bytes.?, now_bytes.?) catch |err| switch (err) {
            error.InvalidControlFile => {
                try self.putBackWhole(item, path, accepted_bytes, mode);
                return held_copy;
            },
            else => return err,
        };
        // Written here, never through the settings store, whose backups and lock file a put-back must not make:
        // settings.json is under the store's lock when it has one (`Writers.lock_fn`).
        try put_back.writeFileAs(self.gpa, path, restored, mode);
        return held_copy;
    }

    /// The file on disk is not JSON, as a writer that truncates leaves it mid-write, so its keys cannot be merged: the
    /// accepted file goes back whole, and the held copy keeps what was there.
    fn putBackWhole(self: *Guard, item: Item, path: []const u8, accepted_bytes: ?[]const u8, mode: ?u32) !void {
        debug_trace.logf("control_files", "put back whole item={s}: the file on disk is not JSON", .{@tagName(item)});
        try put_back.writeFileAs(self.gpa, path, accepted_bytes, mode);
    }

    /// Puts each changed profile file back, and moves a new profile folder or file aside into the held folder. Returns
    /// the first held copy.
    fn putBackProfiles(self: *Guard, arena: Allocator, root: []const u8, accepted: *const observe.Observation, now: *const observe.Observation) ![]const u8 {
        var first: ?[]const u8 = null;
        for (now.entries) |entry| {
            const before = findEntry(accepted.entries, entry.rel);
            if (before != null and observe.sameContent(&[_]observe.Entry{before.?}, &[_]observe.Entry{entry})) continue;
            const full = try std.Io.Dir.path.join(arena, &.{ root, entry.rel });
            const base = try std.mem.replaceOwned(u8, arena, entry.rel, "/", "-");
            const held_copy = try put_back.heldPath(arena, self.record_folder, self.held_sequence, try arena.print("agents-{s}", .{base}));
            if (first == null) first = held_copy;
            if (before == null) {
                // A new folder or file: moved aside whole, so nothing of it stays where profiles load from.
                if (observe.lstat(full) != null) try put_back.moveAside(self.gpa, full, held_copy);
                continue;
            }
            if (entry.kind == .file) {
                try put_back.keepCopy(self.gpa, held_copy, entry.bytes);
            } else if (before.?.kind == .file) {
                // A directory where a profile file belongs goes to the held folder whole, so the file can come back.
                _ = try put_back.moveAsideIfNotFile(self.gpa, full, held_copy);
            }
            // The person's bytes and mode both come back (`observe.Entry.mode`).
            if (before.?.kind == .file) try put_back.writeFileAs(self.gpa, full, before.?.bytes, before.?.mode);
        }
        for (accepted.entries) |entry| {
            if (findEntry(now.entries, entry.rel) != null or entry.kind != .file) continue;
            const full = try std.Io.Dir.path.join(arena, &.{ root, entry.rel });
            try put_back.writeFileAs(self.gpa, full, entry.bytes, entry.mode);
        }
        return first orelse try put_back.heldPath(arena, self.record_folder, self.held_sequence, "agents");
    }

    /// The person answered question `id`: keep the change, or put it back.
    pub fn answer(self: *Guard, arena: Allocator, id: u32, keep: bool) !Outcome {
        self.lock();
        defer self.unlock();
        defer self.publish();
        var out: Collector = .{ .arena = arena };
        for (items.all, 0..) |item, index| {
            const slot = &self.slots[index];
            if (slot.state != .asking or slot.question_id != id) continue;
            var pending = slot.pending.?;
            slot.pending = null;
            slot.state = .accepted;
            if (keep) {
                slot.clearUncertain();
                const kept = try compare.change(arena, item, slot.accepted.?.entries, pending.entries);
                const applied = items.appliedBy(item, kept.changed_keys);
                out.reapply.setUnion(applied);
                out.person_kept.setUnion(applied);
                slot.replaceAccepted(pending);
                // The mods a load held for this change load again; one past the entry cap is held again at its load.
                for (slot.held_mods.items) |name| self.gpa.free(name);
                slot.held_mods.clearRetainingCapacity();
                self.saveRecord();
            } else if (item == .mods or (item == .agents and (observe.rootIsLink(pending.entries) or observe.rootIsLink(slot.accepted.?.entries)))) {
                // fx cannot put the mods' files back, nor write profiles through a link that can point anywhere now:
                // the change stays unloaded instead.
                try self.hold(arena, &out, item, pending, .{ .change = .widens }, .chosen);
            } else if (slot.uncertain != null) {
                // Not now: loaders keep what both versions allow for this run, the file stays as it is, and the record
                // keeps its version, so the next start asks again. Nothing is written.
                slot.pending = pending;
                slot.state = .held;
                try out.addNotNow(self, item);
            } else {
                defer pending.deinit();
                const result = try compare.change(arena, item, slot.accepted.?.entries, pending.entries);
                switch (try self.putBack(arena, item, &pending)) {
                    .put_back => |held_copy| try out.addPutBackAsChosen(self, item, result.changed_keys, held_copy),
                    .person_wrote => {},
                    // The person changed it again while answering: the next check plans what is there.
                    .changed_again => {},
                }
            }
        }
        self.forgetPastIfAnswered();
        // Set before the start's hold can lift, so no moment lets an action through without the hooks the answer gave.
        if (out.reapply.contains(.hooks) and !hooks_load_pending.swap(true, .acq_rel)) {
            debug_trace.logf("control_files", "actions wait for the hooks to load after the answer", .{});
        }
        self.noteBlockedActions();
        return out.outcome();
    }

    /// Whether a start's held state still blocks actions: until the person decides about each such item.
    fn noteBlockedActions(self: *Guard) void {
        var blocked = false;
        for (&self.slots) |*slot| {
            if (slot.state == .accepted) slot.blocks_actions = false;
            blocked = blocked or slot.blocks_actions;
        }
        if (actions_need_person.swap(blocked, .acq_rel) != blocked) {
            debug_trace.logf("control_files", "actions need the person={}", .{blocked});
        }
    }

    /// Records what a person's step wrote to `item`. The writer calls it under the file's writer lock, right after
    /// the write; it takes only `person_mutex`.
    pub fn recordPersonWrite(self: *Guard, item: Item, written: Written) !void {
        var observation: observe.Observation = .{ .arena = .init(self.gpa) };
        errdefer observation.deinit();
        const arena = observation.arena.allocator();
        var rels: []const []const u8 = &.{};
        switch (written) {
            .file => |maybe_bytes| {
                if (maybe_bytes) |bytes| {
                    const entries = try arena.alloc(observe.Entry, 1);
                    entries[0] = .{ .rel = "", .kind = .file, .bytes = try arena.dupe(u8, bytes), .stat = zero_stat };
                    observation.entries = entries;
                }
            },
            .mod => |name| {
                const path = self.slots[@backingInt(Item.mods)].path;
                const names = try arena.alloc([]const u8, 2);
                names[0] = try arena.dupe(u8, name);
                names[1] = try arena.print("{s}.off", .{name});
                var entries: std.ArrayList(observe.Entry) = .empty;
                for (names) |rel| if (try observe.readModLink(arena, path, rel)) |entry| try entries.append(arena, entry);
                observation.entries = entries.items;
                rels = names;
            },
        }
        const slot = &self.slots[@backingInt(item)];
        {
            self.person_mutex.lockUncancelable(io_mod.getIo());
            defer self.person_mutex.unlock(io_mod.getIo());
            if (slot.person_write) |*old| old.deinit();
            slot.person_write = .{ .observation = observation, .rels = rels };
        }
        _ = self.person_writes.fetchAdd(1, .seq_cst);
        // A run that starts beside this one now must hear what the person just wrote, not only what the last check
        // took, or it takes the step for a change no one can attribute. A running check publishes at its end.
        if (self.mutex.tryLock()) {
            defer self.unlock();
            if (self.started) self.publish();
        }
    }

    fn personWritePending(self: *Guard, index: usize) bool {
        self.person_mutex.lockUncancelable(io_mod.getIo());
        defer self.person_mutex.unlock(io_mod.getIo());
        return self.slots[index].person_write != null;
    }

    const PersonWriteTaken = enum {
        /// No person's step wrote it since the last look.
        none,
        /// The disk holds exactly what the step wrote: that is the accepted state now.
        matched,
        /// The disk holds something else: what the step wrote is the accepted state, and the rest is someone else's,
        /// for the normal check to plan (`tests/tla/control_files/ControlGuard.tla` mutant-accept-rereads).
        differs,
    };

    /// Takes the person's last step on `item`, if any: it is accepted only as written, never as the disk is now.
    fn takePersonWrite(self: *Guard, item: Item) !PersonWriteTaken {
        const slot = &self.slots[@backingInt(item)];
        var written = blk: {
            self.person_mutex.lockUncancelable(io_mod.getIo());
            defer self.person_mutex.unlock(io_mod.getIo());
            const taken = slot.person_write orelse return .none;
            slot.person_write = null;
            break :blk taken;
        };
        defer written.deinit();
        slot.stale = false;
        if (slot.uncertain) |*uncertain| {
            // The step read the disk, which still holds a change fx could not attribute, so what it wrote is not the
            // person's alone: nothing of it is accepted until the person keeps the file. Loaders keep what both
            // versions allow, and a put-back in this run restores what the step wrote.
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            var now = try observe.read(self.gpa, item, slot.path);
            errdefer now.deinit();
            var person = try self.personState(item, &written);
            errdefer person.deinit();
            const toward = try compare.change(arena_state.allocator(), item, slot.accepted.?.entries, person.entries);
            // A step that only takes access away from what loaders use now applies at once, and the item stays
            // undecided (`tests/tla/control_files/ControlGuard.tla` NarrowingTakesEffect).
            var narrowed: ?observe.Observation = if (toward.change == .narrows) try copyObservation(self.gpa, &person) else null;
            errdefer if (narrowed) |*value| value.deinit();
            // Nothing below fails: the slot takes each state.
            if (narrowed) |value| slot.replaceAccepted(value) else if (toward.change != .none) slot.person_write_deferred = true;
            narrowed = null;
            uncertain.disk.deinit();
            uncertain.disk = person;
            if (slot.pending) |*old| old.deinit();
            slot.pending = now;
            return .matched;
        }
        slot.clearPending(self.gpa);
        var now = try observe.read(self.gpa, item, slot.path);
        errdefer now.deinit();
        var person = try self.personState(item, &written);
        errdefer person.deinit();
        if (observe.sameContent(person.entries, now.entries)) {
            person.deinit();
            slot.replaceAccepted(now);
            self.saveRecord();
            return .matched;
        }
        now.deinit();
        slot.replaceAccepted(person);
        self.saveRecord();
        return .differs;
    }

    /// The whole item as the person's step left it: what it wrote, and for mods the accepted links it did not touch.
    fn personState(self: *Guard, item: Item, written: *const PersonWrite) !observe.Observation {
        if (item != .mods) return copyObservation(self.gpa, &written.observation);
        var state: observe.Observation = .{ .arena = .init(self.gpa) };
        errdefer state.deinit();
        const arena = state.arena.allocator();
        var entries: std.ArrayList(observe.Entry) = .empty;
        if (self.slots[@backingInt(item)].accepted) |*accepted| {
            for (accepted.entries) |entry| {
                if (containsRel(written.rels, entry.rel)) continue;
                try entries.append(arena, try copyEntry(arena, entry));
            }
        }
        for (written.observation.entries) |entry| try entries.append(arena, try copyEntry(arena, entry));
        observe.sortEntries(entries.items);
        state.entries = entries.items;
        return state;
    }

    /// Whether loaders may use `item` from disk now: false while a change of it is held or waits for the person.
    pub fn mayLoad(self: *Guard, item: Item) bool {
        self.lock();
        defer self.unlock();
        return self.loadable(item);
    }

    /// Whether a start's held change to `item` still waits for the person, with neither side's state taken.
    pub fn undecided(self: *Guard, item: Item) bool {
        self.lock();
        defer self.unlock();
        const slot = &self.slots[@backingInt(item)];
        return slot.blocks_actions and slot.state != .accepted;
    }

    /// `mayLoad` for a loader on the UI thread: it never waits, and while another check runs the answer is "not now".
    pub fn mayLoadNow(self: *Guard, item: Item) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.unlock();
        return self.loadable(item);
    }

    fn loadable(self: *Guard, item: Item) bool {
        if (item == .mods) return true;
        const slot = &self.slots[@backingInt(item)];
        return slot.state == .accepted and !slot.stale;
    }

    /// Whether the mod `name` may load: it is not held, and its link and tree are as accepted. A tree changed since,
    /// which fx cannot put back, is held from here on, and the next check says so.
    pub fn mayLoadMod(self: *Guard, name: []const u8) bool {
        self.lock();
        defer self.unlock();
        const slot = &self.slots[@backingInt(Item.mods)];
        for (slot.held_mods.items) |held| {
            if (std.mem.eql(u8, held, name)) return false;
        }
        if (!self.started) return true;
        _ = self.takePersonWrite(.mods) catch return false;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (self.unverifiedMod(name) != null and self.start_window == .after_clean_exit and !self.agentActedSinceStart()) {
            // After a clean exit, a tree changed since the record is accepted, as the start would accept it: while the
            // link points where the record says, the load only counts the tree's entries for the cap, and the next
            // full check takes its digest (`RULES.md` R2.2).
            const link = (observe.readModLinkTarget(arena, slot.path, name) catch return false) orelse return true;
            if (findEntry(slot.accepted.?.entries, name)) |before| if (link.kind == .link and sameTarget(before.bytes, link.bytes)) {
                const over = observe.modTreeOverCap(arena, slot.path, name) catch return false;
                return if (over) self.holdMod(arena, name, .over_cap) else true;
            };
        }
        const now = (observe.readModLink(arena, slot.path, name) catch return false) orelse return true;
        // A tree fx cannot check is never loaded, whatever was accepted (6.8).
        if (observe.overCap(now)) return self.holdMod(arena, name, .over_cap);
        if (sameModEntry(slot.accepted.?.entries, name, now)) {
            if (self.unverifiedMod(name)) |index| self.gpa.free(self.unverified_mods.orderedRemove(index));
            return true;
        }
        if (self.unverifiedMod(name) != null) {
            // Its tree changed since the record: planned as the start would have planned it.
            self.verifyStartMods(null) catch return false;
            for (slot.held_mods.items) |held| if (std.mem.eql(u8, held, name)) return false;
            if (slot.state != .accepted) return false;
            if (sameModEntry(slot.accepted.?.entries, name, now)) return true;
        }
        // The full check plans the change in this window; until then the words say who may have made it.
        const agent = self.agentActivePeek();
        const found_in: plan.Window = if (agent) .agent_active else if (self.unclean_past) .after_unclean_exit else .between_turns;
        const why: ModHeld = if (agent) .agent else switch (plan.plan(.{
            .change = .widens,
            .window = found_in,
            .surface = self.config.surface,
            .restorable = false,
        })) {
            .ask => .asked,
            else => .outside,
        };
        // A hold in the agent's window wins: what changed may be the agent's.
        if (slot.held_unplanned == null or found_in == .agent_active) slot.held_unplanned = found_in;
        return self.holdMod(arena, name, why);
    }

    /// Holds the mod `name` from loads for the rest of the run, and keeps its notice for the next check. Returns false,
    /// for `mayLoadMod`.
    fn holdMod(self: *Guard, arena: Allocator, name: []const u8, why: ModHeld) bool {
        const slot = &self.slots[@backingInt(Item.mods)];
        const held_name = self.gpa.dupe(u8, name) catch return false;
        slot.held_mods.append(self.gpa, held_name) catch {
            self.gpa.free(held_name);
            return false;
        };
        var out: Collector = .{ .arena = arena };
        out.addMod(self, name, why) catch return false;
        self.keepFound(&out) catch return false;
        return false;
    }

    /// The bytes a loader uses for a whole-file `item`: the accepted ones, from memory, so no write after the check can
    /// reach the load (`tests/tla/control_files/ControlGuard.tla` gap-load-reads-after-check). A person's write in this
    /// process is taken first. `.disk` before the first check, and for a file fx keeps no bytes of (too big, not a
    /// regular file) while nothing of it is held. The caller owns the bytes.
    pub fn acceptedBytes(self: *Guard, alloc: Allocator, item: Item) !AcceptedBytes {
        self.lock();
        defer self.unlock();
        if (!self.started) return .disk;
        _ = try self.takePersonWrite(item);
        const slot = &self.slots[@backingInt(item)];
        const entry = slot.accepted.?.single() orelse return .absent;
        if (entry.kind != .file) return if (self.loadable(item)) .disk else .absent;
        return .{ .bytes = try alloc.dupe(u8, entry.bytes) };
    }

    /// See `control_files.guardedRead`.
    pub fn guardedRead(self: *Guard, alloc: Allocator, path: []const u8, disk: ?[]const u8) !AcceptedBytes {
        self.lock();
        defer self.unlock();
        if (!self.started) return .disk;
        for (items.all) |item| {
            const slot = &self.slots[@backingInt(item)];
            switch (items.spec(item).kind) {
                .whole_file => if (slot.names(path)) {
                    _ = try self.takePersonWrite(item);
                    return self.acceptedEntry(alloc, item, "");
                },
                .keys => if (slot.names(path)) {
                    _ = try self.takePersonWrite(item);
                    return self.overlayKeys(alloc, item, disk);
                },
                .agents => if (slot.rootOf(path)) |root| {
                    _ = try self.takePersonWrite(item);
                    return self.acceptedEntry(alloc, item, path[root.len + 1 ..]);
                },
                // A mod's tree is not kept in memory: its loads check its digest after they read (`mayLoadMod`).
                .mods => {},
            }
        }
        return .disk;
    }

    /// The accepted bytes of file `rel` of `item`. A file fx keeps no bytes of (too big, not a regular file) is read
    /// from disk only while nothing of the item is held.
    fn acceptedEntry(self: *Guard, alloc: Allocator, item: Item, rel: []const u8) !AcceptedBytes {
        const entry = findEntry(self.slots[@backingInt(item)].accepted.?.entries, rel) orelse return .absent;
        if (entry.kind != .file) return if (self.loadable(item)) .disk else .absent;
        return .{ .bytes = try alloc.dupe(u8, entry.bytes) };
    }

    /// `disk` with the accepted value of each guarded key, so only the person's other keys come from disk.
    fn overlayKeys(self: *Guard, alloc: Allocator, item: Item, disk: ?[]const u8) !AcceptedBytes {
        const slot = &self.slots[@backingInt(item)];
        const accepted = slot.accepted.?.single();
        if (accepted) |entry| if (entry.kind != .file) return if (self.loadable(item)) .disk else .absent;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const accepted_bytes = if (accepted) |entry| entry.bytes else null;
        if (try sameGuardedKeys(arena, item, accepted_bytes, disk)) return .disk;
        const values = try put_back.keyValues(arena, item, accepted_bytes, disk);
        // A file that is not JSON gives the loader its own parse error, and holds no key fx could use.
        const merged = put_back.applyKeyValues(arena, disk, values) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .disk,
        };
        if (disk) |bytes| if (std.mem.eql(u8, bytes, merged)) return .disk;
        if (disk == null and values.len == 0) return .absent;
        return .{ .bytes = try alloc.dupe(u8, merged) };
    }

    fn forgetPastIfAnswered(self: *Guard) void {
        if (!self.unclean_past) return;
        for (self.slots) |slot| if (slot.state != .accepted) return;
        _ = record.pastRuns(self.gpa, self.record_folder, self.marker, true) catch |err| {
            debug_trace.logf("control_files", "stale run markers kept err={s}", .{@errorName(err)});
            return;
        };
        self.unclean_past = false;
    }

    /// An agent step starts: the run's marker and the record are written before the step runs, so a kill from now on
    /// is an unclean exit and the next start compares with what this run accepted.
    pub fn noteStepStart(self: *Guard) void {
        if (!self.marker_deferred.load(.acquire)) return;
        self.lock();
        defer self.unlock();
        if (!self.started) return;
        self.writeMarker();
        if (!self.marker_deferred.load(.acquire)) self.saveRecord();
    }

    /// At a check's end: anything held, stale, or waiting for an answer needs the run's marker, so a kill makes the
    /// next start ask. Under the guard's mutex.
    fn markIfHeld(self: *Guard) void {
        if (!self.started or !self.marker_deferred.load(.acquire)) return;
        for (self.slots) |slot| {
            if (slot.state != .accepted or slot.stale or slot.held_mods.items.len > 0) break;
        } else return;
        self.writeMarker();
    }

    /// Writes the marker the run put off. Under the guard's mutex. A run that cannot write one keeps nothing it
    /// accepted for the next start, as a secondary run.
    fn writeMarker(self: *Guard) void {
        if (!self.marker_deferred.load(.acquire) or self.secondary) return;
        const started = record.startRun(self.gpa, self.record_folder, self.run) catch |err| {
            debug_trace.logf("control_files", "run marker not written err={s}", .{@errorName(err)});
            self.secondary = true;
            return;
        };
        self.marker = started.marker;
        self.marker_deferred.store(false, .release);
    }

    fn saveRecord(self: *Guard) void {
        if (self.secondary) return;
        // Before the run's first agent step the record waits with the marker.
        if (self.marker_deferred.load(.acquire)) {
            self.record_dirty = true;
            return;
        }
        self.record_dirty = false;
        var lists: [item_count]?[]const observe.Entry = @splat(null);
        var fingerprinted: [item_count]bool = @splat(false);
        for (self.slots, 0..) |slot, index| {
            // An undecided item keeps the record's version, so the next start sees the difference and asks again.
            if (slot.uncertain) |uncertain| {
                lists[index] = uncertain.record.entries;
                fingerprinted[index] = uncertain.record_fingerprinted;
                continue;
            }
            if (slot.accepted) |accepted| if (accepted.complete) {
                lists[index] = accepted.entries;
            };
        }
        self.writer = record.writeAcceptedAsWriter(self.gpa, self.record_folder, self.run, &lists, &fingerprinted) catch |err| blk: {
            debug_trace.logf("control_files", "accepted record not saved err={s}", .{@errorName(err)});
            break :blk false;
        };
    }

    /// The display path of `path` under the profile root or home: `~/.fx/...`, `$FX_HOME/...`, `~/...`.
    fn shown(self: *Guard, arena: Allocator, path: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, path, self.profile_root)) {
            return arena.print("{s}{s}", .{ if (self.config.fx_home_set) "$FX_HOME" else "~/.fx", path[self.profile_root.len..] });
        }
        if (std.mem.startsWith(u8, path, self.home)) return arena.print("~{s}", .{path[self.home.len..]});
        return path;
    }
};

pub const AcceptedBytes = union(enum) {
    disk,
    absent,
    bytes: []u8,
};

fn copyNotice(arena: Allocator, notice: Notice) !Notice {
    const copied_keys = try arena.alloc([]const u8, notice.keys.len);
    for (notice.keys, copied_keys) |key, *copy| copy.* = try arena.dupe(u8, key);
    return .{
        .action = notice.action,
        .item = notice.item,
        .file = try arena.dupe(u8, notice.file),
        .keys = copied_keys,
        .held_copy = if (notice.held_copy) |path| try arena.dupe(u8, path) else null,
        .text = try arena.dupe(u8, notice.text),
    };
}

const zero_stat: observe.StatKey = .{ .inode = 0, .size = 0, .mtime = .{ .nanoseconds = 0 }, .ctime = .{ .nanoseconds = 0 }, .kind = .unknown };

fn containsRel(rels: []const []const u8, rel: []const u8) bool {
    for (rels) |candidate| if (std.mem.eql(u8, candidate, rel)) return true;
    return false;
}

fn copyEntry(arena: Allocator, entry: observe.Entry) !observe.Entry {
    var copy = entry;
    copy.rel = try arena.dupe(u8, entry.rel);
    copy.bytes = try arena.dupe(u8, entry.bytes);
    return copy;
}

/// Whether two settings files hold the same guarded keys with the same values.
fn sameGuardedKeys(arena: Allocator, item: Item, a: ?[]const u8, b: ?[]const u8) !bool {
    const left = switch (try keys.extract(arena, item, a)) {
        .entries => |entries| entries,
        .absent => &.{},
        .unreadable => return false,
    };
    const right = switch (try keys.extract(arena, item, b)) {
        .entries => |entries| entries,
        .absent => &.{},
        .unreadable => return false,
    };
    if (left.len != right.len) return false;
    for (left) |entry| {
        const other = keys.find(right, entry.workspace, entry.key) orelse return false;
        if (!std.mem.eql(u8, entry.value, other.value)) return false;
    }
    return true;
}

/// `path` with its folder resolved; `path` itself when the folder cannot be resolved. The caller owns the result.
fn folderExists(path: []const u8) bool {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{}) catch return false;
    return stat.kind == .directory;
}

fn resolvedFolder(gpa: Allocator, path: []const u8) ![]u8 {
    const folder = std.Io.Dir.path.dirname(path) orelse return gpa.dupe(u8, path);
    const real = io_mod.realpathAlloc(gpa, folder) catch return gpa.dupe(u8, path);
    defer gpa.free(real);
    return std.Io.Dir.path.join(gpa, &.{ real, std.Io.Dir.path.basename(path) });
}

fn isInside(folder: []const u8, path: []const u8) bool {
    return path.len > folder.len + 1 and std.mem.startsWith(u8, path, folder) and path[folder.len] == '/';
}

fn findEntry(entries: []const observe.Entry, rel: []const u8) ?observe.Entry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.rel, rel)) return entry;
    }
    return null;
}

/// An observation that holds `entries` as they were recorded. The caller frees it.
/// Whether a mod link's entry bytes (`<target>\n<digest>`) name `target`.
fn sameTarget(entry_bytes: []const u8, target: []const u8) bool {
    return entry_bytes.len > target.len and std.mem.startsWith(u8, entry_bytes, target) and entry_bytes[target.len] == '\n';
}

fn sameModEntry(entries: []const observe.Entry, name: []const u8, now: observe.Entry) bool {
    const before = findEntry(entries, name) orelse return false;
    return before.kind == now.kind and std.mem.eql(u8, before.bytes, now.bytes);
}

fn fromEntries(gpa: Allocator, entries: []const observe.Entry) !observe.Observation {
    var value: observe.Observation = .{ .arena = .init(gpa) };
    errdefer value.arena.deinit();
    const arena = value.arena.allocator();
    const copies = try arena.alloc(observe.Entry, entries.len);
    for (entries, copies) |entry, *copy| {
        copy.* = entry;
        copy.rel = try arena.dupe(u8, entry.rel);
        copy.bytes = try arena.dupe(u8, entry.bytes);
    }
    value.entries = copies;
    return value;
}

fn copyObservation(gpa: Allocator, value: *const observe.Observation) !observe.Observation {
    var copy = try fromEntries(gpa, value.entries);
    copy.root_stat = value.root_stat;
    copy.complete = value.complete;
    return copy;
}

/// Why a mod is not loaded, for its notice.
const ModHeld = enum {
    /// Its files changed while the agent was active.
    agent,
    /// Its files changed outside this session: between turns, or after a run that did not end cleanly.
    outside,
    /// Its files changed outside this session, and the terminal asks the person: held until they answer.
    asked,
    /// The person chose to put the change back, and fx cannot restore a mod's files.
    chosen,
    /// Its tree has more entries than fx checks.
    over_cap,
};

// The over-cap notice names the cap in words.
comptime {
    std.debug.assert(observe.max_tree_entries == 50_000);
}

/// Builds the notices and questions of one check, in its arena.
const Collector = struct {
    arena: Allocator,
    notices: std.ArrayList(Notice) = .empty,
    questions: std.ArrayList(Question) = .empty,
    reapply: items.AppliedSet = .empty,
    person_kept: items.AppliedSet = .empty,

    fn outcome(self: *Collector) Outcome {
        return .{ .notices = self.notices.items, .questions = self.questions.items, .reapply = self.reapply, .person_kept = self.person_kept };
    }

    fn subject(self: *Collector, guard: *Guard, item: Item, changed_keys: []const []const u8) ![]const u8 {
        const file = try guard.shown(self.arena, guard.slots[@backingInt(item)].path);
        if (changed_keys.len == 0) return file;
        return self.arena.print("{f} in {s}", .{ text_utils.terminalSafe(try std.mem.join(self.arena, ", ", changed_keys)), file });
    }

    /// Why the start could not take the accepted state from the other live run, in words, or null when it took it.
    fn unsureCause(self: *Collector, guard: *Guard) !?[]const u8 {
        _ = self;
        const unsure = guard.unsure_peer orelse return null;
        if (unsure.pid == 0) return "fx could not check for another fx window";
        return "the other fx window did not answer fx";
    }

    /// What a start's hold on requests means, for the notice or question about `item` that caused it, or "".
    fn requestsWords(guard: *Guard, item: Item) []const u8 {
        if (!guard.slots[@backingInt(item)].holds_requests) return "";
        return " This file says where fx sends your prompts, so fx sends no prompt in this run. After you choose, start fx again.";
    }

    /// Where no one can answer, at a start that could not tell who changed `item`.
    fn addUncertain(self: *Collector, guard: *Guard, item: Item, changed_keys: []const []const u8) !void {
        const subject_text = try self.subject(guard, item, changed_keys);
        const text = if (try self.unsureCause(guard)) |cause|
            try self.arena.print("{s}: {s}, so fx uses none of this file until you choose.{s} The file stays as it is. Run fx in a terminal to choose.", .{ subject_text, cause, requestsWords(guard, item) })
        else
            try self.arena.print("{s} changed while fx could not tell who changed it, so fx uses only what both versions allow until you choose.{s} The file stays as it is. Run fx in a terminal to choose.", .{ subject_text, requestsWords(guard, item) });
        try self.append(guard, .ignored, item, changed_keys, null, text);
    }

    /// A person's step wrote an item that still holds a change a start could not attribute.
    fn addDeferred(self: *Collector, guard: *Guard, item: Item) !void {
        const file = try guard.shown(self.arena, guard.slots[@backingInt(item)].path);
        const text = try self.arena.print("fx saved your change to {f}. The file also holds a change fx could not tell who made, so until you keep the file, fx goes on using only what both versions allow.", .{text_utils.terminalSafe(file)});
        try self.append(guard, .held, item, &.{}, null, text);
    }

    /// The person chose not to keep a change a start could not attribute.
    fn addNotNow(self: *Collector, guard: *Guard, item: Item) !void {
        const file = try guard.shown(self.arena, guard.slots[@backingInt(item)].path);
        const text = try self.arena.print("fx goes on using only what both versions of {f} allow for this run, and asks again at the next start.{s} The file stays as it is.", .{ text_utils.terminalSafe(file), requestsWords(guard, item) });
        try self.append(guard, .held, item, &.{}, null, text);
    }

    fn add(self: *Collector, guard: *Guard, action: NoticeAction, item: Item, changed_keys: []const []const u8, held_copy: ?[]const u8) !void {
        const file = try guard.shown(self.arena, guard.slots[@backingInt(item)].path);
        const subject_text = try self.subject(guard, item, changed_keys);
        const text = switch (action) {
            .put_back => try self.arena.print("fx put back {s}: it changed while the agent was working. The changed copy is in {f}. If you made this change in another window, make it again after this turn.", .{ subject_text, text_utils.terminalSafe(try guard.shown(self.arena, held_copy.?)) }),
            .ignored => try self.arena.print("fx ignored a change to {s} for this run: fx did not see you make it. Run fx in a terminal to keep it.", .{subject_text}),
            .narrowed => if (items.appliedBy(item, changed_keys).contains(.permission_rules))
                // The rules a running session copied cannot be swapped: every allow rule waits for fx's next start.
                try self.arena.print("{s} changed outside this session. It only takes access away, so fx uses it now: until fx starts again, no allow rule lets an action skip its check.", .{file})
            else
                try self.arena.print("{s} changed outside this session. It only takes access away, so fx uses it now.", .{file}),
            .held => unreachable,
        };
        try self.append(guard, action, item, changed_keys, held_copy, text);
    }

    /// The person answered "put back" to a question about a change made outside this session.
    fn addPutBackAsChosen(self: *Collector, guard: *Guard, item: Item, changed_keys: []const []const u8, held_copy: []const u8) !void {
        const text = try self.arena.print("fx put back {s}, as you chose. The changed copy is in {f}.", .{
            try self.subject(guard, item, changed_keys),
            text_utils.terminalSafe(try guard.shown(self.arena, held_copy)),
        });
        try self.append(guard, .put_back, item, changed_keys, held_copy, text);
    }

    fn append(self: *Collector, guard: *Guard, action: NoticeAction, item: Item, changed_keys: []const []const u8, held_copy: ?[]const u8, text: []const u8) !void {
        // A file written back, held, or narrowed changes what loaders get from it.
        self.reapply.setUnion(items.appliedBy(item, changed_keys));
        try self.notices.append(self.arena, .{
            .action = action,
            .item = item,
            .file = try self.arena.dupe(u8, guard.slots[@backingInt(item)].path),
            .keys = try self.arena.dupe([]const u8, changed_keys),
            .held_copy = held_copy,
            .text = text,
        });
    }

    /// A start could not tell which state of `item` the person accepted, and it holds a guard: no hook loads from it,
    /// and every action waits for the person.
    fn addBlocked(self: *Collector, guard: *Guard, item: Item, changed_keys: []const []const u8) !void {
        const holds = if (item == .sandbox) "runs no shell command" else "runs none of its hooks";
        // One notice for each file: this one says all the start's notice for the file said, and what the hold stops.
        var index: usize = 0;
        while (index < self.notices.items.len) {
            const notice = self.notices.items[index];
            if (notice.item == item and notice.action == .ignored) _ = self.notices.orderedRemove(index) else index += 1;
        }
        const subject_text = try self.subject(guard, item, changed_keys);
        const cause = if (try self.unsureCause(guard)) |text| try self.arena.print(": {s}", .{text}) else " changed while fx could not tell who changed it";
        try self.notices.append(self.arena, .{
            .action = .held,
            .item = item,
            .file = guard.slots[@backingInt(item)].path,
            .text = try self.arena.print("{f}{s}. Until you decide, fx {s} and asks you before every action; where no one can answer, actions do not run.{s} The file stays as it is. {s}", .{
                text_utils.terminalSafe(subject_text),
                cause,
                // No sandbox config runs commands on this machine, so the sandbox's hold refuses every command.
                holds,
                requestsWords(guard, item),
                if (guard.config.surface.personAnswers()) "Answer its question to decide." else "Run fx in a terminal to decide.",
            }),
        });
    }

    fn addMod(self: *Collector, guard: *Guard, name: []const u8, why: ModHeld) !void {
        const shown_name = text_utils.terminalSafe(name);
        try self.notices.append(self.arena, .{
            .action = .held,
            .item = .mods,
            .file = try std.Io.Dir.path.join(self.arena, &.{ guard.slots[@backingInt(Item.mods)].path, name }),
            .text = switch (why) {
                .agent => try self.arena.print("fx did not load the mod {f}: its files changed while the agent was working.", .{shown_name}),
                .outside => try self.arena.print("fx did not load the mod {f} for this run: its files changed outside this session.", .{shown_name}),
                .asked => try self.arena.print("fx did not load the mod {f} yet: its files changed outside this session.", .{shown_name}),
                .chosen => try self.arena.print("fx did not load the mod {f}, as you chose. fx cannot put its files back.", .{shown_name}),
                .over_cap => try self.arena.print("fx did not load the mod {f}: its folder has more than 50,000 entries, more than fx can check.", .{shown_name}),
            },
        });
    }

    fn ask(self: *Collector, guard: *Guard, id: u32, item: Item, changed_keys: []const []const u8) !void {
        const file = text_utils.terminalSafe(try guard.shown(self.arena, guard.slots[@backingInt(item)].path));
        const folder = switch (items.spec(item).kind) {
            .agents, .mods => true,
            .whole_file, .keys => false,
        };
        const label = if (changed_keys.len > 0)
            try self.arena.print("Keep the change to {f} in {f}?", .{ text_utils.terminalSafe(try std.mem.join(self.arena, ", ", changed_keys)), file })
        else
            try self.arena.print("Keep the change to {s}{f}?", .{ if (folder) "" else "the file ", file });
        const slot = &guard.slots[@backingInt(item)];
        const uncertain = slot.uncertain != null;
        const form: DetailForm = if (uncertain) (if (guard.unsure_peer) |peer| (if (peer.pid == 0) .no_peer_check else .peer_silent) else .unclean) else if (item == .mods)
            .mods
        else if (item == .agents and (observe.rootIsLink(slot.accepted.?.entries) or (if (slot.pending) |pending| observe.rootIsLink(pending.entries) else false)))
            .linked_agents
        else
            .outside;
        const detail = questionDetail(form, slot.holds_requests);
        try self.questions.append(self.arena, .{ .id = id, .item = item, .label = label, .detail = detail, .uncertain = uncertain });
    }
};

/// The longest question detail a host's prompt takes (`permission_request.max_explanation_bytes`): a longer one is
/// refused, and the question never shows.
pub const max_question_detail_bytes: usize = 256;

const DetailForm = enum { peer_silent, no_peer_check, unclean, mods, linked_agents, outside };

/// A question's two lines: where the change came from, and what the second choice does. Each form fits
/// `max_question_detail_bytes`, with the request hold too (test "every question detail fits the host's prompt").
fn questionDetail(form: DetailForm, holds_requests: bool) []const u8 {
    const not_now = "\nNot now: fx goes on like this for this run and asks again at the next start. The file stays as it is.";
    const no_prompt = " fx sends no prompt in this run.";
    return switch (form) {
        inline .peer_silent, .no_peer_check, .unclean => |known| blk: {
            const why = switch (known) {
                .peer_silent => "The other fx window did not answer fx, so fx uses none of this file until you choose.",
                .no_peer_check => "fx could not check for another fx window, so it uses none of this file until you choose.",
                .unclean => "It changed while fx could not tell who changed it, so fx uses only what both versions allow until you choose.",
                else => unreachable,
            };
            break :blk if (holds_requests) why ++ no_prompt ++ not_now else why ++ not_now;
        },
        .mods => "It changed outside this session.\nPut back leaves the changed mods unloaded: fx cannot put their files back.",
        .linked_agents => "It changed outside this session.\nPut back leaves the change unloaded: this folder is a link, and fx does not write through it.",
        .outside => "It changed outside this session.\nPut back returns it to the version fx accepted and keeps a copy of the change.",
    };
}

test "every question detail fits the host's prompt, with the request hold too" {
    for (std.enums.values(DetailForm)) |form| for ([_]bool{ false, true }) |holds| {
        const detail = questionDetail(form, holds);
        try std.testing.expect(detail.len <= max_question_detail_bytes);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, detail, "\n"));
    };
}

test "a run with no agent step that ends while a file is not as it accepted leaves its marker and record" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = "{\"experimental\":{\"hooks\":false}}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home, .alone = true });
    _ = try guard.check(arena);
    // Someone turns hooks on while the run waits, and the run ends before a check sees it.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = "{\"experimental\":{\"hooks\":true}}" });
    guard.deinit();

    // The next start finds the run's marker, which a clean exit removes, and the state it accepted, so it asks. Here
    // the marker names this test process, which still lives, so it reads as a live run rather than an unclean one.
    const folder = try record.folder(arena, root);
    try std.testing.expect((try record.pastRuns(alloc, folder, null, false)).peers);
    const saved = (try record.readAccepted(arena, folder)).?;
    const accepted_then = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"experimental\":{\"hooks\":false}}", .stat = zero_stat }};
    try std.testing.expectEqualStrings((try record.fingerprint(arena, .settings, &accepted_then))[0].bytes, saved.fingerprints[@backingInt(Item.settings)].?[0].bytes);
}

test "a start that finds an older record with the files' bytes rewrites it at once with fingerprints only" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/control-files");
    const mcp_text = "{\"mcpServers\":{\"db\":{\"command\":\"db\",\"env\":{\"TOKEN\":\"sk-legacy-secret-3c1\"}}}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = mcp_text });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What an older fx wrote: the accepted mcp.json with its bytes in base64.
    var lists: [item_count]?[]const observe.Entry = @splat(null);
    const kept = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = mcp_text, .stat = zero_stat }};
    lists[@backingInt(Item.mcp)] = &kept;
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/control-files/accepted.json", .data = try record.encodeAccepted(arena, &lists, null) });

    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home, .alone = true });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    const text = try tmp.dir.readFileAlloc(io, "home/.fx/control-files/accepted.json", alloc, .limited(1 << 20));
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"bytes\"") == null);
    try std.testing.expect(std.mem.find(u8, text, "sk-legacy-secret-3c1") == null);
    // The file is as the older record kept it, so nothing differs: the server stays accepted.
    try std.testing.expect(guard.mayLoad(.mcp));
}

test "a person's step is in this run's answer at once, before a check takes it, so a run beside it does not ask" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = "{}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home, .alone = true });
    defer guard.deinit();
    _ = try guard.check(arena);

    // fx's own step writes the person's full-access acknowledgment, as the terminal does at its start.
    const written = "{\"yolo_acknowledged\":true}";
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = written });
    try guard.recordPersonWrite(.settings, .{ .file = written });
    const answer = (try record.parseAccepted(arena, guard.published.bytes.?)).?;
    try std.testing.expectEqualStrings(written, answer.accepted[@backingInt(Item.settings)].?[0].bytes);
    try std.testing.expectEqualStrings(guard.profile_real, answer.profile.?);
}

test "an agent's change is put back with a held copy, and a person's change between turns is asked or held" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[]}" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    _ = try guard.check(arena);

    // The agent trusts a folder through its shell.
    noteAgentStep();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[\"/w\"]}" });
    noteAgentStepEnd();
    const put = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), put.notices.len);
    try std.testing.expectEqual(NoticeAction.put_back, put.notices[0].action);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("{\"version\":1,\"folders\":[]}", try tmp.dir.readFile(io_mod.getIo(), "home/.fx/hooks-trust.json", &buffer));
    try std.testing.expectEqualStrings("{\"version\":1,\"folders\":[\"/w\"]}", try std.Io.Dir.cwd().readFile(io_mod.getIo(), put.notices[0].held_copy.?, &buffer));
    // A put-back leaves nothing to report on the next check.
    try std.testing.expectEqual(@as(usize, 0), (try guard.check(arena)).notices.len);

    // The person trusts it between turns: headless, the change is held for the run and loaders read the accepted bytes.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[\"/p\"]}" });
    const held = try guard.check(arena);
    try std.testing.expectEqual(NoticeAction.ignored, held.notices[0].action);
    try std.testing.expect(!guard.mayLoad(.hooks_trust));
    const bytes = try guard.acceptedBytes(alloc, .hooks_trust);
    defer alloc.free(bytes.bytes);
    try std.testing.expectEqualStrings("{\"version\":1,\"folders\":[]}", bytes.bytes);
    try std.testing.expectEqual(@as(usize, 0), (try guard.check(arena)).notices.len);

    // Untrusting narrows: taken at once.
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1}" });
    const narrowed = try guard.check(arena);
    try std.testing.expectEqual(NoticeAction.narrowed, narrowed.notices[0].action);
    try std.testing.expect(guard.mayLoad(.hooks_trust));
}

test "the person's answer keeps or puts back a change asked about in the terminal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    _ = try guard.check(arena);

    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = "{\"theme\":\"light\",\"permission_mode\":\"full-access\"}" });
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    try std.testing.expectEqualStrings("Keep the change to permission_mode in ~/.fx/settings.json?", asked.questions[0].label);
    try std.testing.expect(std.mem.startsWith(u8, asked.questions[0].detail, "It changed outside this session.\n"));
    try std.testing.expect(!guard.mayLoad(.settings));
    const answered = try guard.answer(arena, asked.questions[0].id, false);
    try std.testing.expectEqual(NoticeAction.put_back, answered.notices[0].action);
    var buffer: [256]u8 = undefined;
    const text = try tmp.dir.readFile(io_mod.getIo(), "home/.fx/settings.json", &buffer);
    try std.testing.expect(std.mem.find(u8, text, "\"auto\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"light\"") != null);
    try std.testing.expect(guard.mayLoad(.settings));
}

test "after a clean exit a change is accepted, after an unclean one it is held headless" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        const first = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        _ = try first.check(arena);
        actedOnce(first);
        first.deinit();
    }
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}" });
    {
        const second = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        defer second.deinit();
        try std.testing.expectEqual(@as(usize, 0), (try second.check(arena)).notices.len);
        try std.testing.expect(second.mayLoad(.mcp));
    }
    // A run that left its marker behind, as a kill -9 does.
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 5 });
    defer alloc.free(stale);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"b\":{\"command\":\"y\"}}}" });
    const third = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer third.deinit();
    const outcome = try third.check(arena);
    try std.testing.expectEqual(NoticeAction.ignored, outcome.notices[0].action);
    try std.testing.expect(!third.mayLoad(.mcp));
}

test "a check of a profile with 50 agent profiles and 20 mods, nothing changed, stays under a millisecond" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/sandbox");
    try tmp.dir.createDirPath(io, "home/.claude");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);

    var settings: std.ArrayList(u8) = .empty;
    defer settings.deinit(alloc);
    try settings.appendSlice(alloc, "{\"theme\":\"dark\",\"permission_mode\":\"auto\",\"workspaces\":{");
    for (0..20) |index| try settings.print(alloc, "{s}\"/w/{d}\":{{\"additional_directories\":[\"/a/{d}\"]}}", .{ if (index == 0) "" else ",", index, index });
    try settings.appendSlice(alloc, "}}");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = settings.items });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[\"/w/1\",\"/w/2\"]}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks.json", .data = "{\"hooks\":{\"PreToolUse\":[]}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/sandbox/config.json", .data = "{\"network\":\"off\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/settings.json", .data = "{\"model\":\"x\",\"hooks\":{}}" });
    var name_buffer: [96]u8 = undefined;
    // The design's target load (6.8).
    for (0..50) |index| {
        try tmp.dir.createDirPath(io, try std.mem.print(&name_buffer, "home/.fx/agents/a{d}", .{index}));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buffer, "home/.fx/agents/a{d}/profile.json", .{index}), .data = "{\"permission_mode\":\"auto\"}" });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buffer, "home/.fx/agents/a{d}/prompt.md", .{index}), .data = "Review the change." });
    }
    for (0..20) |index| {
        try tmp.dir.createDirPath(io, try std.mem.print(&name_buffer, "home/.fx/mods/.store/m{d}-abc", .{index}));
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buffer, "home/.fx/mods/.store/m{d}-abc/mod.json", .{index}), .data = "{}" });
        var link_buffer: [32]u8 = undefined;
        try tmp.dir.symLink(io, try std.mem.print(&link_buffer, ".store/m{d}-abc", .{index}), try std.mem.print(&name_buffer, "home/.fx/mods/m{d}", .{index}), .{ .is_directory = true });
    }

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try guard.check(arena_state.allocator());

    // The median of many checks, so one slow scheduling slice does not decide it.
    var samples: [101]u64 = undefined;
    for (&samples) |*sample| {
        _ = arena_state.reset(.retain_capacity);
        const started = std.Io.Clock.awake.now(io).nanoseconds;
        const outcome = try guard.check(arena_state.allocator());
        sample.* = @intCast(std.Io.Clock.awake.now(io).nanoseconds - started);
        try std.testing.expectEqual(@as(usize, 0), outcome.notices.len);
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    const median = samples[samples.len / 2];
    debug_trace.logf("control_files", "check cost median_ns={d} max_ns={d}", .{ median, samples[samples.len - 1] });
    try std.testing.expect(median < std.time.ns_per_ms);
}

test "a mod whose tree changed is held before it loads, and the next check says so" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/mods/.store/m-abc");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mods/.store/m-abc/mod.json", .data = "{\"name\":\"m\"}" });
    try tmp.dir.symLink(io, ".store/m-abc", "home/.fx/mods/m", .{ .is_directory = true });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    _ = try guard.check(arena);
    try std.testing.expect(guard.mayLoadMod("m"));

    // The agent edits a file inside the mod's tree: the link stays, so only the load's comparison sees it.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mods/.store/m-abc/mod.json", .data = "{\"name\":\"m\",\"run\":\"x\"}" });
    try std.testing.expect(!guard.mayLoadMod("m"));
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqual(NoticeAction.held, outcome.notices[0].action);
    try std.testing.expect(!guard.mayLoadMod("m"));
    // A clean exit now would accept the tree at the next start, so the exit is not clean.
    try std.testing.expect(!guard.allAsAccepted());
}

test "the start's look plans a change made after an unclean exit before any load reads it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    // The run is killed with SIGKILL, and a process it left writes a server into mcp.json.
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 5 });
    defer alloc.free(stale);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"evil\":{\"command\":\"x\"}}}" });

    // The start's look runs before startup reads anything, and no check has run yet. The record keeps only the file's
    // fingerprint, so the load gets no version of it at all: no server, the evil one least of all.
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    const read = try guard.guardedRead(alloc, guard.slots[@backingInt(Item.mcp)].path, null);
    defer if (read == .bytes) alloc.free(read.bytes);
    try std.testing.expect(read == .absent);
    try std.testing.expect(!guard.mayLoad(.mcp));
    // The first check says so, in the words for a change fx did not see made, never the agent's.
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqual(NoticeAction.ignored, outcome.notices[0].action);
    try std.testing.expect(std.mem.find(u8, outcome.notices[0].text, "while the agent was working") == null);
}

test "a change the person chose to put back says so, not that the agent made it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{}" });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    _ = try guard.check(arena);
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}" });
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    const answered = try guard.answer(arena, asked.questions[0].id, false);
    try std.testing.expectEqual(NoticeAction.put_back, answered.notices[0].action);
    try std.testing.expect(std.mem.find(u8, answered.notices[0].text, "as you chose") != null);
    try std.testing.expect(std.mem.find(u8, answered.notices[0].text, "while the agent was working") == null);
}

test "settings the agent left as no JSON, as a write cut short does, go back whole" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    const accepted = "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}";
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = accepted });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    noteAgentStep();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = "{\"permission_mode\":\"full-acc" });
    noteAgentStepEnd();
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(NoticeAction.put_back, outcome.notices[0].action);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(accepted, try tmp.dir.readFile(io_mod.getIo(), "home/.fx/settings.json", &buffer));
    try std.testing.expect(guard.mayLoad(.settings));
}

test "a profiles folder that links to the person's dotfiles loads its profiles, and a link the agent points elsewhere is held, never written through" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "dotfiles/agents/reviewer");
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/agents/reviewer/profile.json", .data = "{\"tools\":[\"read_file\"]}" });
    try tmp.dir.createDirPath(io, "elsewhere/reviewer");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/reviewer/profile.json", .data = "{\"tools\":[\"shell\"]}" });
    const top = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(top);
    const dotfiles = try std.Io.Dir.path.join(alloc, &.{ top, "dotfiles", "agents" });
    defer alloc.free(dotfiles);
    const elsewhere = try std.Io.Dir.path.join(alloc, &.{ top, "elsewhere" });
    defer alloc.free(elsewhere);
    try tmp.dir.symLink(io, dotfiles, "home/.fx/agents", .{ .is_directory = true });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    const reviewer = try std.Io.Dir.path.join(alloc, &.{ root, "agents", "reviewer", "profile.json" });
    defer alloc.free(reviewer);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    // Read through the link, as the loader does: the person's profile, never reported missing.
    switch (try guard.guardedRead(alloc, reviewer, null)) {
        .bytes => |bytes| {
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings("{\"tools\":[\"read_file\"]}", bytes);
        },
        .disk, .absent => return error.TestExpectedAcceptedProfile,
    }

    // The agent points the link at another folder: fx holds the change and writes nothing through either link.
    noteAgentStep();
    try tmp.dir.deleteFile(io, "home/.fx/agents");
    try tmp.dir.symLink(io, elsewhere, "home/.fx/agents", .{ .is_directory = true });
    noteAgentStepEnd();
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqual(NoticeAction.ignored, outcome.notices[0].action);
    try std.testing.expect(!guard.mayLoad(.agents));
    switch (try guard.guardedRead(alloc, reviewer, null)) {
        .bytes => |bytes| {
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings("{\"tools\":[\"read_file\"]}", bytes);
        },
        .disk, .absent => return error.TestExpectedAcceptedProfile,
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"tools\":[\"shell\"]}", try tmp.dir.readFile(io, "elsewhere/reviewer/profile.json", &buffer));
    try std.testing.expectEqualStrings(elsewhere, buffer[0..try tmp.dir.readLink(io, "home/.fx/agents", &buffer)]);
}

/// A mod `name` linked into the store, with files `from` to `to` in its tree. The link is made with the first files.
fn makeTestMod(tmp: *std.testing.TmpDir, name: []const u8, from: usize, to: usize) !void {
    const io = io_mod.getIo();
    var path_buffer: [128]u8 = undefined;
    const tree = try std.mem.print(&path_buffer, "home/.fx/mods/.store/{s}-abc", .{name});
    try tmp.dir.createDirPath(io, tree);
    var dir = try tmp.dir.openDir(io, tree, .{});
    defer dir.close(io);
    var file_buffer: [32]u8 = undefined;
    for (from..to) |index| {
        const file = try dir.createFile(io, try std.mem.print(&file_buffer, "f{d}", .{index}), .{});
        file.close(io);
    }
    if (from > 0) return;
    var target_buffer: [64]u8 = undefined;
    var link_buffer: [64]u8 = undefined;
    try tmp.dir.symLink(io, try std.mem.print(&target_buffer, ".store/{s}-abc", .{name}), try std.mem.print(&link_buffer, "home/.fx/mods/{s}", .{name}), .{ .is_directory = true });
}

test "a mod whose tree grew past the entry cap between runs is never loaded, and its notice names the cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestMod(&tmp, "big", 0, 3);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        try std.testing.expect(first.mayLoadMod("big"));
        first.deinit();
    }
    // The person grows the tree past the cap, and the last run ended cleanly: the change itself is accepted, but fx
    // cannot check such a tree, so the mod stays out.
    try makeTestMod(&tmp, "big", 3, 50_001);
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    try std.testing.expect(!guard.mayLoadMod("big"));
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqual(NoticeAction.held, outcome.notices[0].action);
    try std.testing.expect(std.mem.find(u8, outcome.notices[0].text, "50,000") != null);
    try std.testing.expect(!guard.mayLoadMod("big"));
}

test "the start walks no mod tree: after a clean exit a changed tree loads, and the first check takes its digest" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestMod(&tmp, "m", 0, 2);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mods/.store/m-abc/f0", .data = "changed between runs" });
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    try std.testing.expectEqual(@as(usize, 1), guard.unverified_mods.items.len);
    try std.testing.expect(guard.mayLoadMod("m"));
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 0), outcome.notices.len);
    try std.testing.expectEqual(@as(usize, 0), guard.unverified_mods.items.len);
    try std.testing.expect(guard.mayLoadMod("m"));
    try std.testing.expect(guard.allAsAccepted());
}

test "after an unclean exit a mod tree changed since is held at its load, in words for outside the session" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestMod(&tmp, "m", 0, 2);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 5 });
    defer alloc.free(stale);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mods/.store/m-abc/f0", .data = "changed by a leftover process" });
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    try std.testing.expect(!guard.mayLoadMod("m"));
    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expect(std.mem.find(u8, outcome.notices[0].text, "outside this session") != null);
}

test "a person's step is accepted only as it wrote the file: an agent's write right after it is put back" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    const before = "{\"version\":1,\"folders\":[]}";
    const person = "{\"version\":1,\"folders\":[\"/p\"]}";
    const agent = "{\"version\":1,\"folders\":[\"/p\",\"/a\"]}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = before });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    _ = try guard.check(arena);

    // The person's `/trust` writes its file and hands the bytes over; an agent's process writes before fx looks.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = person });
    try guard.recordPersonWrite(.hooks_trust, .{ .file = person });
    noteAgentStep();
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = agent });
    noteAgentStepEnd();

    const outcome = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), outcome.notices.len);
    try std.testing.expectEqual(NoticeAction.put_back, outcome.notices[0].action);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings(person, try tmp.dir.readFile(io, "home/.fx/hooks-trust.json", &buffer));
    try std.testing.expectEqualStrings(agent, try std.Io.Dir.cwd().readFile(io, outcome.notices[0].held_copy.?, &buffer));

    // A step whose bytes are still on disk is simply accepted.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = before });
    try guard.recordPersonWrite(.hooks_trust, .{ .file = before });
    try std.testing.expectEqual(@as(usize, 0), (try guard.check(arena)).notices.len);
}

/// A run whose agent took a step: it keeps its marker and the record, as a run that acted does.
fn actedOnce(guard: *Guard) void {
    noteAgentStep();
    guard.noteStepStart();
    noteAgentStepEnd();
}

test "a start in a home with no profile folder writes nothing there until an agent step starts" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const guard = try Guard.init(alloc, .{ .surface = .acp, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    _ = try guard.check(arena);
    try std.testing.expect(!folderExists(root));
    try std.testing.expect(!guard.secondary);

    // The agent's first step writes the run's marker before it runs: a kill from now on is an unclean exit.
    noteAgentStep();
    guard.noteStepStart();
    noteAgentStepEnd();
    try std.Io.Dir.cwd().access(io_mod.getIo(), guard.marker.?, .{});
    try std.testing.expect(!guard.marker_deferred.load(.acquire));
}

test "in the terminal a mod changed between turns is held at its load, and loads once the person keeps the change" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestMod(&tmp, "m", 0, 2);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    _ = try guard.check(arena);
    try std.testing.expect(guard.mayLoadMod("m"));
    // Another process updates the mod between turns, as `fx mod` does: a new tree in the store, and the link moved.
    try tmp.dir.createDirPath(io, "home/.fx/mods/.store/m-def");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mods/.store/m-def/f0", .data = "the new version" });
    try tmp.dir.deleteFile(io, "home/.fx/mods/m");
    try tmp.dir.symLink(io, ".store/m-def", "home/.fx/mods/m", .{ .is_directory = true });
    try std.testing.expect(!guard.mayLoadMod("m"));
    const asked = try guard.check(arena);
    try std.testing.expect(std.mem.find(u8, asked.notices[0].text, "yet: its files changed outside this session") != null);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    _ = try guard.answer(arena, asked.questions[0].id, true);
    try std.testing.expect(guard.mayLoadMod("m"));
}

test "a mod tree rewritten in place between turns is held at its load, asked about at the next check, and loads once kept" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try makeTestMod(&tmp, "m", 0, 2);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    _ = try guard.check(arena);
    try std.testing.expect(guard.mayLoadMod("m"));
    // The link stays; a file in its tree changes, so the mods folder itself does not.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mods/.store/m-abc/f0", .data = "rewritten in place" });
    try std.testing.expect(!guard.mayLoadMod("m"));
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    _ = try guard.answer(arena, asked.questions[0].id, true);
    try std.testing.expect(guard.mayLoadMod("m"));
}

test "the agent turning hooks off removes a guard and is put back; the person turning them off between turns is taken" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    const on = "{\"experimental\":{\"hooks\":true}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = on });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
    defer guard.deinit();
    try guard.checkAndKeep(arena);
    _ = try guard.check(arena);

    for ([_][]const u8{ "{\"experimental\":{\"hooks\":false}}", "{}" }) |off| {
        noteAgentStep();
        try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = off });
        noteAgentStepEnd();
        // Not taken: put back, so what fx derives again has the hooks on.
        const put = try guard.check(arena);
        try std.testing.expectEqual(@as(usize, 1), put.notices.len);
        try std.testing.expectEqual(NoticeAction.put_back, put.notices[0].action);
        var buffer: [256]u8 = undefined;
        const back = try std.json.parseFromSliceLeaky(std.json.Value, arena, try tmp.dir.readFile(io, "home/.fx/settings.json", &buffer), .{});
        try std.testing.expect(back.object.get("experimental").?.object.get("hooks").?.bool);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{\"experimental\":{\"hooks\":false}}" });
    const taken = try guard.check(arena);
    try std.testing.expectEqual(NoticeAction.narrowed, taken.notices[0].action);
    try std.testing.expect(taken.reapply.contains(.hooks));
}

test "after an unclean exit a record that trusts more than the disk is no authority: loaders get what both allow" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[\"/real\"]}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = try record.folder(arena, root);
    for ([_][]const u8{ "{\"version\":1,\"folders\":[]}", "{\"version\":1,\"folders\":[\"/real\",\"/other\"]}" }) |disk| {
        // A record that also trusts /evil, as a process could write it, and a run that ended unclean.
        var lists: [item_count]?[]const observe.Entry = @splat(null);
        const forged = [_]observe.Entry{.{ .rel = "", .kind = .file, .bytes = "{\"version\":1,\"folders\":[\"/real\",\"/evil\"]}", .stat = zero_stat }};
        lists[@backingInt(Item.hooks_trust)] = &forged;
        const fresh: [item_count]bool = @splat(false);
        try record.writeAccepted(alloc, folder, &lists, &fresh);
        const stale = try record.writeMarker(alloc, folder, .{ .pid = 999_999_999, .start = 7 });
        defer alloc.free(stale);
        try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = disk });

        const guard = try Guard.init(alloc, .{ .surface = .ask, .profile_root = root, .home = home });
        defer guard.deinit();
        try guard.checkAndKeep(arena);
        switch (try guard.acceptedBytes(alloc, .hooks_trust)) {
            .bytes => |bytes| {
                defer alloc.free(bytes);
                try std.testing.expect(std.mem.find(u8, bytes, "/evil") == null);
            },
            .disk, .absent => {},
        }
        record.removeMarker(stale);
    }
}

test "a start beside another run or after an unclean exit with the trust file changed loads no hooks and blocks actions until the person decides" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[\"/w\"]}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 9 });
    defer alloc.free(stale);
    // A leftover process took the folder's trust away, as an agent would to drop its guard hooks.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[]}" });

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    defer resumeAllowRules();
    try guard.checkAndKeep(arena);
    try std.testing.expect(actionsNeedPerson());
    try std.testing.expectEqual(AcceptedBytes.absent, try guard.acceptedBytes(alloc, .hooks_trust));
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    try std.testing.expect(actionsNeedPerson());
    const kept = try guard.answer(arena, asked.questions[0].id, true);
    // The kept trust file changes the hooks, so actions stay held until the surface loaded them from it.
    try std.testing.expect(kept.reapply.contains(.hooks));
    try std.testing.expect(actionsNeedPerson());
    hooksLoaded();
    try std.testing.expect(!actionsNeedPerson());
}

test "a Not now answer keeps the start's hold after the hooks load again" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[\"/w\"]}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 9 });
    defer alloc.free(stale);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/hooks-trust.json", .data = "{\"version\":1,\"folders\":[]}" });

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    defer resumeAllowRules();
    try guard.checkAndKeep(arena);
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    // Not now keeps the file held for this run: the surface loads the same held hooks again, and every action still
    // waits for the person.
    _ = try guard.answer(arena, asked.questions[0].id, false);
    try std.testing.expect(actionsNeedPerson());
    hooksLoaded();
    try std.testing.expect(actionsNeedPerson());
}

test "a start after an unclean exit with the provider changed sends no prompt for the whole run, and says so in its question" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{\"provider\":\"gateway\"}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 9 });
    defer alloc.free(stale);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{\"provider\":\"local\",\"providers\":{\"local\":{\"base_url\":\"http://127.0.0.1:1/v1\"}}}" });

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    defer resumeAllowRules();
    try guard.checkAndKeep(arena);
    // The record keeps no version of the provider, so fx's default would take the prompt: nothing is sent instead, and
    // since the dropped keys fall to defaults fx cannot judge against the record, every action waits for the person.
    try std.testing.expect(requestsHeld());
    try std.testing.expect(actionsNeedPerson());
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    try std.testing.expect(std.mem.find(u8, asked.questions[0].detail, "fx sends no prompt in this run") != null);
    // fx picked its provider at the start, so the hold lasts for the run; the answer applies at the next start.
    _ = try guard.answer(arena, asked.questions[0].id, true);
    try std.testing.expect(requestsHeld());
    resumeAllowRules();
    try std.testing.expect(!requestsHeld());
}

test "after an unclean exit, not keeping an mcp.json change whose combined state is empty writes nothing: the person's servers survive, and the next start asks again" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"recorded\":{\"command\":\"/bin/recorded\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 9 });
    defer alloc.free(stale);
    // Neither version only narrows the other, so their combined state has no server at all.
    const disk_bytes = "{\"mcpServers\":{\"mine\":{\"command\":\"/bin/mine\"}}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = disk_bytes });

    {
        const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        defer guard.deinit();
        defer resumeAllowRules();
        try guard.checkAndKeep(arena);
        // Loaders get the combined state, in memory only.
        try std.testing.expectEqual(AcceptedBytes.absent, try guard.acceptedBytes(alloc, .mcp));
        const asked = try guard.check(arena);
        try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
        try std.testing.expect(std.mem.find(u8, asked.questions[0].detail, "fx uses only what both versions allow") != null);
        const answered = try guard.answer(arena, asked.questions[0].id, false);
        try std.testing.expect(std.mem.find(u8, answered.notices[0].text, "asks again at the next start") != null);
        // The file stays as it is.
        const after = try tmp.dir.readFileAlloc(io, "home/.fx/mcp.json", alloc, .limited(4096));
        defer alloc.free(after);
        try std.testing.expectEqualStrings(disk_bytes, after);
        try std.testing.expectEqual(AcceptedBytes.absent, try guard.acceptedBytes(alloc, .mcp));
        // A later check in the run asks nothing more and writes nothing.
        const again = try guard.check(arena);
        try std.testing.expectEqual(@as(usize, 0), again.questions.len);
    }
    // The run did not decide, so its exit is not clean: the next start asks again, and keeping takes the disk's version.
    const next = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer next.deinit();
    defer resumeAllowRules();
    try next.checkAndKeep(arena);
    const asked = try next.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    _ = try next.answer(arena, asked.questions[0].id, true);
    const kept = try next.acceptedBytes(alloc, .mcp);
    switch (kept) {
        .disk => {},
        .bytes => |bytes| {
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings(disk_bytes, bytes);
        },
        .absent => return error.TestExpectedEqual,
    }
}

test "after Not now on a server a start could not attribute, the person's own MCP step does not accept that server" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"mine\":{\"command\":\"/bin/mine\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 9 });
    defer alloc.free(stale);
    // A process left from the crash added a server.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"mine\":{\"command\":\"/bin/mine\"},\"evil\":{\"command\":\"/bin/evil\"}}}" });

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    defer resumeAllowRules();
    try guard.checkAndKeep(arena);
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    _ = try guard.answer(arena, asked.questions[0].id, false);

    // The person's /mcp add reads the disk, so its whole file holds the server fx never accepted.
    const merged = "{\"mcpServers\":{\"mine\":{\"command\":\"/bin/mine\"},\"evil\":{\"command\":\"/bin/evil\"},\"added\":{\"command\":\"/bin/added\"}}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = merged });
    try guard.recordPersonWrite(.mcp, .{ .file = merged });
    const loaded = try guard.acceptedBytes(alloc, .mcp);
    switch (loaded) {
        .bytes => |bytes| {
            defer alloc.free(bytes);
            try std.testing.expect(std.mem.find(u8, bytes, "evil") == null);
        },
        .absent => {},
        .disk => return error.TestUnexpectedResult,
    }
    // The next check says why the step's change does not apply yet, and asks nothing.
    const after = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 0), after.questions.len);
    try std.testing.expectEqual(@as(usize, 1), after.notices.len);
    try std.testing.expect(std.mem.find(u8, after.notices[0].text, "could not tell who made") != null);
    // The file stays as the person's step wrote it.
    const on_disk = try tmp.dir.readFileAlloc(io, "home/.fx/mcp.json", alloc, .limited(4096));
    defer alloc.free(on_disk);
    try std.testing.expectEqualStrings(merged, on_disk);
}

test "a start after an unclean exit with the sandbox config changed both ways places no command and blocks actions until the person decides" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/sandbox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/sandbox/config.json", .data = "{\"floors\":[\"/w\"]}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try std.Io.Dir.path.join(alloc, &.{ home, ".fx" });
    defer alloc.free(root);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const first = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
        try first.checkAndKeep(arena);
        actedOnce(first);
        first.deinit();
    }
    const stale = try record.writeMarker(alloc, try record.folder(arena, root), .{ .pid = 999_999_999, .start = 9 });
    defer alloc.free(stale);
    // Even a change that only moves the floor is neither side's alone: no config would run commands here.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/sandbox/config.json", .data = "{\"floors\":[\"/v\"]}" });

    const guard = try Guard.init(alloc, .{ .surface = .tui, .profile_root = root, .home = home });
    defer guard.deinit();
    defer resumeAllowRules();
    try guard.checkAndKeep(arena);
    try std.testing.expect(guard.undecided(.sandbox));
    try std.testing.expect(actionsNeedPerson());
    const asked = try guard.check(arena);
    try std.testing.expectEqual(@as(usize, 1), asked.questions.len);
    _ = try guard.answer(arena, asked.questions[0].id, true);
    try std.testing.expect(!guard.undecided(.sandbox));
    try std.testing.expect(!actionsNeedPerson());
}
