//! The hooks runner: loads hook-file snapshots, chooses the hooks that fit
//! an event, checks each hook's trust directly before starting it, runs at
//! most eight hooks at once in the whole process, merges the answers in file
//! order, writes the trace and the hook log, and owns the Notification task.

const std = @import("std");
const hooks_lib = @import("libfx_hooks");
const child_env = @import("../../core/child_env/child_env.zig");
const experiment_build = @import("../../core/config/experiment_build.zig");
const folder_trust = @import("../../core/folder_trust/folder_trust.zig");
const host_target = @import("../../core/hosts/target.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const io_mod = @import("../../core/shared/io.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const loader = @import("loader.zig");
const log_mod = @import("log.zig");
const process = @import("process.zig");
const steps = @import("steps.zig");
const trust = @import("trust.zig");
const testing_fifo = @import("../../core/shared/testing_fifo.zig");

const Allocator = std.mem.Allocator;
const Tag = hooks_lib.Tag;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const included = experiment_build.included and !host_target.is_wasm;

/// The main session's ID, the working folder, and the agent that does the
/// step for the trace. For a subagent, `session_id` is the main session's ID
/// and `agent` is the child's ID.
pub const Scope = struct {
    session_id: []const u8,
    cwd: []const u8,
    agent: []const u8 = "",
};

pub const Cancel = loader.Cancel;

pub const Check = struct {
    stop: ?[]const u8 = null,
    messages: []const []const u8 = &.{},
};

pub const PermissionResult = steps.PermissionResult;
pub const PermissionBy = steps.PermissionBy;

/// The trace steps that the caller writes through `Hooks.step`.
pub const Step = union(enum) {
    permission: struct { call: []const u8, result: PermissionResult, by: PermissionBy },
    tool_start: []const u8,
    tool_end: []const u8,
    model_request: u32,
    question: hooks_lib.NotificationKind,
    turn_end,
};

/// Where a Notification hook's broken message goes, for the session whose run
/// it belongs to.
pub const NoticeSink = struct {
    ctx: *anyopaque,
    deliver: *const fn (ctx: *anyopaque, session_id: []const u8, text: []const u8) void,
};

pub const Options = struct {
    enabled: bool = false,
    home: ?[]const u8 = null,
    place: hooks_lib.Place = .elsewhere,
    notice_sink: ?NoticeSink = null,
};

const NoticeTask = struct {
    hooks: *Hooks,
    arena: std.heap.ArenaAllocator,
    event: hooks_lib.Payload(.notification),
    scope: Scope,
    snapshot: ?*const loader.Snapshot,
    prepared: bool = false,
    run_id: u32 = 0,
    matched: []const loader.Entry = &.{},
    caller_policy: ?i32 = null,
    done: std.Io.Event = .unset,

    fn run(self: *NoticeTask) void {
        const io = io_mod.getIo();
        defer self.done.set(io);
        const policy = io_mod.dataless_policy.adopt(self.caller_policy);
        defer policy.restore();
        const arena = self.arena.allocator();
        const snapshot = self.snapshot orelse self.hooks.loadSnapshot(self.scope, Cancel.none) catch |err| {
            debug_trace.logf("hooks", "notification hook run ended with {s}", .{@errorName(err)});
            return;
        };
        const stop = self.hooks.stopTextFor(arena, snapshot) catch |err| {
            debug_trace.logf("hooks", "notification hook run ended with {s}", .{@errorName(err)});
            return;
        };
        if (stop) |text| {
            if (self.hooks.notice_sink) |sink| sink.deliver(sink.ctx, self.scope.session_id, text);
            return;
        }
        const outcome = if (self.prepared)
            runMatched(self.hooks, arena, snapshot, .notification, self.event, self.scope, Cancel.none, self.run_id, self.matched)
        else
            runWithSnapshot(self.hooks, arena, snapshot, .notification, self.event, self.scope, Cancel.none);
        const result = outcome catch |err| {
            debug_trace.logf("hooks", "notification hook run ended with {s}", .{@errorName(err)});
            return;
        };
        if (self.hooks.notice_sink) |sink| {
            for (result.messages) |message| sink.deliver(sink.ctx, self.scope.session_id, message);
        }
    }
};

var process_running: std.atomic.Value(usize) = .init(0);

pub const Hooks = struct {
    alloc: Allocator = std.heap.page_allocator,
    enabled: bool = false,
    home: ?[]u8 = null,
    place: hooks_lib.Place = .elsewhere,
    notice_sink: ?NoticeSink = null,
    /// Held while a hook file or the trust file is read, so it can be slow. It guards `gate` and `snapshots`.
    /// Take it before `admin`, and never on the thread that reads keys.
    load_mutex: std.Io.Mutex = .init,
    /// Guards `active` and `seen`. Nothing that waits runs under it.
    admin: std.Io.Mutex = .init,
    gate: ?trust.Gate = null,
    snapshots: std.ArrayList(*loader.Snapshot) = .empty,
    active: std.ArrayList(*loader.Snapshot) = .empty,
    /// One key for each message that a session was shown: the session ID, a NUL byte, and the text.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    log_mutex: std.Io.Mutex = .init,
    trace_mutex: std.Io.Mutex = .init,
    tasks_mutex: std.Io.Mutex = .init,
    tasks: std.ArrayList(*NoticeTask) = .empty,
    notify_group: std.Io.Group = .init,
    next_run: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),

    pub fn init(alloc: Allocator, options: Options) Allocator.Error!Hooks {
        if (comptime !included) return .{};
        var hooks: Hooks = .{
            .alloc = alloc,
            .enabled = options.enabled,
            .place = options.place,
            .notice_sink = options.notice_sink,
        };
        if (!options.enabled) return hooks;
        if (options.home) |path| {
            hooks.home = try alloc.dupe(u8, path);
            errdefer if (hooks.home) |copy| alloc.free(copy);
            hooks.gate = try trust.Gate.init(alloc, path);
        }
        return hooks;
    }

    pub fn deinit(self: *Hooks) void {
        if (comptime !included) return;
        self.stop.store(true, .release);
        const io = io_mod.getIo();
        self.tasks_mutex.lockUncancelable(io);
        self.notify_group.await(io) catch {};
        for (self.tasks.items) |task| {
            task.arena.deinit();
            self.alloc.destroy(task);
        }
        self.tasks.clearRetainingCapacity();
        self.tasks.deinit(self.alloc);
        self.tasks_mutex.unlock(io);

        if (self.gate) |*gate| gate.deinit();
        for (self.snapshots.items) |snapshot| snapshot.deinit();
        self.snapshots.deinit(self.alloc);
        self.active.deinit(self.alloc);
        var shown = self.seen.keyIterator();
        while (shown.next()) |key| self.alloc.free(key.*);
        self.seen.deinit(self.alloc);
        if (self.home) |path| self.alloc.free(path);
        self.* = .{};
    }

    pub fn check(self: *Hooks, arena: Allocator, at: Scope, cancel: Cancel) error{ OutOfMemory, Cancelled }!Check {
        if (comptime !included) return .{};
        if (!self.enabled) return .{};
        if (cancel.requested() or self.stop.load(.acquire)) return error.Cancelled;
        const snapshot = try self.loadSnapshot(at, cancel);
        const report = try loader.report(arena, snapshot, self.place);
        if (report.stop) |stop| return .{ .stop = stop };
        const fresh = try self.dedupeMessages(arena, at.session_id, report.messages);
        return .{ .messages = fresh };
    }

    fn loadSnapshot(self: *Hooks, at: Scope, cancel: Cancel) error{ OutOfMemory, Cancelled }!*loader.Snapshot {
        const io = io_mod.getIo();
        self.load_mutex.lockUncancelable(io);
        defer self.load_mutex.unlock(io);
        if (cancel.requested()) return error.Cancelled;
        var empty_store: folder_trust.Store = .{};
        defer empty_store.deinit(self.alloc);
        const view: trust.View = if (self.gate) |*gate|
            try gate.newest()
        else
            .{ .ok = &empty_store };
        const old = self.currentSnapshot(at.cwd);
        const snapshot = try loader.load(self.alloc, old, self.home, at.cwd, view, traceAgent(at), cancel);
        if (cancel.requested()) {
            if (snapshot != old) snapshot.deinit();
            return error.Cancelled;
        }
        if (snapshot == old) return snapshot;
        self.publish(old, snapshot) catch |err| {
            snapshot.deinit();
            return err;
        };
        return snapshot;
    }

    /// Makes `snapshot` the active one in place of `old`. On an error nothing changed. The caller holds `load_mutex`.
    fn publish(self: *Hooks, old: ?*loader.Snapshot, snapshot: *loader.Snapshot) Allocator.Error!void {
        try self.snapshots.ensureUnusedCapacity(self.alloc, 1);
        const io = io_mod.getIo();
        self.admin.lockUncancelable(io);
        defer self.admin.unlock(io);
        if (old) |previous| {
            const index = std.mem.findScalar(*loader.Snapshot, self.active.items, previous).?;
            self.active.items[index] = snapshot;
        } else {
            try self.active.append(self.alloc, snapshot);
        }
        self.snapshots.appendAssumeCapacity(snapshot);
    }

    fn currentSnapshot(self: *Hooks, cwd: []const u8) ?*loader.Snapshot {
        const io = io_mod.getIo();
        self.admin.lockUncancelable(io);
        defer self.admin.unlock(io);
        return self.activeSnapshot(cwd);
    }

    fn stopTextFor(self: *Hooks, arena: Allocator, snapshot: *const loader.Snapshot) Allocator.Error!?[]const u8 {
        if (!stopCondition(snapshot)) return null;
        const report = try loader.report(arena, snapshot, self.place);
        return report.stop;
    }

    fn activeSnapshot(self: *Hooks, cwd: []const u8) ?*loader.Snapshot {
        for (self.active.items) |snapshot| {
            if (std.mem.eql(u8, snapshot.lookup_key, cwd)) return snapshot;
        }
        return null;
    }

    /// The messages that this session has not seen yet, which now count as seen. On an error none of them does.
    fn dedupeMessages(self: *Hooks, arena: Allocator, session_id: []const u8, messages: []const []const u8) Allocator.Error![]const []const u8 {
        const fresh = try arena.alloc([]const u8, messages.len);
        const keys = try arena.alloc([]const u8, messages.len);
        const io = io_mod.getIo();
        self.admin.lockUncancelable(io);
        defer self.admin.unlock(io);
        try self.seen.ensureUnusedCapacity(self.alloc, @intCast(messages.len));
        var count: usize = 0;
        errdefer for (keys[0..count]) |key| {
            _ = self.seen.remove(key);
            self.alloc.free(key);
        };
        for (messages) |message| {
            const key = try std.mem.concat(self.alloc, u8, &.{ session_id, "\x00", message });
            if (self.seen.getOrPutAssumeCapacity(key).found_existing) {
                self.alloc.free(key);
                continue;
            }
            keys[count] = key;
            fresh[count] = message;
            count += 1;
        }
        return fresh[0..count];
    }

    /// Whether a loaded PreToolUse hook that would run matches `tool_name`.
    /// Reads no hook file and starts no hook.
    pub fn matchesPreToolUse(self: *Hooks, tool_name: []const u8) bool {
        if (comptime !included) return false;
        if (!self.enabled) return false;
        const io = io_mod.getIo();
        self.admin.lockUncancelable(io);
        defer self.admin.unlock(io);
        for (self.active.items) |snapshot| {
            for (snapshot.entries) |entry| {
                if (entry.hook.event != .pre_tool_use) continue;
                if (entry.trust_state != .trusted and entry.trust_state != .changed) continue;
                if (hooks_lib.fits(entry.hook, .pre_tool_use, tool_name)) return true;
            }
        }
        return false;
    }

    pub fn listens(self: *Hooks, tag: Tag) bool {
        if (comptime !included) return false;
        if (!self.enabled) return false;
        const io = io_mod.getIo();
        self.admin.lockUncancelable(io);
        defer self.admin.unlock(io);
        for (self.active.items) |snapshot| {
            for (snapshot.entries) |entry| {
                if (entry.hook.event == tag and entry.trust_state != .disabled) return true;
            }
        }
        return false;
    }

    pub fn run(
        self: *Hooks,
        arena: Allocator,
        comptime tag: Tag,
        event: hooks_lib.Payload(tag),
        at: Scope,
        cancel: Cancel,
    ) error{ OutOfMemory, Cancelled }!hooks_lib.Outcome(tag) {
        if (comptime !included) return .{};
        if (!self.enabled) return .{};
        if (cancel.requested() or self.stop.load(.acquire)) return error.Cancelled;
        const snapshot = self.currentSnapshot(at.cwd) orelse try self.loadSnapshot(at, cancel);
        if (try self.stopTextFor(arena, snapshot)) |stop| return stopOutcome(arena, tag, stop);
        return runWithSnapshot(self, arena, snapshot, tag, event, at, cancel);
    }

    pub fn notify(self: *Hooks, event: hooks_lib.Payload(.notification), at: Scope) bool {
        if (comptime !included) return false;
        if (!self.enabled) return false;
        const snapshot = self.currentSnapshot(at.cwd);
        if (snapshot) |found| {
            if (!stopCondition(found) and !hasNotificationListener(found)) return false;
        }
        return self.startNotice(event, at, snapshot) catch |err| {
            debug_trace.logf("hooks", "dropped notification hook run: {s}", .{@errorName(err)});
            return false;
        };
    }

    const StartNoticeError = Allocator.Error || std.Io.ConcurrentError;

    fn startNotice(self: *Hooks, event: hooks_lib.Payload(.notification), at: Scope, snapshot: ?*const loader.Snapshot) StartNoticeError!bool {
        const task = try buildNoticeTask(self, event, at, snapshot);
        var owned = true;
        errdefer if (owned) self.destroyNoticeTask(task);
        if (snapshot) |found| {
            if (!stopCondition(found)) {
                const arena = task.arena.allocator();
                const matched = try matchNotification(arena, found);
                if (matched.len == 0) {
                    self.destroyNoticeTask(task);
                    owned = false;
                    return false;
                }
                task.matched = matched;
                task.run_id = try fireAndMatch(self, arena, traceAgent(task.scope), .notification, task.event, matched);
                task.prepared = true;
            }
        }
        const io = io_mod.getIo();
        self.tasks_mutex.lockUncancelable(io);
        self.pruneDoneLocked();
        self.tasks.append(self.alloc, task) catch |err| {
            self.tasks_mutex.unlock(io);
            return err;
        };
        self.notify_group.concurrent(io, NoticeTask.run, .{task}) catch |err| {
            _ = self.tasks.pop();
            self.tasks_mutex.unlock(io);
            return err;
        };
        owned = false;
        self.tasks_mutex.unlock(io);
        return true;
    }

    fn destroyNoticeTask(self: *Hooks, task: *NoticeTask) void {
        task.arena.deinit();
        self.alloc.destroy(task);
    }

    fn pruneDoneLocked(self: *Hooks) void {
        var index: usize = 0;
        while (index < self.tasks.items.len) {
            const task = self.tasks.items[index];
            if (task.done.isSet()) {
                self.destroyNoticeTask(task);
                self.tasks.items[index] = self.tasks.items[self.tasks.items.len - 1];
                _ = self.tasks.pop();
            } else index += 1;
        }
    }

    fn writeLog(self: *Hooks, event: []const u8, hook: []const u8, decision: []const u8, time_ms: i64, duration_ms: i64) void {
        const home = self.home orelse return;
        const io = io_mod.getIo();
        self.log_mutex.lockUncancelable(io);
        defer self.log_mutex.unlock(io);
        log_mod.append(self.alloc, home, .{
            .time_ms = time_ms,
            .event = event,
            .hook = hook,
            .decision = decision,
            .duration_ms = duration_ms,
        });
    }

    pub fn step(self: *Hooks, at: Scope, what: Step) void {
        if (comptime !included) return;
        if (!self.enabled) return;
        const agent = traceAgent(at);
        switch (what) {
            .permission => |permission| steps.permission(agent, permission.call, permission.result, permission.by),
            .tool_start => |call| steps.tool_start(agent, call),
            .tool_end => |call| steps.tool_end(agent, call),
            .model_request => |n| steps.model_request(agent, n),
            .question => |kind| steps.question(agent, kind),
            .turn_end => steps.turn_end(agent),
        }
    }

    fn trustNow(self: *Hooks, snapshot: *const loader.Snapshot, entry: loader.Entry) Allocator.Error!steps.TrustState {
        const io = io_mod.getIo();
        if (self.gate) |*gate| {
            self.load_mutex.lockUncancelable(io);
            defer self.load_mutex.unlock(io);
            const now = gate.stateNow(snapshot.workspace_root, entry.file_path, entry.source, entry.hook) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            return switch (now) {
                .trusted => .trusted,
                .changed => .changed,
                .new => if (entry.trust_state == .new) .new else .changed,
                .disabled => if (entry.trust_state == .new) .new else .changed,
            };
        }
        return switch (entry.trust_state) {
            .trusted => .trusted,
            .new => .new,
            .changed => .changed,
            .disabled => .changed,
        };
    }
};

fn traceAgent(at: Scope) []const u8 {
    if (at.agent.len > 0) return at.agent;
    if (at.session_id.len > 0) return at.session_id;
    return "main";
}

fn cancelled(cancel: Cancel, hooks: *Hooks) bool {
    return cancel.requested() or hooks.stop.load(.acquire);
}

fn reserveSlot() bool {
    var current = process_running.load(.acquire);
    while (current < hooks_lib.limits.max_hooks_running) {
        if (process_running.cmpxchgWeak(current, current + 1, .acq_rel, .acquire)) |actual| {
            current = actual;
            continue;
        }
        return true;
    }
    return false;
}

fn releaseSlot() void {
    _ = process_running.fetchSub(1, .acq_rel);
}

fn callIdOf(comptime tag: Tag, event: hooks_lib.Payload(tag)) ?[]const u8 {
    return switch (tag) {
        .pre_tool_use => event.tool_use_id,
        .post_tool_use => event.tool_use_id,
        else => null,
    };
}

fn fitsEvent(hook: hooks_lib.Hook, comptime tag: Tag, event: hooks_lib.Payload(tag)) bool {
    return switch (tag) {
        .pre_tool_use => hooks_lib.fits(hook, tag, event.tool_name) or
            (event.tool_permission_name != null and hooks_lib.fits(hook, tag, event.tool_permission_name)),
        .post_tool_use => hooks_lib.fits(hook, tag, event.tool_name) or
            (event.tool_permission_name != null and hooks_lib.fits(hook, tag, event.tool_permission_name)),
        else => hooks_lib.fits(hook, tag, null),
    };
}

fn defaultAction(comptime tag: Tag) steps.Action {
    return switch (tag) {
        .pre_tool_use => .ask,
        .post_tool_use => .none,
        .user_prompt_submit => .send,
        .session_start => .none,
        .stop => .end,
        .notification => .none,
    };
}

fn resultValue(comptime tag: Tag, outcome: hooks_lib.Outcome(tag)) steps.ResultValue {
    return switch (tag) {
        .pre_tool_use => if (outcome.deny != null) .deny else if (outcome.allow) .allow else .none,
        .user_prompt_submit => if (outcome.deny != null) .deny else if (outcome.context != null) .context else .none,
        .post_tool_use, .session_start => if (outcome.context != null) .context else .none,
        .stop => if (outcome.continue_reason != null) .@"continue" else .none,
        .notification => unreachable,
    };
}

fn actionFor(comptime tag: Tag, outcome: hooks_lib.Outcome(tag)) steps.Action {
    return switch (tag) {
        .pre_tool_use => if (outcome.deny != null) .block else if (outcome.allow) .allow else .ask,
        .post_tool_use, .session_start => if (outcome.context != null) .add else .none,
        .user_prompt_submit => if (outcome.deny != null) .block else .send,
        .stop => if (outcome.continue_reason != null) .@"continue" else .end,
        .notification => unreachable,
    };
}

fn answerValue(answer: hooks_lib.Answer) steps.AnswerValue {
    return switch (answer) {
        .none => .none,
        .allow => .allow,
        .deny => .deny,
        .context => .context,
        .@"continue" => .@"continue",
        .broken => .broken,
    };
}

fn answerLogDecision(answer: hooks_lib.Answer) []const u8 {
    return switch (answer) {
        .none => "none",
        .allow => "allow",
        .deny => "deny",
        .context => "context",
        .@"continue" => "continue",
        .broken => "broken",
    };
}

fn safeText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return text_utils.dupeTerminalSafeText(arena, text);
}

fn safeCause(arena: Allocator, cause: hooks_lib.Cause) Allocator.Error!hooks_lib.Cause {
    return switch (cause) {
        .exit_code => |value| .{ .exit_code = .{
            .code = value.code,
            .stderr_first_line = try safeText(arena, value.stderr_first_line),
        } },
        .unknown_key => |value| .{ .unknown_key = try safeText(arena, value) },
        .not_text => |value| .{ .not_text = try safeText(arena, value) },
        .duplicate_key => |value| .{ .duplicate_key = try safeText(arena, value) },
        .wrong_decision => |value| .{ .wrong_decision = try safeText(arena, value) },
        .missing_program => |value| .{ .missing_program = try safeText(arena, value) },
        .not_executable => |value| .{ .not_executable = try safeText(arena, value) },
        .not_a_program => |value| .{ .not_a_program = try safeText(arena, value) },
        .missing_interpreter => |value| .{ .missing_interpreter = try safeText(arena, value) },
        .other => |value| .{ .other = try safeText(arena, value) },
        else => cause,
    };
}

fn safeDenial(arena: Allocator, denial: hooks_lib.Denial) Allocator.Error!hooks_lib.Denial {
    return switch (denial) {
        .denied => |value| .{ .denied = .{
            .hook = try safeText(arena, value.hook),
            .reason = try safeText(arena, value.reason),
        } },
        .broken => |value| .{ .broken = .{
            .hook = try safeText(arena, value.hook),
            .cause = try safeCause(arena, value.cause),
        } },
        .changed => |value| .{ .changed = .{ .hook = try safeText(arena, value.hook) } },
    };
}

fn safeOutcome(arena: Allocator, comptime tag: Tag, outcome: hooks_lib.Outcome(tag)) Allocator.Error!hooks_lib.Outcome(tag) {
    var result = outcome;
    switch (tag) {
        .pre_tool_use, .user_prompt_submit => {
            if (outcome.deny) |deny| result.deny = try safeDenial(arena, deny);
        },
        else => {},
    }
    switch (tag) {
        .user_prompt_submit, .post_tool_use, .session_start => {
            if (outcome.context) |context| result.context = try safeText(arena, context);
        },
        .stop => {
            if (outcome.continue_reason) |reason| result.continue_reason = try safeText(arena, reason);
        },
        else => {},
    }
    if (outcome.messages.len > 0) {
        const messages = try arena.alloc([]const u8, outcome.messages.len);
        for (outcome.messages, 0..) |message, index| messages[index] = try safeText(arena, message);
        result.messages = messages;
    }
    return result;
}

fn maskString(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return text_utils.maskSecrets(arena, text);
}

fn maskJson(arena: Allocator, value: *std.json.Value, depth: usize) Allocator.Error!bool {
    if (depth >= json_depth.stringify_max_depth) return false;
    switch (value.*) {
        .string => |text| {
            value.* = .{ .string = try maskString(arena, text) };
            return true;
        },
        .array => |*list| {
            for (list.items) |*item| if (!try maskJson(arena, item, depth + 1)) return false;
            return true;
        },
        .object => |*map| {
            var masked: std.json.ObjectMap = .empty;
            var iterator = map.iterator();
            while (iterator.next()) |entry| {
                const key = try maskString(arena, entry.key_ptr.*);
                if (masked.contains(key)) return false;
                var child = entry.value_ptr.*;
                if (!try maskJson(arena, &child, depth + 1)) return false;
                try masked.put(arena, key, child);
            }
            value.* = .{ .object = masked };
            return true;
        },
        else => return true,
    }
}

fn maskRawToolInput(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const masked = try maskString(arena, text);
    return std.json.Stringify.valueAlloc(arena, masked, .{});
}

fn maskToolInput(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (json_depth.exceedsDepth(text, json_depth.stringify_max_depth)) return maskRawToolInput(arena, text);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .parse_numbers = false }) catch {
        return maskRawToolInput(arena, text);
    };
    var value = parsed;
    if (!try maskJson(arena, &value, 0)) return maskRawToolInput(arena, text);
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn maskEvent(arena: Allocator, comptime tag: Tag, event: hooks_lib.Payload(tag)) Allocator.Error!hooks_lib.Payload(tag) {
    return switch (tag) {
        .pre_tool_use => .{
            .tool_use_id = try maskString(arena, event.tool_use_id),
            .tool_name = try maskString(arena, event.tool_name),
            .tool_input = try maskToolInput(arena, event.tool_input),
            .tool_permission_name = if (event.tool_permission_name) |name| try maskString(arena, name) else null,
        },
        .post_tool_use => .{
            .tool_use_id = try maskString(arena, event.tool_use_id),
            .tool_name = try maskString(arena, event.tool_name),
            .tool_input = try maskToolInput(arena, event.tool_input),
            .tool_result = try maskString(arena, event.tool_result),
            .tool_permission_name = if (event.tool_permission_name) |name| try maskString(arena, name) else null,
        },
        .user_prompt_submit => .{ .prompt = try maskString(arena, event.prompt) },
        .stop => event,
        .session_start => {},
        .notification => .{ .kind = event.kind, .message = try maskString(arena, event.message) },
    };
}

fn hashPrefix(arena: Allocator, input: []const u8) Allocator.Error![]const u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(input, &digest, .{});
    const hex = "0123456789abcdef";
    const out = try arena.alloc(u8, 8);
    for (digest[0..4], 0..) |byte, index| {
        out[index * 2] = hex[byte >> 4];
        out[index * 2 + 1] = hex[byte & 0x0f];
    }
    return out;
}

fn buildEnvironment(arena: Allocator) Allocator.Error!std.process.Environ.Map {
    var env = io_mod.cloneEnvironMap(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => std.process.Environ.Map.init(arena),
    };
    errdefer env.deinit();
    child_env.apply(&env, .{}, .{ .identity = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (env.get("PATH") == null) try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn resolveCommand(arena: Allocator, command: []const u8, file_path: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.startsWith(u8, command, "./")) return command;
    const dir = std.Io.Dir.path.dirname(file_path) orelse ".";
    return std.Io.Dir.path.join(arena, &.{ dir, command[2..] });
}

fn joinHookNames(arena: Allocator, hooks: []const loader.Entry) Allocator.Error![]const u8 {
    if (hooks.len == 0) return "-";
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    for (hooks, 0..) |entry, index| {
        if (index > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
        out.writer.writeAll(entry.hook.id) catch return error.OutOfMemory;
    }
    return arena.dupe(u8, out.written());
}

fn hasNotificationListener(snapshot: *const loader.Snapshot) bool {
    for (snapshot.entries) |entry| {
        if (entry.hook.event == .notification and entry.trust_state != .disabled) return true;
    }
    return false;
}

fn stopCondition(snapshot: *const loader.Snapshot) bool {
    return snapshot.own.state == .invalid or snapshot.project.state == .invalid or
        (snapshot.trust_failed != null and (snapshot.own.exists or snapshot.project.exists));
}

fn matchNotification(arena: Allocator, snapshot: *const loader.Snapshot) Allocator.Error![]loader.Entry {
    var list: std.ArrayList(loader.Entry) = .empty;
    for (snapshot.entries) |entry| {
        if (entry.hook.event != .notification or entry.trust_state == .disabled) continue;
        try list.append(arena, entry);
    }
    return list.toOwnedSlice(arena);
}

fn buildNoticeTask(hooks: *Hooks, event: hooks_lib.Payload(.notification), at: Scope, snapshot: ?*const loader.Snapshot) Allocator.Error!*NoticeTask {
    const task = try hooks.alloc.create(NoticeTask);
    errdefer hooks.alloc.destroy(task);
    task.* = .{
        .hooks = hooks,
        .arena = std.heap.ArenaAllocator.init(hooks.alloc),
        .event = undefined,
        .scope = undefined,
        .snapshot = snapshot,
        .caller_policy = io_mod.dataless_policy.threadValue(),
    };
    errdefer task.arena.deinit();
    const arena = task.arena.allocator();
    const message = try arena.dupe(u8, event.message);
    task.event = .{ .kind = event.kind, .message = message };
    task.scope = .{
        .session_id = try arena.dupe(u8, at.session_id),
        .cwd = try arena.dupe(u8, at.cwd),
        .agent = try arena.dupe(u8, at.agent),
    };
    return task;
}

fn stopOutcome(arena: Allocator, comptime tag: Tag, stop: []const u8) Allocator.Error!hooks_lib.Outcome(tag) {
    switch (tag) {
        .pre_tool_use, .user_prompt_submit => return .{ .deny = .{ .denied = .{ .hook = "", .reason = stop } } },
        else => {
            const messages = try arena.alloc([]const u8, 1);
            messages[0] = stop;
            return .{ .messages = messages };
        },
    }
}

fn fireAndMatch(
    hooks: *Hooks,
    arena: Allocator,
    agent: []const u8,
    comptime tag: Tag,
    event: hooks_lib.Payload(tag),
    matched: []const loader.Entry,
) Allocator.Error!u32 {
    const names = try joinHookNames(arena, matched);
    const io = io_mod.getIo();
    hooks.trace_mutex.lockUncancelable(io);
    defer hooks.trace_mutex.unlock(io);
    const run_id = hooks.next_run.fetchAdd(1, .monotonic) + 1;
    steps.fire(agent, run_id, tag, callIdOf(tag, event));
    steps.match(agent, run_id, names);
    return run_id;
}

fn Shared(comptime tag: Tag) type {
    return struct {
        hooks: *Hooks,
        snapshot: *const loader.Snapshot,
        event: hooks_lib.Payload(tag),
        at: Scope,
        stdin: []const u8,
        input_hash: []const u8,
        environment: *const std.process.Environ.Map,
        cancel: Cancel,
        run_id: u32,
        caller_policy: ?i32,
    };
}

const DirectLog = struct { alloc: Allocator, home: []const u8 };
const LogTarget = union(enum) { hooks: *Hooks, direct: DirectLog };
const TraceRun = struct { agent: []const u8, run_id: u32, input_hash: []const u8 };
const CommandRun = struct { answer: ?hooks_lib.Answer = null, duration_ms: i64, stopped: bool };

fn writeRunLog(target: LogTarget, event: []const u8, hook: []const u8, decision: []const u8, time_ms: i64, duration_ms: i64) void {
    switch (target) {
        .hooks => |hooks| hooks.writeLog(event, hook, decision, time_ms, duration_ms),
        .direct => |direct| log_mod.append(direct.alloc, direct.home, .{
            .time_ms = time_ms,
            .event = event,
            .hook = hook,
            .decision = decision,
            .duration_ms = duration_ms,
        }),
    }
}

fn runCommand(
    arena: Allocator,
    comptime tag: Tag,
    file_path: []const u8,
    hook: hooks_lib.Hook,
    stdin: []const u8,
    at: Scope,
    environment: *const std.process.Environ.Map,
    cancel: Cancel,
    stop_extra: ?*const std.atomic.Value(bool),
    log_target: LogTarget,
    trace: ?TraceRun,
) Allocator.Error!CommandRun {
    const io = io_mod.getIo();
    const command = try resolveCommand(arena, hook.command, file_path);
    const started_wall_ms = io_mod.milliTimestamp();
    const started_ms = io_mod.awakeMilliTimestamp();
    if (trace) |run| steps.start(run.agent, run.run_id, hook.id, run.input_hash);
    const finished = try process.runProcess(arena, io, .{
        .command = command,
        .args = hook.args,
        .cwd = at.cwd,
        .environment = environment,
        .input = stdin,
        .timeout_seconds = hook.timeout,
        .cancel_extra = stop_extra,
    }, cancel.flag);
    const duration_ms = io_mod.awakeMilliTimestamp() - started_ms;
    if (trace) |run| steps.exit(run.agent, run.run_id, hook.id, finished.exit);
    if (finished.exit == .stopped) {
        writeRunLog(log_target, tag.fileName(), hook.id, "stopped", started_wall_ms, duration_ms);
        return .{ .duration_ms = duration_ms, .stopped = true };
    }
    const answer = try hooks_lib.readAnswer(arena, tag, finished.exit, finished.output);
    if (trace) |run| steps.answer(run.agent, run.run_id, hook.id, answerValue(answer));
    writeRunLog(log_target, tag.fileName(), hook.id, answerLogDecision(answer), started_wall_ms, duration_ms);
    return .{ .answer = answer, .duration_ms = duration_ms, .stopped = false };
}

fn TaskSlot(comptime tag: Tag) type {
    return struct {
        shared: *Shared(tag),
        entry: loader.Entry,
        arena: std.heap.ArenaAllocator,
        verdict: ?hooks_lib.Verdict = null,
        stopped: bool = false,
        oom: bool = false,

        const Self = @This();

        fn threadMain(self: *Self) void {
            self.run() catch {
                self.oom = true;
            };
        }

        fn acquire(self: *Self) bool {
            while (true) {
                if (cancelled(self.shared.cancel, self.shared.hooks)) return false;
                if (reserveSlot()) return true;
                io_mod.sleep(std.time.ns_per_ms);
            }
        }

        fn run(self: *Self) Allocator.Error!void {
            const policy = io_mod.dataless_policy.adopt(self.shared.caller_policy);
            defer policy.restore();
            const hooks = self.shared.hooks;
            const agent = traceAgent(self.shared.at);
            const hook = self.entry.hook;
            if (!self.acquire()) {
                self.stopped = true;
                return;
            }
            defer releaseSlot();
            if (cancelled(self.shared.cancel, hooks)) {
                self.stopped = true;
                return;
            }
            const trust_state = try hooks.trustNow(self.shared.snapshot, self.entry);
            steps.trust(agent, self.shared.run_id, hook.id, trust_state);
            switch (trust_state) {
                .trusted => {
                    const arena = self.arena.allocator();
                    const command_run = try runCommand(
                        arena,
                        tag,
                        self.entry.file_path,
                        hook,
                        self.shared.stdin,
                        self.shared.at,
                        self.shared.environment,
                        self.shared.cancel,
                        &hooks.stop,
                        .{ .hooks = hooks },
                        .{ .agent = agent, .run_id = self.shared.run_id, .input_hash = self.shared.input_hash },
                    );
                    if (command_run.stopped) {
                        self.stopped = true;
                        return;
                    }
                    self.verdict = .{ .answer = command_run.answer.? };
                },
                .changed => {
                    steps.answer(agent, self.shared.run_id, hook.id, .changed);
                    self.verdict = .changed;
                },
                .new => {},
            }
        }
    };
}

/// The answer and duration of one hook run through the same process, masking,
/// environment, folder, and answer code as a real event.
const SingleResult = struct {
    answer: hooks_lib.Answer,
    duration_ms: i64,
};

pub fn runSingle(
    arena: Allocator,
    home: []const u8,
    file_path: []const u8,
    hook: hooks_lib.Hook,
    comptime tag: Tag,
    event: hooks_lib.Payload(tag),
    at: Scope,
    cancel: Cancel,
) error{ OutOfMemory, Cancelled }!SingleResult {
    const masked = try maskEvent(arena, tag, event);
    const stdin = try hooks_lib.encodeInput(arena, tag, masked, at.session_id, at.cwd);
    var environment = try buildEnvironment(arena);
    defer environment.deinit();
    const run = try runCommand(
        arena,
        tag,
        file_path,
        hook,
        stdin,
        at,
        &environment,
        cancel,
        null,
        .{ .direct = .{ .alloc = arena, .home = home } },
        null,
    );
    if (run.stopped) return error.Cancelled;
    return .{ .answer = run.answer.?, .duration_ms = run.duration_ms };
}

fn runWithSnapshot(
    hooks: *Hooks,
    arena: Allocator,
    snapshot: *const loader.Snapshot,
    comptime tag: Tag,
    event: hooks_lib.Payload(tag),
    at: Scope,
    cancel: Cancel,
) error{ OutOfMemory, Cancelled }!hooks_lib.Outcome(tag) {
    const io = io_mod.getIo();
    const agent = traceAgent(at);
    var listener_count: usize = 0;
    for (snapshot.entries) |entry| {
        if (entry.hook.event == tag and entry.trust_state != .disabled) listener_count += 1;
    }
    if (listener_count == 0) return .{};

    if (tag == .stop and event.continuations >= hooks_lib.limits.max_stop_continuations) {
        hooks.trace_mutex.lockUncancelable(io);
        defer hooks.trace_mutex.unlock(io);
        const run_id = hooks.next_run.fetchAdd(1, .monotonic) + 1;
        steps.fire(agent, run_id, .stop, null);
        steps.act(agent, run_id, .end);
        return .{};
    }

    var matched: std.ArrayList(loader.Entry) = .empty;
    defer matched.deinit(arena);
    for (snapshot.entries) |entry| {
        if (entry.hook.event != tag or entry.trust_state == .disabled) continue;
        if (!fitsEvent(entry.hook, tag, event)) continue;
        try matched.append(arena, entry);
    }
    const run_id = try fireAndMatch(hooks, arena, agent, tag, event, matched.items);
    return runMatched(hooks, arena, snapshot, tag, event, at, cancel, run_id, matched.items);
}

fn runMatched(
    hooks: *Hooks,
    arena: Allocator,
    snapshot: *const loader.Snapshot,
    comptime tag: Tag,
    event: hooks_lib.Payload(tag),
    at: Scope,
    cancel: Cancel,
    run_id: u32,
    matched: []const loader.Entry,
) error{ OutOfMemory, Cancelled }!hooks_lib.Outcome(tag) {
    const io = io_mod.getIo();
    const agent = traceAgent(at);
    if (matched.len == 0) {
        if (tag != .notification) steps.act(agent, run_id, defaultAction(tag));
        return .{};
    }

    const masked_event = try maskEvent(arena, tag, event);
    const stdin = try hooks_lib.encodeInput(arena, tag, masked_event, at.session_id, at.cwd);
    const input_hash = try hashPrefix(arena, stdin);
    var environment = try buildEnvironment(arena);
    defer environment.deinit();

    const SharedTag = Shared(tag);
    var shared: SharedTag = .{
        .hooks = hooks,
        .snapshot = snapshot,
        .event = masked_event,
        .at = at,
        .stdin = stdin,
        .input_hash = input_hash,
        .environment = &environment,
        .cancel = cancel,
        .run_id = run_id,
        .caller_policy = io_mod.dataless_policy.threadValue(),
    };
    const Task = TaskSlot(tag);
    const tasks = try arena.alloc(Task, matched.len);
    for (tasks, matched) |*task, entry| {
        task.* = .{
            .shared = &shared,
            .entry = entry,
            .arena = std.heap.ArenaAllocator.init(hooks.alloc),
        };
    }
    defer for (tasks) |*task| task.arena.deinit();
    var group: std.Io.Group = .init;
    for (tasks) |*task| {
        group.concurrent(io, Task.threadMain, .{task}) catch {
            task.threadMain();
        };
    }
    group.await(io) catch {};

    for (tasks) |task| {
        if (task.oom) return error.OutOfMemory;
    }

    var any_stopped = false;
    for (tasks) |task| {
        if (task.stopped) any_stopped = true;
    }
    if (tag != .notification and any_stopped) {
        steps.result(agent, run_id, .cancelled);
        steps.act(agent, run_id, .none);
        return error.Cancelled;
    }

    var answered: std.ArrayList(hooks_lib.Answered) = .empty;
    defer answered.deinit(arena);
    for (tasks) |*task| {
        if (task.verdict) |verdict| {
            try answered.append(arena, .{ .hook = &task.entry.hook, .verdict = verdict });
        }
    }
    const tool_name: []const u8 = switch (tag) {
        .pre_tool_use => masked_event.tool_name,
        .post_tool_use => masked_event.tool_name,
        else => "",
    };
    const merged = try hooks_lib.merge(arena, tag, answered.items, .{ .tool_name = tool_name, .place = hooks.place });
    const outcome = try safeOutcome(arena, tag, merged);

    if (tag == .notification) return outcome;

    if (answered.items.len > 0) {
        steps.result(agent, run_id, resultValue(tag, outcome));
        steps.act(agent, run_id, actionFor(tag, outcome));
    } else {
        steps.act(agent, run_id, defaultAction(tag));
    }
    return outcome;
}

const TestWorld = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    home: []u8,
    workspace: []u8,
    own_file: []u8,
    project_file: []u8,

    fn init(alloc: Allocator) !TestWorld {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try alloc.dupe(u8, buf[0..try tmp.dir.realPath(std.testing.io, &buf)]);
        errdefer alloc.free(root);
        const home = try std.Io.Dir.path.join(alloc, &.{ root, "home" });
        errdefer alloc.free(home);
        const workspace = try std.Io.Dir.path.join(alloc, &.{ root, "workspace" });
        errdefer alloc.free(workspace);
        try tmp.dir.createDirPath(std.testing.io, "home/.fx");
        try tmp.dir.createDirPath(std.testing.io, "workspace/.fx");
        const own_file = try std.Io.Dir.path.join(alloc, &.{ home, ".fx/hooks.json" });
        errdefer alloc.free(own_file);
        const project_file = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
        return .{
            .tmp = tmp,
            .root = root,
            .home = home,
            .workspace = workspace,
            .own_file = own_file,
            .project_file = project_file,
        };
    }

    fn deinit(self: *TestWorld, alloc: Allocator) void {
        alloc.free(self.own_file);
        alloc.free(self.project_file);
        alloc.free(self.workspace);
        alloc.free(self.home);
        alloc.free(self.root);
        self.tmp.cleanup();
    }

    fn writeOwn(self: *TestWorld, text: []const u8) !void {
        try writeFile(self.own_file, text, 0o600);
    }

    fn writeProject(self: *TestWorld, text: []const u8) !void {
        try writeFile(self.project_file, text, 0o600);
    }

    fn script(self: *TestWorld, alloc: Allocator, name: []const u8, folder: []const u8, body: []const u8) ![]const u8 {
        _ = self;
        const path = try std.Io.Dir.path.join(alloc, &.{ folder, name });
        const text = try std.fmt.allocPrint(alloc, "#!/bin/sh\n{s}\n", .{body});
        try writeFile(path, text, 0o755);
        return path;
    }
};

fn writeFile(path: []const u8, text: []const u8, mode: std.posix.mode_t) !void {
    const io = io_mod.getIo();
    if (std.Io.Dir.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, text);
    try std.Io.Dir.cwd().setFilePermissions(io, path, std.Io.File.Permissions.fromMode(mode), .{});
}

fn yieldTick() void {
    var event: std.Io.Event = .unset;
    event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(1) } }) catch {};
}

fn waitForFile(path: []const u8, limit_ms: usize) !void {
    var spent: usize = 0;
    while (spent < limit_ms) : (spent += 1) {
        std.Io.Dir.cwd().access(io_mod.getIo(), path, .{}) catch {
            yieldTick();
            continue;
        };
        return;
    }
    return error.TestUnexpectedResult;
}

fn approveAll(hooks: *Hooks, world: *TestWorld, alloc: Allocator) !void {
    const snapshot = hooks.activeSnapshot(world.workspace) orelse return error.TestUnexpectedResult;
    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    var has_project = false;
    for (snapshot.entries) |entry| {
        _ = try store.approveHook(alloc, entry.file_path, entry.hook.id, trust.hookHash(entry.hook));
        if (entry.source == .project) has_project = true;
    }
    if (has_project) _ = try store.trustFolder(alloc, world.workspace);
    const trust_file = try folder_trust.path(alloc, world.home);
    defer alloc.free(trust_file);
    try folder_trust.save(alloc, trust_file, &store);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try hooks.check(arena_state.allocator(), .{ .session_id = "approve", .cwd = world.workspace }, Cancel.none);
}

fn capturedAgentLines(arena: Allocator, capture: *steps.Capture, agent: []const u8) ![]const []const u8 {
    const all = try capture.finish(arena);
    const needle = try std.fmt.allocPrint(arena, "agent={s}", .{agent});
    var found: std.ArrayList([]const u8) = .empty;
    for (all) |line| {
        if (std.mem.find(u8, line, needle) != null) try found.append(arena, line);
    }
    return found.toOwnedSlice(arena);
}

fn ownDir(arena: Allocator, world: *TestWorld) ![]const u8 {
    return std.Io.Dir.path.join(arena, &.{ world.home, ".fx" });
}

fn expectLines(lines: []const []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn prePayload(tool: []const u8, input: []const u8) hooks_lib.Payload(.pre_tool_use) {
    return .{ .tool_use_id = "call_1", .tool_name = tool, .tool_input = input };
}

fn makeScope(world: *TestWorld, id: []const u8) Scope {
    return .{ .session_id = id, .cwd = world.workspace, .agent = id };
}

test "S01 a hook denies a tool" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deny = try world.script(arena, "no-rm.sh", try ownDir(arena, &world), "printf '%s' '{\"decision\":\"deny\",\"reason\":\"no\"}'");
    const hooks_text = try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"no-rm\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{deny});
    try world.writeOwn(hooks_text);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s1");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const payload = prePayload("shell", "{\"command\":\"rm -rf build\"}");
    const outcome = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
    try std.testing.expect(outcome.deny != null);
    try std.testing.expectEqualStrings("no", outcome.deny.?.denied.reason);
    try std.testing.expectEqual(@as(usize, 1), outcome.messages.len);
    try std.testing.expectEqualStrings("Hook no-rm blocked shell: no", outcome.messages[0]);

    const stdin = try hooks_lib.encodeInput(arena, .pre_tool_use, .{
        .tool_use_id = "call_1",
        .tool_name = "shell",
        .tool_input = "{\"command\":\"rm -rf build\"}",
    }, "s1", world.workspace);
    const hash = try hashPrefix(arena, stdin);
    const start_line = try std.fmt.allocPrint(arena, "event=start agent=s1 run=1 hook=no-rm input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s1");
    try expectLines(lines, &.{
        "event=load agent=s1 file=own state=ok loop=no",
        "event=load agent=s1 file=project state=missing loop=no",
        "event=fire agent=s1 run=1 on=PreToolUse call=call_1",
        "event=match agent=s1 run=1 hooks=no-rm",
        "event=trust agent=s1 run=1 hook=no-rm state=trusted loop=no",
        start_line,
        "event=exit agent=s1 run=1 hook=no-rm how=exit:0",
        "event=answer agent=s1 run=1 hook=no-rm value=deny",
        "event=result agent=s1 run=1 value=deny",
        "event=act agent=s1 run=1 do=block",
    });
}

test "a turn reads hook and trust files with the caller's policy and a deny hook still denies" {
    const probe = @import("../../core/shared/dataless_policy_probe.zig");
    if (!probe.is_macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deny = try world.script(arena, "no-rm.sh", try ownDir(arena, &world), "printf '%s' '{\"decision\":\"deny\",\"reason\":\"no\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"no-rm\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{deny}));
    const scope = makeScope(&world, "policy");
    {
        var setup = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
        defer setup.deinit();
        _ = try setup.check(arena, scope, Cancel.none);
        try approveAll(&setup, &world, alloc);
    }
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();

    const old = probe.threadPolicy();
    defer _ = probe.setThreadPolicy(old);
    _ = probe.setThreadPolicy(2);
    const Watch = struct {
        var hooks_seen = false;
        var trust_seen = false;
        var bad = false;
        fn check(path: []const u8) std.Io.Dir.StatFileError!void {
            if (std.mem.endsWith(u8, path, "/hooks.json")) {
                hooks_seen = true;
                if (probe.threadPolicy() != 2) bad = true;
            }
            if (std.mem.endsWith(u8, path, "/hooks-trust.json")) {
                trust_seen = true;
                if (probe.threadPolicy() != 2) bad = true;
            }
        }
    };
    Watch.hooks_seen = false;
    Watch.trust_seen = false;
    Watch.bad = false;
    io_mod.stat_check_for_test = &Watch.check;
    defer io_mod.stat_check_for_test = null;
    _ = try hooks.check(arena, scope, Cancel.none);
    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{\"command\":\"rm -rf build\"}"), scope, .none);
    io_mod.stat_check_for_test = null;
    try std.testing.expect(Watch.hooks_seen and Watch.trust_seen and !Watch.bad);
    try std.testing.expect(outcome.deny != null);
    try std.testing.expectEqualStrings("no", outcome.deny.?.denied.reason);
}

test "S07 a new hook trusts new and does not start, answer, or result" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "new.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"new-hook\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s7");
    _ = try hooks.check(arena, scope, Cancel.none);

    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny == null and !outcome.allow);
    try std.testing.expectEqual(@as(usize, 0), outcome.messages.len);
    const lines = try capturedAgentLines(arena, &capture, "s7");
    try expectLines(lines, &.{
        "event=load agent=s7 file=own state=ok loop=no",
        "event=load agent=s7 file=project state=missing loop=no",
        "event=fire agent=s7 run=1 on=PreToolUse call=call_1",
        "event=match agent=s7 run=1 hooks=new-hook",
        "event=trust agent=s7 run=1 hook=new-hook state=new loop=no",
        "event=act agent=s7 run=1 do=ask",
    });
}

test "S02 a hook has no opinion, runs, and fires PostToolUse" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const pre = try world.script(arena, "look.sh", dir, "exit 0");
    const post = try world.script(arena, "post.sh", dir, "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"look\",\"tool\":\"shell\",\"command\":\"{s}\"}}]," ++
        "\"PostToolUse\":[{{\"id\":\"post\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{ pre, post }));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s2");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const pre_payload = prePayload("shell", "{}");
    _ = try hooks.run(arena, .pre_tool_use, pre_payload, scope, .none);
    hooks.step(scope, .{ .permission = .{ .call = "call_1", .result = .allowed, .by = .mode } });
    hooks.step(scope, .{ .tool_start = "call_1" });
    hooks.step(scope, .{ .tool_end = "call_1" });
    const post_payload: hooks_lib.Payload(.post_tool_use) = .{
        .tool_use_id = "call_1",
        .tool_name = "shell",
        .tool_input = "{}",
        .tool_result = "ok",
    };
    _ = try hooks.run(arena, .post_tool_use, post_payload, scope, .none);
    hooks.step(scope, .{ .model_request = 2 });

    const pre_hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .pre_tool_use, pre_payload, "s2", world.workspace));
    const post_hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .post_tool_use, post_payload, "s2", world.workspace));
    const pre_start = try std.fmt.allocPrint(arena, "event=start agent=s2 run=1 hook=look input={s}", .{pre_hash});
    const post_start = try std.fmt.allocPrint(arena, "event=start agent=s2 run=2 hook=post input={s}", .{post_hash});
    const lines = try capturedAgentLines(arena, &capture, "s2");
    try expectLines(lines, &.{
        "event=load agent=s2 file=own state=ok loop=no",
        "event=load agent=s2 file=project state=missing loop=no",
        "event=fire agent=s2 run=1 on=PreToolUse call=call_1",
        "event=match agent=s2 run=1 hooks=look",
        "event=trust agent=s2 run=1 hook=look state=trusted loop=no",
        pre_start,
        "event=exit agent=s2 run=1 hook=look how=exit:0",
        "event=answer agent=s2 run=1 hook=look value=none",
        "event=result agent=s2 run=1 value=none",
        "event=act agent=s2 run=1 do=ask",
        "event=permission agent=s2 call=call_1 result=allowed by=mode",
        "event=tool_start agent=s2 call=call_1",
        "event=tool_end agent=s2 call=call_1",
        "event=fire agent=s2 run=2 on=PostToolUse call=call_1",
        "event=match agent=s2 run=2 hooks=post",
        "event=trust agent=s2 run=2 hook=post state=trusted loop=no",
        post_start,
        "event=exit agent=s2 run=2 hook=post how=exit:0",
        "event=answer agent=s2 run=2 hook=post value=none",
        "event=result agent=s2 run=2 value=none",
        "event=act agent=s2 run=2 do=none",
        "event=model_request agent=s2 n=2",
    });
}

test "S03 and S04 a hook allows, then the permission is by the hook or denied by a rule" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const allow = try world.script(arena, "ok.sh", try ownDir(arena, &world), "printf '%s' '{\"decision\":\"allow\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{allow}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s3");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const payload = prePayload("shell", "{}");
    const first = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
    try std.testing.expect(first.allow);
    hooks.step(scope, .{ .permission = .{ .call = "call_1", .result = .allowed, .by = .hook } });
    hooks.step(scope, .{ .tool_start = "call_1" });
    hooks.step(scope, .{ .tool_end = "call_1" });
    const second = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
    try std.testing.expect(second.allow);
    hooks.step(scope, .{ .permission = .{ .call = "call_1", .result = .denied, .by = .rule } });

    const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .pre_tool_use, payload, "s3", world.workspace));
    const start1 = try std.fmt.allocPrint(arena, "event=start agent=s3 run=1 hook=ok input={s}", .{hash});
    const start2 = try std.fmt.allocPrint(arena, "event=start agent=s3 run=2 hook=ok input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s3");
    try expectLines(lines, &.{
        "event=load agent=s3 file=own state=ok loop=no",
        "event=load agent=s3 file=project state=missing loop=no",
        "event=fire agent=s3 run=1 on=PreToolUse call=call_1",
        "event=match agent=s3 run=1 hooks=ok",
        "event=trust agent=s3 run=1 hook=ok state=trusted loop=no",
        start1,
        "event=exit agent=s3 run=1 hook=ok how=exit:0",
        "event=answer agent=s3 run=1 hook=ok value=allow",
        "event=result agent=s3 run=1 value=allow",
        "event=act agent=s3 run=1 do=allow",
        "event=permission agent=s3 call=call_1 result=allowed by=hook",
        "event=tool_start agent=s3 call=call_1",
        "event=tool_end agent=s3 call=call_1",
        "event=fire agent=s3 run=2 on=PreToolUse call=call_1",
        "event=match agent=s3 run=2 hooks=ok",
        "event=trust agent=s3 run=2 hook=ok state=trusted loop=no",
        start2,
        "event=exit agent=s3 run=2 hook=ok how=exit:0",
        "event=answer agent=s3 run=2 hook=ok value=allow",
        "event=result agent=s3 run=2 value=allow",
        "event=act agent=s3 run=2 do=allow",
        "event=permission agent=s3 call=call_1 result=denied by=rule",
    });
}

test "S05 a broken hook blocks by default and continues when if_broken says continue" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken = try world.script(arena, "broken.sh", try ownDir(arena, &world), "exit 2");
    const block_text = try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{broken});
    try world.writeOwn(block_text);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s5");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const payload = prePayload("shell", "{}");
    const blocked = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
    try std.testing.expect(blocked.deny != null);
    try std.testing.expect(blocked.deny.? == .broken);
    try std.testing.expect(std.mem.find(u8, blocked.messages[0], "Hook guard broke, so fx blocked shell: it exited with code 2.") != null);
    try std.testing.expect(!blocked.allow);

    const continue_text = try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"{s}\",\"if_broken\":\"continue\"}}]}}}}", .{broken});
    try world.writeOwn(continue_text);
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const continued = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
    try std.testing.expect(continued.deny == null);
    try std.testing.expect(!continued.allow);
    try std.testing.expect(std.mem.find(u8, continued.messages[0], "Hook guard could not run and fx continued without it: it exited with code 2") != null);

    const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .pre_tool_use, payload, "s5", world.workspace));
    const start1 = try std.fmt.allocPrint(arena, "event=start agent=s5 run=1 hook=guard input={s}", .{hash});
    const start2 = try std.fmt.allocPrint(arena, "event=start agent=s5 run=2 hook=guard input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s5");
    const expected_continuation = [_][]const u8{
        "event=load agent=s5 file=own state=ok loop=no",
        "event=fire agent=s5 run=2 on=PreToolUse call=call_1",
        "event=match agent=s5 run=2 hooks=guard",
        "event=trust agent=s5 run=2 hook=guard state=trusted loop=no",
        start2,
        "event=exit agent=s5 run=2 hook=guard how=exit:2",
        "event=answer agent=s5 run=2 hook=guard value=broken",
        "event=result agent=s5 run=2 value=none",
        "event=act agent=s5 run=2 do=ask",
    };
    try std.testing.expectEqual(@as(usize, 19), lines.len);
    try std.testing.expectEqualStrings("event=load agent=s5 file=own state=ok loop=no", lines[0]);
    try std.testing.expectEqualStrings("event=load agent=s5 file=project state=missing loop=no", lines[1]);
    try std.testing.expectEqualStrings("event=fire agent=s5 run=1 on=PreToolUse call=call_1", lines[2]);
    try std.testing.expectEqualStrings("event=match agent=s5 run=1 hooks=guard", lines[3]);
    try std.testing.expectEqualStrings("event=trust agent=s5 run=1 hook=guard state=trusted loop=no", lines[4]);
    try std.testing.expectEqualStrings(start1, lines[5]);
    try std.testing.expectEqualStrings("event=exit agent=s5 run=1 hook=guard how=exit:2", lines[6]);
    try std.testing.expectEqualStrings("event=answer agent=s5 run=1 hook=guard value=broken", lines[7]);
    try std.testing.expectEqualStrings("event=result agent=s5 run=1 value=deny", lines[8]);
    try std.testing.expectEqualStrings("event=act agent=s5 run=1 do=block", lines[9]);
    try expectLines(lines[10..], &expected_continuation);
}

test "S06 a changed hook answers changed without a start" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const first = try world.script(arena, "guard.sh", dir, "exit 0");
    const second = try world.script(arena, "guard2.sh", dir, "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{first}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s6");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{second}));

    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny != null);
    try std.testing.expect(outcome.deny.? == .changed);
    const lines = try capturedAgentLines(arena, &capture, "s6");
    try expectLines(lines, &.{
        "event=load agent=s6 file=own state=ok loop=no",
        "event=load agent=s6 file=project state=missing loop=no",
        "event=fire agent=s6 run=1 on=PreToolUse call=call_1",
        "event=match agent=s6 run=1 hooks=guard",
        "event=trust agent=s6 run=1 hook=guard state=changed loop=no",
        "event=answer agent=s6 run=1 hook=guard value=changed",
        "event=result agent=s6 run=1 value=deny",
        "event=act agent=s6 run=1 do=block",
    });
}

test "S09 two hooks, one denies: both start before the result, which follows both answers" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const deny = try world.script(arena, "deny.sh", dir, "printf '%s' '{\"decision\":\"deny\",\"reason\":\"no\"}'");
    const allow = try world.script(arena, "allow.sh", dir, "printf '%s' '{\"decision\":\"allow\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"deny\",\"tool\":\"shell\",\"command\":\"{s}\"}}," ++
        "{{\"id\":\"allow\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{ deny, allow }));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s9");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny != null);
    try std.testing.expect(!outcome.allow);
    const lines = try capturedAgentLines(arena, &capture, "s9");
    try std.testing.expectEqual(@as(usize, 14), lines.len);
    try std.testing.expectEqualStrings("event=load agent=s9 file=own state=ok loop=no", lines[0]);
    try std.testing.expectEqualStrings("event=load agent=s9 file=project state=missing loop=no", lines[1]);
    try std.testing.expectEqualStrings("event=fire agent=s9 run=1 on=PreToolUse call=call_1", lines[2]);
    try std.testing.expectEqualStrings("event=match agent=s9 run=1 hooks=deny,allow", lines[3]);
    try std.testing.expectEqualStrings("event=result agent=s9 run=1 value=deny", lines[12]);
    try std.testing.expectEqualStrings("event=act agent=s9 run=1 do=block", lines[13]);
    const result_at: usize = 12;
    for ([_][]const u8{ "deny", "allow" }) |id| {
        var trust_at: ?usize = null;
        var start_at: ?usize = null;
        var exit_at: ?usize = null;
        var answer_at: ?usize = null;
        for (lines[4..12], 4..) |line, index| {
            const hook_marker = try std.fmt.allocPrint(arena, "hook={s} ", .{id});
            if (std.mem.find(u8, line, hook_marker) == null) continue;
            if (std.mem.find(u8, line, "event=trust ") != null) trust_at = index;
            if (std.mem.find(u8, line, "event=start ") != null) start_at = index;
            if (std.mem.find(u8, line, "event=exit ") != null) exit_at = index;
            if (std.mem.find(u8, line, "event=answer ") != null) answer_at = index;
        }
        try std.testing.expect(trust_at != null and start_at != null and exit_at != null and answer_at != null);
        try std.testing.expect(trust_at.? < start_at.? and start_at.? < exit_at.? and exit_at.? < answer_at.?);
        try std.testing.expect(answer_at.? < result_at);
    }
}

test "S10 PostToolUse context adds after tool_end and before the next model request" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const ctx = try world.script(arena, "ctx.sh", dir, "printf '%s' '{\"additional_context\":\"note\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PostToolUse\":[{{\"id\":\"ctx\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{ctx}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s10");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    hooks.step(scope, .{ .tool_end = "call_1" });
    const payload: hooks_lib.Payload(.post_tool_use) = .{
        .tool_use_id = "call_1",
        .tool_name = "shell",
        .tool_input = "{}",
        .tool_result = "ok",
    };
    const outcome = try hooks.run(arena, .post_tool_use, payload, scope, .none);
    try std.testing.expectEqualStrings("note", outcome.context.?);
    hooks.step(scope, .{ .model_request = 1 });
    const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .post_tool_use, payload, "s10", world.workspace));
    const start_line = try std.fmt.allocPrint(arena, "event=start agent=s10 run=1 hook=ctx input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s10");
    try expectLines(lines, &.{
        "event=load agent=s10 file=own state=ok loop=no",
        "event=load agent=s10 file=project state=missing loop=no",
        "event=tool_end agent=s10 call=call_1",
        "event=fire agent=s10 run=1 on=PostToolUse call=call_1",
        "event=match agent=s10 run=1 hooks=ctx",
        "event=trust agent=s10 run=1 hook=ctx state=trusted loop=no",
        start_line,
        "event=exit agent=s10 run=1 hook=ctx how=exit:0",
        "event=answer agent=s10 run=1 hook=ctx value=context",
        "event=result agent=s10 run=1 value=context",
        "event=act agent=s10 run=1 do=add",
        "event=model_request agent=s10 n=1",
    });
}

test "S11 a new session with a prompt: loads, SessionStart add, UserPromptSubmit send, model" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const start_ctx = try world.script(arena, "start.sh", dir, "printf '%s' '{\"additional_context\":\"START-CONTEXT-S11\"}'");
    const prompt = try world.script(arena, "prompt.sh", dir, "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"SessionStart\":[{{\"id\":\"start-ctx\",\"command\":\"{s}\"}}]," ++
        "\"UserPromptSubmit\":[{{\"id\":\"prompt\",\"command\":\"{s}\"}}]}}}}", .{ start_ctx, prompt }));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s11");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const start = try hooks.run(arena, .session_start, {}, scope, .none);
    try std.testing.expectEqualStrings("START-CONTEXT-S11", start.context.?);
    const prompt_payload: hooks_lib.Payload(.user_prompt_submit) = .{ .prompt = "Hello." };
    _ = try hooks.run(arena, .user_prompt_submit, prompt_payload, scope, .none);
    hooks.step(scope, .{ .model_request = 1 });

    const start_hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .session_start, {}, "s11", world.workspace));
    const prompt_hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .user_prompt_submit, prompt_payload, "s11", world.workspace));
    const start_start = try std.fmt.allocPrint(arena, "event=start agent=s11 run=1 hook=start-ctx input={s}", .{start_hash});
    const prompt_start = try std.fmt.allocPrint(arena, "event=start agent=s11 run=2 hook=prompt input={s}", .{prompt_hash});
    const lines = try capturedAgentLines(arena, &capture, "s11");
    try expectLines(lines, &.{
        "event=load agent=s11 file=own state=ok loop=no",
        "event=load agent=s11 file=project state=missing loop=no",
        "event=fire agent=s11 run=1 on=SessionStart",
        "event=match agent=s11 run=1 hooks=start-ctx",
        "event=trust agent=s11 run=1 hook=start-ctx state=trusted loop=no",
        start_start,
        "event=exit agent=s11 run=1 hook=start-ctx how=exit:0",
        "event=answer agent=s11 run=1 hook=start-ctx value=context",
        "event=result agent=s11 run=1 value=context",
        "event=act agent=s11 run=1 do=add",
        "event=fire agent=s11 run=2 on=UserPromptSubmit",
        "event=match agent=s11 run=2 hooks=prompt",
        "event=trust agent=s11 run=2 hook=prompt state=trusted loop=no",
        prompt_start,
        "event=exit agent=s11 run=2 hook=prompt how=exit:0",
        "event=answer agent=s11 run=2 hook=prompt value=none",
        "event=result agent=s11 run=2 value=none",
        "event=act agent=s11 run=2 do=send",
        "event=model_request agent=s11 n=1",
    });
}

test "S12 a prompt is denied: result deny and act block, with no model request" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny = try world.script(arena, "no-prompt.sh", try ownDir(arena, &world), "printf '%s' '{\"decision\":\"deny\",\"reason\":\"not now\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"UserPromptSubmit\":[{{\"id\":\"no-prompt\",\"command\":\"{s}\"}}]}}}}", .{deny}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s12");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const payload: hooks_lib.Payload(.user_prompt_submit) = .{ .prompt = "Hello." };
    const outcome = try hooks.run(arena, .user_prompt_submit, payload, scope, .none);
    try std.testing.expect(outcome.deny != null);
    const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .user_prompt_submit, payload, "s12", world.workspace));
    const start_line = try std.fmt.allocPrint(arena, "event=start agent=s12 run=1 hook=no-prompt input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s12");
    try expectLines(lines, &.{
        "event=load agent=s12 file=own state=ok loop=no",
        "event=load agent=s12 file=project state=missing loop=no",
        "event=fire agent=s12 run=1 on=UserPromptSubmit",
        "event=match agent=s12 run=1 hooks=no-prompt",
        "event=trust agent=s12 run=1 hook=no-prompt state=trusted loop=no",
        start_line,
        "event=exit agent=s12 run=1 hook=no-prompt how=exit:0",
        "event=answer agent=s12 run=1 hook=no-prompt value=deny",
        "event=result agent=s12 run=1 value=deny",
        "event=act agent=s12 run=1 do=block",
    });
}

test "S13 Stop continues, and the fourth Stop starts no hook" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cont = try world.script(arena, "stop.sh", try ownDir(arena, &world), "printf '%s' '{\"decision\":\"continue\",\"reason\":\"more\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"Stop\":[{{\"id\":\"loop\",\"command\":\"{s}\"}}]}}}}", .{cont}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s13");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const first_payload: hooks_lib.Payload(.stop) = .{ .continuation_active = false, .continuations = 0 };
    const first = try hooks.run(arena, .stop, first_payload, scope, .none);
    try std.testing.expectEqualStrings("more", first.continue_reason.?);
    hooks.step(scope, .{ .model_request = 1 });
    const fourth_payload: hooks_lib.Payload(.stop) = .{ .continuation_active = true, .continuations = 3 };
    const fourth = try hooks.run(arena, .stop, fourth_payload, scope, .none);
    try std.testing.expect(fourth.continue_reason == null);
    hooks.step(scope, .{ .turn_end = {} });
    const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .stop, first_payload, "s13", world.workspace));
    const start_line = try std.fmt.allocPrint(arena, "event=start agent=s13 run=1 hook=loop input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s13");
    try expectLines(lines, &.{
        "event=load agent=s13 file=own state=ok loop=no",
        "event=load agent=s13 file=project state=missing loop=no",
        "event=fire agent=s13 run=1 on=Stop",
        "event=match agent=s13 run=1 hooks=loop",
        "event=trust agent=s13 run=1 hook=loop state=trusted loop=no",
        start_line,
        "event=exit agent=s13 run=1 hook=loop how=exit:0",
        "event=answer agent=s13 run=1 hook=loop value=continue",
        "event=result agent=s13 run=1 value=continue",
        "event=act agent=s13 run=1 do=continue",
        "event=model_request agent=s13 n=1",
        "event=fire agent=s13 run=2 on=Stop",
        "event=act agent=s13 run=2 do=end",
        "event=turn_end agent=s13",
    });
}

test "S14 Notification fire and match come before notify returns and question can land anywhere" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ding = try world.script(arena, "ding.sh", try ownDir(arena, &world), "sleep 0.1; exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"Notification\":[{{\"id\":\"ding\",\"command\":\"{s}\"}}]}}}}", .{ding}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s14");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const payload: hooks_lib.Payload(.notification) = .{ .kind = .question, .message = "Pick one" };
    _ = hooks.notify(payload, scope);
    const before_question = try capturedAgentLines(arena, &capture, "s14");
    var saw_fire = false;
    var saw_match = false;
    for (before_question) |line| {
        if (std.mem.find(u8, line, "event=fire agent=s14 run=1 on=Notification") != null) saw_fire = true;
        if (std.mem.find(u8, line, "event=match agent=s14 run=1 hooks=ding") != null) saw_match = true;
    }
    try std.testing.expect(saw_fire and saw_match);
    hooks.step(scope, .{ .question = .question });
    hooks.tasks.items[0].done.waitUncancelable(io_mod.getIo());

    const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .notification, payload, "s14", world.workspace));
    const start_line = try std.fmt.allocPrint(arena, "event=start agent=s14 run=1 hook=ding input={s}", .{hash});
    const lines = try capturedAgentLines(arena, &capture, "s14");
    try std.testing.expectEqual(@as(usize, 9), lines.len);
    try std.testing.expectEqualStrings("event=load agent=s14 file=own state=ok loop=no", lines[0]);
    try std.testing.expectEqualStrings("event=load agent=s14 file=project state=missing loop=no", lines[1]);
    try std.testing.expectEqualStrings("event=fire agent=s14 run=1 on=Notification", lines[2]);
    try std.testing.expectEqualStrings("event=match agent=s14 run=1 hooks=ding", lines[3]);
    var trust_at: ?usize = null;
    var start_at: ?usize = null;
    var question_at: ?usize = null;
    var exit_at: ?usize = null;
    var answer_at: ?usize = null;
    for (lines[4..], 4..) |line, index| {
        if (std.mem.eql(u8, line, "event=trust agent=s14 run=1 hook=ding state=trusted loop=no")) trust_at = index;
        if (std.mem.eql(u8, line, start_line)) start_at = index;
        if (std.mem.eql(u8, line, "event=question agent=s14 kind=question")) question_at = index;
        if (std.mem.eql(u8, line, "event=exit agent=s14 run=1 hook=ding how=exit:0")) exit_at = index;
        if (std.mem.eql(u8, line, "event=answer agent=s14 run=1 hook=ding value=none")) answer_at = index;
        try std.testing.expect(std.mem.find(u8, line, "event=result") == null);
        try std.testing.expect(std.mem.find(u8, line, "event=act") == null);
    }
    try std.testing.expect(trust_at != null and start_at != null and question_at != null and exit_at != null and answer_at != null);
    try std.testing.expect(trust_at.? < start_at.? and start_at.? < exit_at.? and exit_at.? < answer_at.?);
}

test "S15 a cancel while two hooks run stops both and reports cancelled" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const marker_a = try std.Io.Dir.path.join(arena, &.{ world.root, "a.started" });
    const marker_b = try std.Io.Dir.path.join(arena, &.{ world.root, "b.started" });
    const a = try world.script(arena, "a.sh", dir, try std.fmt.allocPrint(arena, "touch '{s}'; sleep 30", .{marker_a}));
    const b = try world.script(arena, "b.sh", dir, try std.fmt.allocPrint(arena, "touch '{s}'; sleep 30", .{marker_b}));
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"a\",\"tool\":\"shell\",\"command\":\"{s}\"}}," ++
        "{{\"id\":\"b\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{ a, b }));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s15");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    var cancel_flag: std.atomic.Value(bool) = .init(false);
    const Canceller = struct {
        flag: *std.atomic.Value(bool),
        a: []const u8,
        b: []const u8,
        fn run(self: @This()) void {
            waitForFile(self.a, 5000) catch {};
            waitForFile(self.b, 5000) catch {};
            self.flag.store(true, .seq_cst);
        }
    };
    const canceller = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{
        .flag = &cancel_flag,
        .a = marker_a,
        .b = marker_b,
    }});
    const started_ms = io_mod.awakeMilliTimestamp();
    const result = hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .{ .flag = &cancel_flag });
    const elapsed = io_mod.awakeMilliTimestamp() - started_ms;
    canceller.join();
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(elapsed < 1000);

    const lines = try capturedAgentLines(arena, &capture, "s15");
    try std.testing.expectEqual(@as(usize, 12), lines.len);
    try std.testing.expectEqualStrings("event=load agent=s15 file=own state=ok loop=no", lines[0]);
    try std.testing.expectEqualStrings("event=load agent=s15 file=project state=missing loop=no", lines[1]);
    try std.testing.expectEqualStrings("event=fire agent=s15 run=1 on=PreToolUse call=call_1", lines[2]);
    try std.testing.expectEqualStrings("event=match agent=s15 run=1 hooks=a,b", lines[3]);
    try std.testing.expectEqualStrings("event=result agent=s15 run=1 value=cancelled", lines[10]);
    try std.testing.expectEqualStrings("event=act agent=s15 run=1 do=none", lines[11]);
    for ([_][]const u8{ "a", "b" }) |id| {
        const trust_line = try std.fmt.allocPrint(arena, "event=trust agent=s15 run=1 hook={s} state=trusted loop=no", .{id});
        const start_prefix = try std.fmt.allocPrint(arena, "event=start agent=s15 run=1 hook={s} input=", .{id});
        const exit_line = try std.fmt.allocPrint(arena, "event=exit agent=s15 run=1 hook={s} how=stopped", .{id});
        var trust_at: ?usize = null;
        var start_at: ?usize = null;
        var exit_at: ?usize = null;
        for (lines[4..10], 4..) |line, index| {
            if (std.mem.eql(u8, line, trust_line)) trust_at = index;
            if (std.mem.startsWith(u8, line, start_prefix)) start_at = index;
            if (std.mem.eql(u8, line, exit_line)) exit_at = index;
        }
        try std.testing.expect(trust_at != null and start_at != null and exit_at != null);
        try std.testing.expect(trust_at.? < start_at.? and start_at.? < exit_at.?);
    }
}

test "S18 three tool calls get three runs in call order, each acting before its tool" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const echo = try world.script(arena, "echo.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"echo\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{echo}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s18");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    var expected: std.ArrayList([]const u8) = .empty;
    try expected.append(arena, "event=load agent=s18 file=own state=ok loop=no");
    try expected.append(arena, "event=load agent=s18 file=project state=missing loop=no");
    for (1..4) |index| {
        const call = try std.fmt.allocPrint(arena, "call_{d}", .{index});
        const payload: hooks_lib.Payload(.pre_tool_use) = .{ .tool_use_id = call, .tool_name = "shell", .tool_input = "{}" };
        _ = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
        hooks.step(scope, .{ .permission = .{ .call = call, .result = .allowed, .by = .mode } });
        hooks.step(scope, .{ .tool_start = call });
        hooks.step(scope, .{ .tool_end = call });
        const hash = try hashPrefix(arena, try hooks_lib.encodeInput(arena, .pre_tool_use, payload, "s18", world.workspace));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=fire agent=s18 run={d} on=PreToolUse call={s}", .{ index, call }));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=match agent=s18 run={d} hooks=echo", .{index}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=trust agent=s18 run={d} hook=echo state=trusted loop=no", .{index}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=start agent=s18 run={d} hook=echo input={s}", .{ index, hash }));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=exit agent=s18 run={d} hook=echo how=exit:0", .{index}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=answer agent=s18 run={d} hook=echo value=none", .{index}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=result agent=s18 run={d} value=none", .{index}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=act agent=s18 run={d} do=ask", .{index}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=permission agent=s18 call={s} result=allowed by=mode", .{call}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=tool_start agent=s18 call={s}", .{call}));
        try expected.append(arena, try std.fmt.allocPrint(arena, "event=tool_end agent=s18 call={s}", .{call}));
    }
    const lines = try capturedAgentLines(arena, &capture, "s18");
    try expectLines(lines, expected.items);
}

test "S16 with hooks off nothing is read, traced, or run" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const marker = try std.Io.Dir.path.join(arena, &.{ world.root, "ran" });
    const script = try world.script(arena, "off.sh", try ownDir(arena, &world), try std.fmt.allocPrint(arena, "touch '{s}'", .{marker}));
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"off\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = false, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "off");
    const checked = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expect(checked.stop == null and checked.messages.len == 0);
    try std.testing.expect(!hooks.listens(.pre_tool_use));
    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny == null and !outcome.allow);
    _ = hooks.notify(.{ .kind = .question, .message = "off" }, scope);
    hooks.step(scope, .{ .turn_end = {} });
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io_mod.getIo(), marker, .{}));
    const lines = try capture.finish(arena);
    try std.testing.expectEqual(@as(usize, 0), lines.len);
}

test "S17 an invalid own file stops with fix line and only load own invalid" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeOwn("{not json");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s17");
    const checked = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expect(checked.stop != null);
    try std.testing.expect(std.mem.startsWith(u8, checked.stop.?, "fx cannot read ~/.fx/hooks.json: line 1 is not valid JSON."));
    try std.testing.expect(std.mem.endsWith(u8, checked.stop.?, hooks_lib.messages.fix_hint));
    try std.testing.expectEqual(@as(usize, 0), checked.messages.len);
    hooks.step(scope, .{ .turn_end = {} });
    const lines = try capturedAgentLines(arena, &capture, "s17");
    try expectLines(lines, &.{
        "event=load agent=s17 file=own state=invalid loop=no",
        "event=turn_end agent=s17",
    });
}

test "the old format stops with its new text and skipped hooks" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "old.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"shell\",\"hooks\":[{{\"type\":\"command\",\"id\":\"keep\",\"command\":\"{s}\"}}]}}]," ++
        "\"PreCompact\":[{{\"matcher\":\"auto\",\"hooks\":[{{\"type\":\"command\",\"id\":\"gone\",\"command\":\"/usr/bin/true\"}}]}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const checked = try hooks.check(arena, makeScope(&world, "old"), Cancel.none);
    try std.testing.expect(checked.stop != null);
    const stop = checked.stop.?;
    try std.testing.expect(std.mem.startsWith(u8, stop, "fx cannot read ~/.fx/hooks.json: it has the old hook format, which fx does not support any more."));
    try std.testing.expect(std.mem.find(u8, stop, "The same hooks in the new format:") != null);
    try std.testing.expect(std.mem.find(u8, stop, "fx has no event \"PreCompact\", so its hook is not in the new file.") != null);
    try std.testing.expect(std.mem.endsWith(u8, stop, hooks_lib.messages.fix_hint));
}

test "a damaged trust file stops while a hook file exists, and is ignored when no hook file exists" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trust_file = try folder_trust.path(arena, world.home);
    try writeFile(trust_file, "{not valid json", 0o600);
    try world.writeOwn("{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}]}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const checked = try hooks.check(arena, makeScope(&world, "d09"), Cancel.none);
    try std.testing.expect(checked.stop != null);
    try std.testing.expect(std.mem.find(u8, checked.stop.?, "hooks-trust.json") != null);
    try std.testing.expect(std.mem.endsWith(u8, checked.stop.?, hooks_lib.messages.fix_hint));

    var empty = try TestWorld.init(alloc);
    defer empty.deinit(alloc);
    const empty_trust = try folder_trust.path(arena, empty.home);
    try writeFile(empty_trust, "{not valid json", 0o600);
    var hooks2 = try Hooks.init(alloc, .{ .enabled = true, .home = empty.home });
    defer hooks2.deinit();
    const quiet = try hooks2.check(arena, makeScope(&empty, "d09-empty"), Cancel.none);
    try std.testing.expect(quiet.stop == null and quiet.messages.len == 0);
}

test "C06 to C18 messages appear once for each session" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "ok.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreModelSwitch\":[{{\"id\":\"gone\",\"command\":\"/usr/bin/true\"}}]," ++
        "\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"Bash\",\"command\":\"/usr/bin/true\"}}," ++
        "{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    try world.writeProject(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "c1");
    const first = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expect(first.stop == null);
    var has_event = false;
    var has_tool = false;
    var has_duplicate = false;
    for (first.messages) |message| {
        if (std.mem.eql(u8, message, "~/.fx/hooks.json: fx has no event \"PreModelSwitch\". This hook does not run.")) has_event = true;
        if (std.mem.eql(u8, message, "~/.fx/hooks.json: hook \"guard\" has the tool \"Bash\", but fx calls it \"shell\". This hook does not run.")) has_tool = true;
        if (std.mem.eql(u8, message, ".fx/hooks.json: the id \"ok\" is already in ~/.fx/hooks.json. This hook does not run.")) has_duplicate = true;
    }
    try std.testing.expect(has_event and has_tool and has_duplicate);
    const second = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expectEqual(@as(usize, 0), second.messages.len);
    const other = try hooks.check(arena, makeScope(&world, "c2"), Cancel.none);
    try std.testing.expect(other.messages.len == first.messages.len);
}

test "D01, D07, and D15 messages appear once for each session" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "guard.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"no-rm\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "d");
    const d15 = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expectEqual(@as(usize, 1), d15.messages.len);
    try std.testing.expectEqualStrings(
        "~/.fx/hooks.json has 1 new hook (no-rm). It doesn't run until you trust it. Run fx hook trust.",
        d15.messages[0],
    );
    try std.testing.expectEqual(@as(usize, 0), (try hooks.check(arena, scope, Cancel.none)).messages.len);

    try approveAll(&hooks, &world, alloc);
    _ = try hooks.check(arena, scope, Cancel.none);
    try world.writeProject(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"newhook\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    const d01 = try hooks.check(arena, makeScope(&world, "d01"), Cancel.none);
    var found_d01 = false;
    for (d01.messages) |message| {
        if (std.mem.startsWith(u8, message, "This folder has 1 hook (.fx/hooks.json). It doesn't run until you trust this folder")) {
            found_d01 = true;
        }
    }
    try std.testing.expect(found_d01);
    const d01_again = try hooks.check(arena, makeScope(&world, "d01"), Cancel.none);
    try std.testing.expectEqual(@as(usize, 0), d01_again.messages.len);

    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"stay\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    const d07 = try hooks.check(arena, makeScope(&world, "d07"), Cancel.none);
    var found_gone = false;
    for (d07.messages) |message| {
        if (std.mem.eql(u8, message, "Hook no-rm is no longer in ~/.fx/hooks.json.")) found_gone = true;
    }
    try std.testing.expect(found_gone);
    try std.testing.expectEqual(@as(usize, 0), (try hooks.check(arena, makeScope(&world, "d07"), Cancel.none)).messages.len);
}

test "C11, C12, C13: ./ commands start from their hook file folder and cwd is the project" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own_out = try std.Io.Dir.path.join(arena, &.{ world.root, "own.cwd" });
    const project_out = try std.Io.Dir.path.join(arena, &.{ world.root, "project.cwd" });
    const own_dir = try ownDir(arena, &world);
    const project_dir = try std.Io.Dir.path.join(arena, &.{ world.workspace, ".fx" });
    _ = try world.script(arena, "guard.sh", own_dir, try std.fmt.allocPrint(arena, "pwd > '{s}'", .{own_out}));
    _ = try world.script(arena, "guard.sh", project_dir, try std.fmt.allocPrint(arena, "pwd > '{s}'", .{project_out}));
    try world.writeOwn("{\"hooks\":{\"PreToolUse\":[{\"id\":\"own-hook\",\"tool\":\"shell\",\"command\":\"./guard.sh\"}]}}");
    try world.writeProject("{\"hooks\":{\"PreToolUse\":[{\"id\":\"project-hook\",\"tool\":\"shell\",\"command\":\"./guard.sh\"}]}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "c11");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    const own_text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), own_out, arena, .limited(4096));
    const project_text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), project_out, arena, .limited(4096));
    try std.testing.expectEqualStrings(world.workspace, std.mem.trimEnd(u8, own_text, "\n"));
    try std.testing.expectEqualStrings(world.workspace, std.mem.trimEnd(u8, project_text, "\n"));
}

test "an MCP permission name matches and the tool input keeps its JSON shape with secrets masked" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture_file = try std.Io.Dir.path.join(arena, &.{ world.root, "stdin.json" });
    const script = try world.script(arena, "mcp.sh", try ownDir(arena, &world), try std.fmt.allocPrint(arena, "cat > '{s}'", .{capture_file}));
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"mcp\",\"tool\":\"mcp_demo_ping\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "mcp");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const secret = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const input = try std.fmt.allocPrint(arena, "{{\"command\":\"echo {s}\",\"nested\":[\"keep\",\"{s}\"]}}", .{ secret, secret });
    const payload: hooks_lib.Payload(.pre_tool_use) = .{
        .tool_use_id = "call_1",
        .tool_name = "mcp_demo_ping_0123456789abcdef",
        .tool_input = input,
        .tool_permission_name = "mcp_demo_ping",
    };
    const outcome = try hooks.run(arena, .pre_tool_use, payload, scope, .none);
    try std.testing.expect(outcome.deny == null);
    const text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), capture_file, arena, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, text, secret) == null);
    try std.testing.expect(std.mem.find(u8, text, "[redacted]") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("mcp_demo_ping_0123456789abcdef", root.get("tool_name").?.string);
    const tool_input = root.get("tool_input").?.object;
    try std.testing.expect(tool_input.get("command") != null and tool_input.get("nested") != null);
    const nested = tool_input.get("nested").?.array;
    try std.testing.expectEqual(@as(usize, 2), nested.items.len);
    try std.testing.expectEqualStrings("keep", nested.items[0].string);
    try std.testing.expect(std.mem.find(u8, nested.items[1].string, "[redacted]") != null);
}

test "messages from hooks are terminal safe" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deny = try world.script(arena, "esc.sh", try ownDir(arena, &world), "printf '%s' '{\"decision\":\"deny\",\"reason\":\"\\u001b[31mred\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"esc\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{deny}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "esc");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expectEqual(@as(usize, 1), outcome.messages.len);
    const message = outcome.messages[0];
    try std.testing.expect(std.mem.findScalar(u8, message, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, message, "\\x1b") != null);
}

test "a broken Notification reaches the notice sink with no result or act" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ding = try world.script(arena, "ding.sh", try ownDir(arena, &world), "exit 1");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"Notification\":[{{\"id\":\"ding\",\"command\":\"{s}\"}}]}}}}", .{ding}));
    const Capture = struct {
        event: std.Io.Event = .unset,
        text: ?[]const u8 = null,
        fn deliver(ctx: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text = text;
            self.event.set(io_mod.getIo());
        }
    };
    var capture = Capture{};
    var hooks = try Hooks.init(alloc, .{
        .enabled = true,
        .home = world.home,
        .notice_sink = .{ .ctx = &capture, .deliver = Capture.deliver },
    });
    defer hooks.deinit();
    var trace_capture = try steps.Capture.start(alloc);
    defer trace_capture.stop(alloc);
    const scope = makeScope(&world, "nd");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    _ = hooks.notify(.{ .kind = .permission_prompt, .message = "Pick one" }, scope);
    capture.event.waitUncancelable(io_mod.getIo());
    try std.testing.expect(capture.text != null);
    try std.testing.expect(std.mem.find(u8, capture.text.?, "Hook ding could not run and fx continued without it: it exited with code 1") != null);
    const lines = try capturedAgentLines(arena, &trace_capture, "nd");
    try std.testing.expectEqual(@as(usize, 8), lines.len);
    try std.testing.expectEqualStrings("event=fire agent=nd run=1 on=Notification", lines[2]);
    try std.testing.expectEqualStrings("event=answer agent=nd run=1 hook=ding value=broken", lines[7]);
    for (lines) |line| {
        try std.testing.expect(std.mem.find(u8, line, "event=result") == null);
        try std.testing.expect(std.mem.find(u8, line, "event=act") == null);
    }
}

test "a cancel while 20 hooks wait starts only 8 and stops them at once" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const runs_file = try std.Io.Dir.path.join(arena, &.{ world.root, "ran.txt" });
    var hooks_text: std.ArrayList(u8) = .empty;
    try hooks_text.appendSlice(arena, "{\"hooks\":{\"PreToolUse\":[");
    for (0..20) |index| {
        if (index > 0) try hooks_text.append(arena, ',');
        const name = try std.fmt.allocPrint(arena, "h{d}.sh", .{index});
        const body = try std.fmt.allocPrint(arena, "printf '%s\\n' h{d} >> '{s}'; sleep 30", .{ index, runs_file });
        const script = try world.script(arena, name, dir, body);
        try hooks_text.appendSlice(arena, try std.fmt.allocPrint(arena, "{{\"id\":\"h{d}\",\"tool\":\"shell\",\"command\":\"{s}\"}}", .{ index, script }));
    }
    try hooks_text.appendSlice(arena, "]}}");
    try world.writeOwn(hooks_text.items);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "c20");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    var cancel_flag: std.atomic.Value(bool) = .init(false);
    var cancel_at_ms = std.atomic.Value(i64).init(0);
    const Canceller = struct {
        path: []const u8,
        flag: *std.atomic.Value(bool),
        at: *std.atomic.Value(i64),
        fn run(self: @This()) void {
            var spent: usize = 0;
            while (spent < 5000) : (spent += 1) {
                const text = std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), self.path, std.heap.page_allocator, .limited(1 << 20)) catch {
                    yieldTick();
                    continue;
                };
                defer std.heap.page_allocator.free(text);
                var lines: usize = 0;
                for (text) |byte| if (byte == '\n') {
                    lines += 1;
                };
                if (lines >= 8) break;
                yieldTick();
            }
            self.at.store(io_mod.awakeMilliTimestamp(), .release);
            self.flag.store(true, .seq_cst);
        }
    };
    const canceller = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{
        .path = runs_file,
        .flag = &cancel_flag,
        .at = &cancel_at_ms,
    }});
    const result = hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .{ .flag = &cancel_flag });
    const returned_at = io_mod.awakeMilliTimestamp();
    canceller.join();
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expect(returned_at - cancel_at_ms.load(.acquire) < 1000);

    const ran = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), runs_file, arena, .limited(1 << 20));
    var lines: usize = 0;
    for (ran) |byte| if (byte == '\n') {
        lines += 1;
    };
    try std.testing.expectEqual(@as(usize, 8), lines);
    const trace_lines = try capturedAgentLines(arena, &capture, "c20");
    var starts: usize = 0;
    var stopped: usize = 0;
    for (trace_lines) |line| {
        if (std.mem.find(u8, line, "event=start ") != null) starts += 1;
        if (std.mem.find(u8, line, "how=stopped") != null) stopped += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), starts);
    try std.testing.expectEqual(@as(usize, 8), stopped);
    try std.testing.expectEqualStrings("event=result agent=c20 run=1 value=cancelled", trace_lines[trace_lines.len - 2]);
    try std.testing.expectEqualStrings("event=act agent=c20 run=1 do=none", trace_lines[trace_lines.len - 1]);
}

test "8 at once across 30 hooks from 4 threads" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const script = try world.script(arena, "hold.sh", dir, "sleep 0.01; exit 0");
    var hooks_text: std.ArrayList(u8) = .empty;
    try hooks_text.appendSlice(arena, "{\"hooks\":{\"PreToolUse\":[");
    for (0..30) |index| {
        if (index > 0) try hooks_text.append(arena, ',');
        try hooks_text.appendSlice(arena, try std.fmt.allocPrint(arena, "{{\"id\":\"h{d}\",\"tool\":\"shell\",\"command\":\"{s}\"}}", .{ index, script }));
    }
    try hooks_text.appendSlice(arena, "]}}");
    try world.writeOwn(hooks_text.items);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    _ = try hooks.check(arena, makeScope(&world, "main"), Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const Worker = struct {
        hooks: *Hooks,
        workspace: []const u8,
        agent: []const u8,
        ok: bool = false,
        fn run(self: *@This()) void {
            var local = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer local.deinit();
            const local_arena = local.allocator();
            for (0..2) |_| {
                const payload: hooks_lib.Payload(.pre_tool_use) = .{
                    .tool_use_id = "call_1",
                    .tool_name = "shell",
                    .tool_input = "{}",
                };
                const outcome = self.hooks.run(local_arena, .pre_tool_use, payload, .{
                    .session_id = "main",
                    .cwd = self.workspace,
                    .agent = self.agent,
                }, .none) catch return;
                if (outcome.deny != null or outcome.allow) return;
            }
            self.ok = true;
        }
    };
    var workers = [_]Worker{
        .{ .hooks = &hooks, .workspace = world.workspace, .agent = "a1" },
        .{ .hooks = &hooks, .workspace = world.workspace, .agent = "a2" },
        .{ .hooks = &hooks, .workspace = world.workspace, .agent = "a3" },
        .{ .hooks = &hooks, .workspace = world.workspace, .agent = "a4" },
    };
    var threads: [4]std.Thread = undefined;
    for (&workers, 0..) |*worker, index| threads[index] = try std.Thread.spawn(.{}, Worker.run, .{worker});
    for (threads) |thread| thread.join();
    for (workers) |worker| try std.testing.expect(worker.ok);

    const all = try capture.finish(arena);
    var running: usize = 0;
    var max_running: usize = 0;
    var starts: usize = 0;
    var answers: usize = 0;
    var results: usize = 0;
    for (all) |line| {
        if (std.mem.find(u8, line, "event=start ") != null) {
            running += 1;
            starts += 1;
            if (running > max_running) max_running = running;
        } else if (std.mem.find(u8, line, "event=exit ") != null) {
            running -= 1;
        }
        if (std.mem.find(u8, line, "event=answer ") != null) answers += 1;
        if (std.mem.find(u8, line, "event=result ") != null) results += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), running);
    try std.testing.expect(max_running <= hooks_lib.limits.max_hooks_running);
    try std.testing.expect(max_running > 1);
    try std.testing.expectEqual(@as(usize, 4 * 2 * 30), starts);
    try std.testing.expectEqual(@as(usize, 4 * 2 * 30), answers);
    try std.testing.expectEqual(@as(usize, 4 * 2), results);
}

test "a message that comes twice in one check is shown once" {
    const alloc = std.testing.allocator;
    var hooks: Hooks = .{ .alloc = alloc, .enabled = true };
    defer hooks.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try hooks.dedupeMessages(arena, "one", &.{ "same", "other", "same" });
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "same", "other" }), found);
    try std.testing.expectEqual(@as(usize, 0), (try hooks.dedupeMessages(arena, "one", &.{ "other", "same" })).len);
    try std.testing.expectEqual(@as(usize, 1), (try hooks.dedupeMessages(arena, "two", &.{"same"})).len);
}

test "eight chats that check at once each show their messages exactly once" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    try world.writeOwn("{\"hooks\":{\"PreToolUse\":[{\"id\":\"new-one\",\"command\":\"true\"}]}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();

    const rounds = 25;
    const Chat = struct {
        hooks: *Hooks,
        workspace: []const u8,
        number: usize,
        shown: usize = 0,
        failed: bool = false,
        fn run(self: *@This()) void {
            self.checkAll() catch {
                self.failed = true;
            };
        }
        fn checkAll(self: *@This()) !void {
            var local = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer local.deinit();
            for (0..rounds) |round| {
                const id = try std.fmt.allocPrint(local.allocator(), "chat-{d}-{d}", .{ self.number, round });
                for (0..2) |_| {
                    const found = try self.hooks.check(local.allocator(), .{ .session_id = id, .cwd = self.workspace }, Cancel.none);
                    self.shown += found.messages.len;
                }
            }
        }
    };
    var chats: [8]Chat = undefined;
    var threads: [8]std.Thread = undefined;
    for (&chats, 0..) |*chat, index| {
        chat.* = .{ .hooks = &hooks, .workspace = world.workspace, .number = index };
        threads[index] = try std.Thread.spawn(.{}, Chat.run, .{chat});
    }
    for (threads) |thread| thread.join();
    for (chats) |chat| {
        try std.testing.expect(!chat.failed);
        try std.testing.expectEqual(@as(usize, rounds), chat.shown);
    }
    try std.testing.expectEqual(@as(usize, 1), hooks.snapshots.items.len);
}

const SlowCheckRead = struct {
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var io: std.Io = undefined;

    fn hook(_: *std.Io.File.Reader) void {
        started.set(io);
        release.wait(io) catch {};
    }
};

test "a cancelable hook check stops a slow read and leaves no snapshot" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    try world.writeOwn("{\"hooks\":{}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var pre = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, hooks.check(arena_state.allocator(), makeScope(&world, "pre"), .{ .flag = &pre }));
    try std.testing.expect(hooks.currentSnapshot(world.workspace) == null);
    SlowCheckRead.started = .unset;
    SlowCheckRead.release = .unset;
    SlowCheckRead.io = io;
    io_mod.test_after_reader_init = SlowCheckRead.hook;
    defer io_mod.test_after_reader_init = null;
    var flag = std.atomic.Value(bool).init(false);

    const Job = struct {
        fn run(h: *Hooks, arena: Allocator, scope: Scope, cancel_flag: *std.atomic.Value(bool)) (Allocator.Error || error{Cancelled})!Check {
            return h.check(arena, scope, .{ .flag = cancel_flag });
        }
    };
    var future = try std.Io.concurrent(io, Job.run, .{ &hooks, arena_state.allocator(), makeScope(&world, "cancel"), &flag });
    SlowCheckRead.started.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(5_000) } }) catch
        return error.TestUnexpectedResult;
    flag.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, future.cancel(io));
    try std.testing.expect(hooks.currentSnapshot(world.workspace) == null);
    io_mod.test_after_reader_init = null;
    const checked = try hooks.check(arena_state.allocator(), makeScope(&world, "cancel"), Cancel.none);
    try std.testing.expect(checked.stop == null);
    try world.writeOwn("{not json");
    flag.store(false, .seq_cst);
    const broken = try hooks.check(arena_state.allocator(), makeScope(&world, "stop"), .{ .flag = &flag });
    try std.testing.expect(broken.stop != null);
}

test "a slow read of the hook files does not hold up notify or listens" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try world.writeOwn("{\"hooks\":{\"Notification\":[{\"id\":\"ding\",\"command\":\"true\"}]}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    _ = try hooks.check(arena_state.allocator(), makeScope(&world, "main"), Cancel.none);

    const Caller = struct {
        hooks: *Hooks,
        at: Scope,
        returned: std.Io.Event = .unset,
        fn run(self: *@This()) void {
            _ = self.hooks.listens(.notification);
            _ = self.hooks.notify(.{ .kind = .question, .message = "ready" }, self.at);
            self.returned.set(io_mod.getIo());
        }
    };
    const io = io_mod.getIo();
    var caller: Caller = .{ .hooks = &hooks, .at = makeScope(&world, "main") };
    // The lock stands for a read that hangs on a slow disk.
    hooks.load_mutex.lockUncancelable(io);
    const thread = std.Thread.spawn(.{}, Caller.run, .{&caller}) catch |err| {
        hooks.load_mutex.unlock(io);
        return err;
    };
    const waited = caller.returned.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(10_000) } });
    hooks.load_mutex.unlock(io);
    thread.join();
    try waited;
}

test "deinit stops and joins running Notification hooks" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pid_file = try std.Io.Dir.path.join(arena, &.{ world.root, "pid" });
    const script = try world.script(arena, "long.sh", try ownDir(arena, &world), try std.fmt.allocPrint(arena, "echo $$ > '{s}'; sleep 30", .{pid_file}));
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"Notification\":[{{\"id\":\"long\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "dn");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    _ = hooks.notify(.{ .kind = .question, .message = "Pick one" }, scope);
    try waitForFile(pid_file, 5000);
    const pid_text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), pid_file, arena, .limited(64));
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, pid_text, " \r\n"), 10);
    const started_ms = io_mod.awakeMilliTimestamp();
    hooks.deinit();
    const elapsed = io_mod.awakeMilliTimestamp() - started_ms;
    try std.testing.expect(elapsed < 1500);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(0)));
    const lines = try capturedAgentLines(arena, &capture, "dn");
    var saw_stopped = false;
    for (lines) |line| {
        if (std.mem.find(u8, line, "event=exit ") != null and std.mem.find(u8, line, "how=stopped") != null) saw_stopped = true;
        try std.testing.expect(std.mem.find(u8, line, "event=result") == null);
        try std.testing.expect(std.mem.find(u8, line, "event=act") == null);
    }
    try std.testing.expect(saw_stopped);
}

test "200 runs leave no open file descriptor" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "exit.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "fd");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const before = try openFdCount();
    for (0..200) |_| {
        var local = std.heap.ArenaAllocator.init(alloc);
        defer local.deinit();
        _ = try hooks.run(local.allocator(), .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    }
    const after = try openFdCount();
    try std.testing.expectEqual(before, after);
}

fn openFdCount() !usize {
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true }) catch
        try std.Io.Dir.openDirAbsolute(io, "/dev/fd", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |_| count += 1;
    return count;
}

const TraceFields = struct {
    step: []const u8 = "",
    agent: []const u8 = "",
    run: []const u8 = "",
    on: []const u8 = "",
    hook: []const u8 = "",
    value: []const u8 = "",
    how: []const u8 = "",
    state: []const u8 = "",
    hooks: []const u8 = "",
    input: []const u8 = "",
    action: []const u8 = "",
    file: []const u8 = "",
    loop: []const u8 = "",
    call: []const u8 = "",
};

fn parseTraceLine(line: []const u8) !TraceFields {
    var fields: TraceFields = .{};
    var tokens = std.mem.splitScalar(u8, line, ' ');
    while (tokens.next()) |token| {
        if (token.len == 0) continue;
        const cut = std.mem.findScalar(u8, token, '=') orelse return error.TestUnexpectedResult;
        const key = token[0..cut];
        const value = token[cut + 1 ..];
        if (std.mem.eql(u8, key, "event")) {
            fields.step = value;
        } else if (std.mem.eql(u8, key, "agent")) {
            fields.agent = value;
        } else if (std.mem.eql(u8, key, "run")) {
            fields.run = value;
        } else if (std.mem.eql(u8, key, "on")) {
            fields.on = value;
        } else if (std.mem.eql(u8, key, "hook")) {
            fields.hook = value;
        } else if (std.mem.eql(u8, key, "value")) {
            fields.value = value;
        } else if (std.mem.eql(u8, key, "how")) {
            fields.how = value;
        } else if (std.mem.eql(u8, key, "state")) {
            fields.state = value;
        } else if (std.mem.eql(u8, key, "hooks")) {
            fields.hooks = value;
        } else if (std.mem.eql(u8, key, "input")) {
            fields.input = value;
        } else if (std.mem.eql(u8, key, "do")) {
            fields.action = value;
        } else if (std.mem.eql(u8, key, "file")) {
            fields.file = value;
        } else if (std.mem.eql(u8, key, "loop")) {
            fields.loop = value;
        } else if (std.mem.eql(u8, key, "call")) {
            fields.call = value;
        } else {
            return error.TestUnexpectedResult;
        }
    }
    if (fields.step.len == 0 or fields.agent.len == 0) return error.TestUnexpectedResult;
    return fields;
}

const CheckHook = struct {
    name: []const u8,
    matched: bool = false,
    trust: ?[]const u8 = null,
    started: bool = false,
    exited: bool = false,
    stopped: bool = false,
    how: []const u8 = "",
    answered: bool = false,
    answer: ?[]const u8 = null,
    input: ?[]const u8 = null,
};

fn hookAt(list: *[12]CheckHook, count: *usize, name: []const u8) *CheckHook {
    for (list[0..count.*]) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    list[count.*] = .{ .name = name };
    count.* += 1;
    return &list[count.* - 1];
}

fn findHook(list: *[12]CheckHook, count: usize, name: []const u8) ?*CheckHook {
    for (list[0..count]) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn isContinued(continue_ids: []const []const u8, name: []const u8) bool {
    for (continue_ids) |id| if (std.mem.eql(u8, id, name)) return true;
    return false;
}

/// Applies Q1 to Q24 as far as a PreToolUse run has them: order and
/// uniqueness per hook, trust before start, one input, result after answers,
/// the result the answers give, the act that fits it, no leaked text, and a
/// final turn_end. Rules about Stop, permissions, and model requests are
/// vacuous when those steps do not appear.
fn checkRandomTrace(lines: []const []const u8, continue_ids: []const []const u8, leaked: []const []const u8) !void {
    var hooks: [12]CheckHook = undefined;
    var hook_count: usize = 0;
    var fired = false;
    var matched_known = false;
    var matched_count: usize = 0;
    var result_seen = false;
    var result_value: ?[]const u8 = null;
    var act_seen = false;
    var act_value: ?[]const u8 = null;
    var turn_end_seen = false;
    var agent: []const u8 = "";
    var start_input: ?[]const u8 = null;

    for (lines, 0..) |line, line_index| {
        for (leaked) |secret| {
            if (secret.len > 0 and std.mem.find(u8, line, secret) != null) return error.TestUnexpectedResult;
        }
        const fields = try parseTraceLine(line);
        if (agent.len == 0) agent = fields.agent else if (!std.mem.eql(u8, agent, fields.agent)) return error.TestUnexpectedResult;
        if (turn_end_seen) return error.TestUnexpectedResult;
        if (result_seen and !(std.mem.eql(u8, fields.step, "act") or std.mem.eql(u8, fields.step, "turn_end"))) return error.TestUnexpectedResult;
        if (std.mem.eql(u8, fields.step, "load")) {
            if (fired) return error.TestUnexpectedResult;
            if (!std.mem.eql(u8, fields.loop, "no")) return error.TestUnexpectedResult;
            if (!(std.mem.eql(u8, fields.file, "own") or std.mem.eql(u8, fields.file, "project"))) return error.TestUnexpectedResult;
            if (!(std.mem.eql(u8, fields.state, "ok") or std.mem.eql(u8, fields.state, "missing"))) return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, fields.step, "fire")) {
            if (fired or !std.mem.eql(u8, fields.run, "1") or !std.mem.eql(u8, fields.on, "PreToolUse")) return error.TestUnexpectedResult;
            if (fields.call.len == 0) return error.TestUnexpectedResult;
            fired = true;
        } else if (std.mem.eql(u8, fields.step, "match")) {
            if (!fired or matched_known or !std.mem.eql(u8, fields.run, "1") or fields.hooks.len == 0) return error.TestUnexpectedResult;
            matched_known = true;
            if (!std.mem.eql(u8, fields.hooks, "-")) {
                var names = std.mem.splitScalar(u8, fields.hooks, ',');
                while (names.next()) |name| {
                    if (matched_count >= 12) return error.TestUnexpectedResult;
                    matched_count += 1;
                    hookAt(&hooks, &hook_count, name).matched = true;
                }
            }
        } else if (std.mem.eql(u8, fields.step, "trust")) {
            if (!matched_known or !std.mem.eql(u8, fields.run, "1") or !std.mem.eql(u8, fields.loop, "no")) return error.TestUnexpectedResult;
            const entry = findHook(&hooks, hook_count, fields.hook) orelse return error.TestUnexpectedResult;
            if (!entry.matched or entry.trust != null or entry.started or entry.answered) return error.TestUnexpectedResult;
            if (!(std.mem.eql(u8, fields.state, "trusted") or std.mem.eql(u8, fields.state, "new") or std.mem.eql(u8, fields.state, "changed"))) return error.TestUnexpectedResult;
            entry.trust = fields.state;
        } else if (std.mem.eql(u8, fields.step, "start")) {
            if (!std.mem.eql(u8, fields.run, "1") or fields.input.len != 8) return error.TestUnexpectedResult;
            const entry = findHook(&hooks, hook_count, fields.hook) orelse return error.TestUnexpectedResult;
            if (!entry.matched or entry.started or entry.trust == null or !std.mem.eql(u8, entry.trust.?, "trusted")) return error.TestUnexpectedResult;
            for (fields.input) |ch| {
                if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return error.TestUnexpectedResult;
            }
            entry.started = true;
            entry.input = fields.input;
            if (start_input) |first| {
                if (!std.mem.eql(u8, first, fields.input)) return error.TestUnexpectedResult;
            } else start_input = fields.input;
        } else if (std.mem.eql(u8, fields.step, "exit")) {
            if (!std.mem.eql(u8, fields.run, "1")) return error.TestUnexpectedResult;
            const entry = findHook(&hooks, hook_count, fields.hook) orelse return error.TestUnexpectedResult;
            if (!entry.started or entry.exited) return error.TestUnexpectedResult;
            entry.exited = true;
            entry.how = fields.how;
            entry.stopped = std.mem.eql(u8, fields.how, "stopped");
            if (entry.stopped and result_seen) return error.TestUnexpectedResult;
            if (!(std.mem.eql(u8, fields.how, "stopped") or std.mem.startsWith(u8, fields.how, "exit:") or
                std.mem.startsWith(u8, fields.how, "signal:") or std.mem.eql(u8, fields.how, "timeout") or
                std.mem.eql(u8, fields.how, "not_started"))) return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, fields.step, "answer")) {
            if (!std.mem.eql(u8, fields.run, "1")) return error.TestUnexpectedResult;
            const entry = findHook(&hooks, hook_count, fields.hook) orelse return error.TestUnexpectedResult;
            if (entry.answered) return error.TestUnexpectedResult;
            if (std.mem.eql(u8, fields.value, "changed")) {
                if (entry.started or entry.trust == null or !std.mem.eql(u8, entry.trust.?, "changed")) return error.TestUnexpectedResult;
            } else {
                if (!entry.started or !entry.exited or entry.stopped or entry.trust == null or !std.mem.eql(u8, entry.trust.?, "trusted")) return error.TestUnexpectedResult;
                if (!(std.mem.eql(u8, fields.value, "none") or std.mem.eql(u8, fields.value, "allow") or
                    std.mem.eql(u8, fields.value, "deny") or std.mem.eql(u8, fields.value, "broken"))) return error.TestUnexpectedResult;
                if (!std.mem.eql(u8, fields.value, "broken") and !std.mem.eql(u8, entry.how, "exit:0")) {
                    return error.TestUnexpectedResult;
                }
            }
            entry.answered = true;
            entry.answer = fields.value;
        } else if (std.mem.eql(u8, fields.step, "result")) {
            if (!matched_known or result_seen or !std.mem.eql(u8, fields.run, "1")) return error.TestUnexpectedResult;
            if (fields.value.len == 0) return error.TestUnexpectedResult;
            var stopped_count: usize = 0;
            var answer_count: usize = 0;
            var blocking = false;
            var any_allow = false;
            for (hooks[0..hook_count]) |entry| {
                if (entry.stopped) {
                    stopped_count += 1;
                    continue;
                }
                if (entry.answer) |answer| {
                    answer_count += 1;
                    if (std.mem.eql(u8, answer, "deny") or std.mem.eql(u8, answer, "changed")) blocking = true;
                    if (std.mem.eql(u8, answer, "broken") and !isContinued(continue_ids, entry.name)) blocking = true;
                    if (std.mem.eql(u8, answer, "allow")) any_allow = true;
                }
            }
            if (std.mem.eql(u8, fields.value, "cancelled")) {
                if (stopped_count == 0) return error.TestUnexpectedResult;
                for (hooks[0..hook_count]) |entry| {
                    if (entry.started and !entry.exited) return error.TestUnexpectedResult;
                    if (entry.exited and !entry.stopped and !entry.answered) return error.TestUnexpectedResult;
                }
            } else {
                if (stopped_count != 0) return error.TestUnexpectedResult;
                if (answer_count == 0) return error.TestUnexpectedResult;
                for (hooks[0..hook_count]) |entry| {
                    if (!entry.matched) continue;
                    if (entry.trust == null) return error.TestUnexpectedResult;
                    if (std.mem.eql(u8, entry.trust.?, "new")) continue;
                    if (std.mem.eql(u8, entry.trust.?, "trusted") and (!entry.started or !entry.exited or !entry.answered)) return error.TestUnexpectedResult;
                    if (std.mem.eql(u8, entry.trust.?, "changed") and !entry.answered) return error.TestUnexpectedResult;
                }
                const expected: []const u8 = if (blocking) "deny" else if (any_allow) "allow" else "none";
                if (!std.mem.eql(u8, fields.value, expected)) return error.TestUnexpectedResult;
            }
            result_seen = true;
            result_value = fields.value;
        } else if (std.mem.eql(u8, fields.step, "act")) {
            if (act_seen or !std.mem.eql(u8, fields.run, "1")) return error.TestUnexpectedResult;
            act_seen = true;
            act_value = fields.action;
            if (result_value) |value| {
                const expected: []const u8 = if (std.mem.eql(u8, value, "deny")) "block" else if (std.mem.eql(u8, value, "allow")) "allow" else if (std.mem.eql(u8, value, "cancelled")) "none" else "ask";
                if (!std.mem.eql(u8, fields.action, expected)) return error.TestUnexpectedResult;
            } else {
                for (hooks[0..hook_count]) |entry| {
                    if (entry.started or entry.answered) return error.TestUnexpectedResult;
                    if (!std.mem.eql(u8, entry.trust orelse "new", "new")) return error.TestUnexpectedResult;
                }
                if (!std.mem.eql(u8, fields.action, "ask")) return error.TestUnexpectedResult;
            }
        } else if (std.mem.eql(u8, fields.step, "turn_end")) {
            turn_end_seen = true;
            if (line_index + 1 != lines.len) return error.TestUnexpectedResult;
        } else if (std.mem.eql(u8, fields.step, "permission") or std.mem.eql(u8, fields.step, "tool_start") or
            std.mem.eql(u8, fields.step, "tool_end") or std.mem.eql(u8, fields.step, "model_request") or
            std.mem.eql(u8, fields.step, "question"))
        {
            if (result_value != null and std.mem.eql(u8, result_value.?, "cancelled")) return error.TestUnexpectedResult;
        } else {
            return error.TestUnexpectedResult;
        }
    }
    if (!fired or !matched_known or !act_seen or !turn_end_seen) return error.TestUnexpectedResult;
    for (hooks[0..hook_count]) |entry| {
        if (entry.started and !entry.exited) return error.TestUnexpectedResult;
        if (std.mem.eql(u8, entry.trust orelse "", "changed") and !entry.answered) return error.TestUnexpectedResult;
    }
    if (result_seen and !act_seen) return error.TestUnexpectedResult;
}

test "random runs with 1 to 12 hooks obey the hook trace rules" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1228_08);
    const random = prng.random();
    const Kind = enum { none, allow, deny, broken_exit, broken_output, broken_continue_decision };
    const TrustState = enum { trusted, new, changed };
    const Spec = struct {
        id: []const u8,
        command: []const u8,
        kind: Kind,
        continue_on_broken: bool,
        trust_state: TrustState,
        delay: []const u8,
    };
    for (0..10) |iteration| {
        var world = try TestWorld.init(alloc);
        defer world.deinit(alloc);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const count = random.intRangeAtMost(usize, 1, 12);
        const do_cancel = random.boolean();
        const marker = try std.Io.Dir.path.join(arena, &.{ world.root, "cancel.marker" });
        const dir = try ownDir(arena, &world);
        var specs: [12]Spec = undefined;
        const delays = [_][]const u8{ "", "sleep 0.002; ", "sleep 0.01; ", "sleep 0.03; " };
        var continue_ids: std.ArrayList([]const u8) = .empty;
        for (0..count) |index| {
            const id = try std.fmt.allocPrint(arena, "h{d}", .{index});
            const kind: Kind = @fromBackingInt(@intCast(random.uintLessThan(u8, 6)));
            const state: TrustState = if (do_cancel and index == 0)
                .trusted
            else
                @fromBackingInt(@intCast(random.uintLessThan(u8, 3)));
            const continue_on_broken = random.boolean();
            const delay = delays[random.uintLessThan(usize, delays.len)];
            const name = try std.fmt.allocPrint(arena, "h{d}.sh", .{index});
            const body = if (do_cancel and index == 0)
                try std.fmt.allocPrint(arena, "touch '{s}'; sleep 0.5; exit 0", .{marker})
            else
                try scriptBody(arena, kind, delay);
            const command = try world.script(arena, name, dir, body);
            specs[index] = .{
                .id = id,
                .command = command,
                .kind = kind,
                .continue_on_broken = continue_on_broken,
                .trust_state = state,
                .delay = delay,
            };
            if (continue_on_broken) try continue_ids.append(arena, id);
        }
        try writeHooksJson(&world, arena, specs[0..count]);
        var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
        defer hooks.deinit();
        var capture = try steps.Capture.start(alloc);
        defer capture.stop(alloc);
        const session = try std.fmt.allocPrint(arena, "r{d}", .{iteration});
        const scope = makeScope(&world, session);
        _ = try hooks.check(arena, scope, Cancel.none);
        try approveStates(&hooks, &world, alloc, specs[0..count]);

        var any_changed = false;
        for (specs[0..count], 0..) |spec, index| {
            if (spec.trust_state != .changed) continue;
            any_changed = true;
            const new_name = try std.fmt.allocPrint(arena, "h{d}_v2.sh", .{index});
            const body = try scriptBody(arena, spec.kind, spec.delay);
            specs[index].command = try world.script(arena, new_name, dir, body);
        }
        if (any_changed) try writeHooksJson(&world, arena, specs[0..count]);

        var cancel_flag: std.atomic.Value(bool) = .init(false);
        const Canceller = struct {
            marker: []const u8,
            flag: *std.atomic.Value(bool),
            fn run(self: @This()) void {
                waitForFile(self.marker, 3000) catch {};
                self.flag.store(true, .seq_cst);
            }
        };
        var canceller: ?std.Thread = null;
        if (do_cancel) {
            canceller = try std.Thread.spawn(.{}, Canceller.run, .{Canceller{
                .marker = marker,
                .flag = &cancel_flag,
            }});
        }
        const payload: hooks_lib.Payload(.pre_tool_use) = .{
            .tool_use_id = "call_1",
            .tool_name = "shell",
            .tool_input = "{\"command\":\"echo SECRET_INPUT_TEXT\"}",
        };
        const result = hooks.run(arena, .pre_tool_use, payload, scope, .{ .flag = if (do_cancel) &cancel_flag else null });
        if (do_cancel) {
            canceller.?.join();
            try std.testing.expectError(error.Cancelled, result);
        } else {
            _ = try result;
        }
        hooks.step(scope, .{ .turn_end = {} });
        const lines = try capturedAgentLines(arena, &capture, session);
        try checkRandomTrace(lines, continue_ids.items, &.{ "SECRET_INPUT_TEXT", "DIRECT_ANSWER_TEXT" });
    }
}

fn scriptBody(arena: Allocator, kind: anytype, delay: []const u8) ![]const u8 {
    const tail: []const u8 = switch (kind) {
        .none => "exit 0",
        .allow => "printf '%s' '{\"decision\":\"allow\"}'",
        .deny => "printf '%s' '{\"decision\":\"deny\",\"reason\":\"DIRECT_ANSWER_TEXT\"}'",
        .broken_exit => "exit 2",
        .broken_output => "printf '%s' 'hello'; exit 0",
        .broken_continue_decision => "printf '%s' '{\"decision\":\"continue\",\"reason\":\"x\"}'; exit 0",
    };
    return std.fmt.allocPrint(arena, "{s}{s}", .{ delay, tail });
}

fn writeHooksJson(world: *TestWorld, arena: Allocator, specs: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try out.writer.writeAll("{\"hooks\":{\"PreToolUse\":[");
    for (specs, 0..) |spec, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"id\":\"{s}\",\"tool\":\"shell\",\"command\":\"{s}\"", .{ spec.id, spec.command });
        if (spec.continue_on_broken) try out.writer.writeAll(",\"if_broken\":\"continue\"");
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("]}}");
    try world.writeOwn(out.written());
}

fn approveStates(hooks: *Hooks, world: *TestWorld, alloc: Allocator, specs: anytype) !void {
    const snapshot = hooks.activeSnapshot(world.workspace) orelse return error.TestUnexpectedResult;
    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    for (snapshot.entries, 0..) |entry, index| {
        if (index < specs.len and (specs[index].trust_state == .trusted or specs[index].trust_state == .changed)) {
            _ = try store.approveHook(alloc, entry.file_path, entry.hook.id, trust.hookHash(entry.hook));
        }
    }
    const trust_file = try folder_trust.path(alloc, world.home);
    defer alloc.free(trust_file);
    try folder_trust.save(alloc, trust_file, &store);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try hooks.check(arena_state.allocator(), .{ .session_id = "approve", .cwd = world.workspace }, Cancel.none);
}

test "an unreadable trust file turns a snapshot trusted hook into changed before start" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "guard.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "unreadable");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const trust_file = try folder_trust.path(arena, world.home);
    try writeFile(trust_file, "{not valid json", 0o600);
    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny != null);
    try std.testing.expect(outcome.deny.? == .changed);
    const lines = try capturedAgentLines(arena, &capture, "unreadable");
    try std.testing.expectEqual(@as(usize, 8), lines.len);
    try std.testing.expectEqualStrings("event=trust agent=unreadable run=1 hook=guard state=changed loop=no", lines[4]);
    try std.testing.expectEqualStrings("event=answer agent=unreadable run=1 hook=guard value=changed", lines[5]);
    for (lines) |line| try std.testing.expect(std.mem.find(u8, line, "event=start ") == null);
}

test "enabled with no hooks listens nowhere and run writes nothing" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeOwn("{\"hooks\":{}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "none");
    _ = try hooks.check(arena, scope, Cancel.none);
    const before = (try capture.finish(arena)).len;
    for ([_]Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification }) |tag| {
        try std.testing.expect(!hooks.listens(tag));
    }
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    _ = try hooks.run(arena, .user_prompt_submit, .{ .prompt = "hi" }, scope, .none);
    _ = try hooks.run(arena, .session_start, {}, scope, .none);
    _ = try hooks.run(arena, .stop, .{ .continuation_active = false }, scope, .none);
    _ = try hooks.run(arena, .notification, .{ .kind = .question, .message = "q" }, scope, .none);
    _ = hooks.notify(.{ .kind = .question, .message = "q" }, scope);
    const after = (try capture.finish(arena)).len;
    try std.testing.expectEqual(before, after);
}

test "fixing the own file loads the project file that was skipped" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const marker = try std.Io.Dir.path.join(arena, &.{ world.root, "project.ran" });
    const project_dir = try std.Io.Dir.path.join(arena, &.{ world.workspace, ".fx" });
    const script = try world.script(arena, "p.sh", project_dir, try std.fmt.allocPrint(arena, "touch '{s}'", .{marker}));
    try world.writeProject(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"p\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    try world.writeOwn("{not json");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "f1");
    const first = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expect(first.stop != null);

    const project_bytes = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), world.project_file, arena, .limited(1 << 20));
    const parsed = try hooks_lib.parseFile(arena, project_bytes);
    const project_hooks = switch (parsed) {
        .hooks => |loaded| loaded.hooks,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), project_hooks.len);
    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    _ = try store.approveHook(alloc, world.project_file, project_hooks[0].id, trust.hookHash(project_hooks[0]));
    _ = try store.trustFolder(alloc, world.workspace);
    const trust_file = try folder_trust.path(arena, world.home);
    try folder_trust.save(alloc, trust_file, &store);

    try world.writeOwn("{\"hooks\":{}}");
    const fixed = try hooks.check(arena, scope, Cancel.none);
    try std.testing.expect(fixed.stop == null);
    try std.testing.expectEqual(@as(usize, 0), fixed.messages.len);
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.Io.Dir.cwd().access(io_mod.getIo(), marker, .{});
    const lines = try capturedAgentLines(arena, &capture, "f1");
    var saw_project_ok = false;
    for (lines) |line| {
        if (std.mem.eql(u8, line, "event=load agent=f1 file=project state=ok loop=no")) saw_project_ok = true;
    }
    try std.testing.expect(saw_project_ok);
}

test "a bad project file follows folder trust both directions" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeProject("{not json");
    const trust_file = try folder_trust.path(arena, world.home);
    var store: folder_trust.Store = .{};
    defer store.deinit(alloc);
    try folder_trust.save(alloc, trust_file, &store);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const untrusted = try hooks.check(arena, makeScope(&world, "u1"), Cancel.none);
    try std.testing.expect(untrusted.stop == null);
    try std.testing.expectEqual(@as(usize, 1), untrusted.messages.len);
    try std.testing.expect(std.mem.startsWith(u8, untrusted.messages[0], "fx cannot read .fx/hooks.json: line 1 is not valid JSON."));

    _ = try store.trustFolder(alloc, world.workspace);
    try folder_trust.save(alloc, trust_file, &store);
    const trusted = try hooks.check(arena, makeScope(&world, "u2"), Cancel.none);
    try std.testing.expect(trusted.stop != null);
    try std.testing.expect(std.mem.startsWith(u8, trusted.stop.?, "fx cannot read .fx/hooks.json: line 1 is not valid JSON."));
    try std.testing.expect(std.mem.endsWith(u8, trusted.stop.?, hooks_lib.messages.fix_hint));
    try std.testing.expectEqual(@as(usize, 0), trusted.messages.len);

    var empty: folder_trust.Store = .{};
    defer empty.deinit(alloc);
    try folder_trust.save(alloc, trust_file, &empty);
    const back = try hooks.check(arena, makeScope(&world, "u3"), Cancel.none);
    try std.testing.expect(back.stop == null);
    try std.testing.expectEqual(@as(usize, 1), back.messages.len);
    try std.testing.expect(std.mem.startsWith(u8, back.messages[0], "fx cannot read .fx/hooks.json: line 1 is not valid JSON."));
}

test "invalid and duplicate-key tool input is a masked JSON string" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture_file = try std.Io.Dir.path.join(arena, &.{ world.root, "masked.json" });
    const script = try world.script(arena, "mask.sh", try ownDir(arena, &world), try std.fmt.allocPrint(arena, "cat > '{s}'; if grep -q '\"command\":' '{s}'; then printf '%s' '{{\"decision\":\"allow\"}}'; exit 0; else echo 'cannot read .tool_input.command' >&2; exit 2; fi", .{ capture_file, capture_file }));
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"mask\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "mask");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const secret = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const cases = [_][]const u8{
        try std.fmt.allocPrint(arena, "not json {s}", .{secret}),
        try std.fmt.allocPrint(arena, "{{\"command\":\"echo {s}\",\"command\":\"echo {s}\"}}", .{ secret, secret }),
    };
    for (cases, 0..) |input, index| {
        const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", input), scope, .none);
        try std.testing.expect(outcome.deny != null);
        try std.testing.expect(outcome.deny.? == .broken);
        const text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), capture_file, arena, .limited(1 << 20));
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object;
        const tool_input = root.get("tool_input") orelse return error.TestUnexpectedResult;
        const sent = switch (tool_input) {
            .string => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(std.mem.find(u8, sent, secret) == null);
        try std.testing.expect(std.mem.find(u8, sent, "[redacted]") != null);
        if (index == 0) {
            try std.testing.expectEqualStrings("not json [redacted]", sent);
        } else {
            try std.testing.expect(std.mem.find(u8, sent, "command") != null);
        }
    }
}

test "run without check loads files and runs hooks" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "ok.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var setup = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    _ = try setup.check(arena, makeScope(&world, "setup"), Cancel.none);
    try approveAll(&setup, &world, alloc);
    setup.deinit();

    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "n7");
    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny == null and !outcome.allow);
    const lines = try capturedAgentLines(arena, &capture, "n7");
    var saw_fire = false;
    var saw_start = false;
    var saw_result = false;
    for (lines) |line| {
        if (std.mem.find(u8, line, "event=fire ") != null) saw_fire = true;
        if (std.mem.find(u8, line, "event=start ") != null) saw_start = true;
        if (std.mem.find(u8, line, "event=result ") != null) saw_result = true;
    }
    try std.testing.expect(saw_fire and saw_start and saw_result);
}

test "run without check returns the stop text as deny or as a message" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeOwn("{not json");
    var expected_hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    const expected_check = try expected_hooks.check(arena, .{ .session_id = "expected", .cwd = world.workspace }, Cancel.none);
    const expected_stop = expected_check.stop orelse return error.TestUnexpectedResult;
    expected_hooks.deinit();

    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "st7");
    const pre = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(pre.deny != null);
    try std.testing.expectEqualStrings(expected_stop, switch (pre.deny.?) {
        .denied => |value| value.reason,
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expect(!pre.allow);

    const prompt = try hooks.run(arena, .user_prompt_submit, .{ .prompt = "hi" }, scope, .none);
    try std.testing.expect(prompt.deny != null);
    try std.testing.expectEqualStrings(expected_stop, switch (prompt.deny.?) {
        .denied => |value| value.reason,
        else => return error.TestUnexpectedResult,
    });

    const post = try hooks.run(arena, .post_tool_use, .{ .tool_use_id = "c", .tool_name = "shell", .tool_input = "{}", .tool_result = "ok" }, scope, .none);
    try std.testing.expectEqual(@as(usize, 1), post.messages.len);
    try std.testing.expectEqualStrings(expected_stop, post.messages[0]);
    const start = try hooks.run(arena, .session_start, {}, scope, .none);
    try std.testing.expectEqualStrings(expected_stop, start.messages[0]);
    const stop = try hooks.run(arena, .stop, .{ .continuation_active = false }, scope, .none);
    try std.testing.expectEqualStrings(expected_stop, stop.messages[0]);
    const notification = try hooks.run(arena, .notification, .{ .kind = .question, .message = "q" }, scope, .none);
    try std.testing.expectEqualStrings(expected_stop, notification.messages[0]);
}

test "notify without a snapshot loads off the caller and delivers the stop text" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeOwn("{not json");
    var expected_hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    const expected_check = try expected_hooks.check(arena, .{ .session_id = "expected", .cwd = world.workspace }, Cancel.none);
    const expected_stop = expected_check.stop orelse return error.TestUnexpectedResult;
    expected_hooks.deinit();

    const Capture = struct {
        event: std.Io.Event = .unset,
        text: ?[]const u8 = null,
        fn deliver(ctx: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text = text;
            self.event.set(io_mod.getIo());
        }
    };
    var sink = Capture{};
    var hooks = try Hooks.init(alloc, .{
        .enabled = true,
        .home = world.home,
        .notice_sink = .{ .ctx = &sink, .deliver = Capture.deliver },
    });
    defer hooks.deinit();
    const scope = makeScope(&world, "n7s");
    _ = hooks.notify(.{ .kind = .question, .message = "Pick one" }, scope);
    sink.event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(2000) } }) catch return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected_stop, sink.text.?);
}

test "notify without a snapshot runs a Notification hook off the caller" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ding = try world.script(arena, "ding.sh", try ownDir(arena, &world), "exit 1");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"Notification\":[{{\"id\":\"ding\",\"command\":\"{s}\"}}]}}}}", .{ding}));
    var setup = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    _ = try setup.check(arena, makeScope(&world, "setup"), Cancel.none);
    try approveAll(&setup, &world, alloc);
    setup.deinit();

    const Capture = struct {
        event: std.Io.Event = .unset,
        text: ?[]const u8 = null,
        fn deliver(ctx: *anyopaque, _: []const u8, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.text = text;
            self.event.set(io_mod.getIo());
        }
    };
    var sink = Capture{};
    var hooks = try Hooks.init(alloc, .{
        .enabled = true,
        .home = world.home,
        .notice_sink = .{ .ctx = &sink, .deliver = Capture.deliver },
    });
    defer hooks.deinit();
    const scope = makeScope(&world, "n7r");
    _ = hooks.notify(.{ .kind = .permission_prompt, .message = "Pick one" }, scope);
    sink.event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(2000) } }) catch return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, sink.text.?, "Hook ding could not run and fx continued without it: it exited with code 1") != null);
}

test "the hook log time_ms is the wall clock" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "ok.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "logt");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const before = io_mod.milliTimestamp();
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    const after = io_mod.milliTimestamp();
    const log_path = try log_mod.path(arena, world.home);
    const text = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), log_path, arena, .limited(1 << 20));
    const line = std.mem.sliceTo(text, '\n');
    const root = (try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{})).object;
    const time_ms = root.get("time_ms") orelse return error.TestUnexpectedResult;
    try std.testing.expect(time_ms.integer >= before - 1000);
    try std.testing.expect(time_ms.integer <= after + 1000);
    const duration = root.get("duration_ms") orelse return error.TestUnexpectedResult;
    try std.testing.expect(duration.integer >= 0);
}

fn waitForTraceContains(path: []const u8, needle: []const u8, limit_ms: usize) !void {
    var spent: usize = 0;
    while (spent < limit_ms) : (spent += 1) {
        const text = std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, std.heap.page_allocator, .limited(1 << 20)) catch {
            yieldTick();
            continue;
        };
        defer std.heap.page_allocator.free(text);
        if (std.mem.find(u8, text, needle) != null) return;
        yieldTick();
    }
    return error.TestUnexpectedResult;
}

test "notify returns while eight hooks hold every slot on a FIFO" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const fifo = try std.Io.Dir.path.joinZ(arena, &.{ world.root, "hold.fifo" });
    try testing_fifo.makeFifo(fifo.ptr);
    const fifo_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), fifo, .{ .mode = .read_write });
    var hooks_text: std.ArrayList(u8) = .empty;
    try hooks_text.appendSlice(arena, "{\"hooks\":{\"PreToolUse\":[");
    var markers: [8][]const u8 = undefined;
    for (0..8) |index| {
        if (index > 0) try hooks_text.append(arena, ',');
        const marker = try std.Io.Dir.path.join(arena, &.{ world.root, try std.fmt.allocPrint(arena, "hold{d}.started", .{index}) });
        markers[index] = marker;
        const body = try std.fmt.allocPrint(arena, "touch '{s}'; read line < '{s}' || true; exit 0", .{ marker, fifo });
        const script = try world.script(arena, try std.fmt.allocPrint(arena, "hold{d}.sh", .{index}), dir, body);
        try hooks_text.appendSlice(arena, try std.fmt.allocPrint(arena, "{{\"id\":\"hold{d}\",\"tool\":\"shell\",\"command\":\"{s}\"}}", .{ index, script }));
    }
    try hooks_text.appendSlice(arena, "],\"Notification\":[{\"id\":\"ding\",\"command\":\"/usr/bin/true\"}]}}");
    try world.writeOwn(hooks_text.items);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "f3");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const Worker = struct {
        hooks: *Hooks,
        workspace: []const u8,
        finished: *std.atomic.Value(bool),
        fn run(self: @This()) void {
            defer self.finished.store(true, .release);
            var local = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer local.deinit();
            _ = self.hooks.run(local.allocator(), .pre_tool_use, prePayload("shell", "{}"), .{
                .session_id = "f3",
                .cwd = self.workspace,
                .agent = "f3",
            }, .none) catch {};
        }
    };
    var pre_finished: std.atomic.Value(bool) = .init(false);
    const pre_thread = try std.Thread.spawn(.{}, Worker.run, .{Worker{
        .hooks = &hooks,
        .workspace = world.workspace,
        .finished = &pre_finished,
    }});
    for (markers) |marker| try waitForFile(marker, 5000);

    const Release = struct {
        file: std.Io.File,
        release: *std.Io.Event,
        fn run(self: @This()) void {
            const io = io_mod.getIo();
            self.release.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(500) } }) catch {};
            self.file.close(io);
        }
    };
    var release: std.Io.Event = .unset;
    const release_thread = try std.Thread.spawn(.{}, Release.run, .{Release{ .file = fifo_file, .release = &release }});
    const before = io_mod.awakeMilliTimestamp();
    _ = hooks.notify(.{ .kind = .question, .message = "Pick one" }, scope);
    const elapsed = io_mod.awakeMilliTimestamp() - before;
    try std.testing.expect(elapsed < 200);
    try std.testing.expect(!pre_finished.load(.acquire));

    const during = try capturedAgentLines(arena, &capture, "f3");
    var notification_run: ?[]const u8 = null;
    for (during) |line| {
        if (std.mem.find(u8, line, "event=fire ") != null and std.mem.find(u8, line, "on=Notification") != null) {
            const start = std.mem.indexOf(u8, line, "run=") orelse return error.TestUnexpectedResult;
            const end = std.mem.indexOfScalarPos(u8, line, start, ' ') orelse line.len;
            notification_run = line[start + 4 .. end];
        }
    }
    const run_id = notification_run orelse return error.TestUnexpectedResult;
    const match_prefix = try std.fmt.allocPrint(arena, "event=match agent=f3 run={s} ", .{run_id});
    var saw_match = false;
    for (during) |line| if (std.mem.startsWith(u8, line, match_prefix)) {
        saw_match = true;
    };
    try std.testing.expect(saw_match);

    release.set(io_mod.getIo());
    release_thread.join();
    pre_thread.join();
    for (hooks.tasks.items) |task| task.done.waitUncancelable(io_mod.getIo());
}

test "finished Notification tasks are freed at the next notify" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeOwn("{\"hooks\":{\"Notification\":[{\"id\":\"ding\",\"command\":\"/usr/bin/true\"}]}}");
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "f4");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    for (0..200) |_| {
        _ = hooks.notify(.{ .kind = .question, .message = "Pick one" }, scope);
        const task = hooks.tasks.items[hooks.tasks.items.len - 1];
        task.done.waitUncancelable(io_mod.getIo());
        try std.testing.expect(hooks.tasks.items.len <= 2);
    }
}

test "out of memory in notify frees every allocation" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try world.writeOwn("{\"hooks\":{\"Notification\":[{\"id\":\"ding\",\"command\":\"/usr/bin/true\"}]}}");
    const scope = makeScope(&world, "f5");
    var fail_index: usize = 0;
    var finished = false;
    while (fail_index < 2000) : (fail_index += 1) {
        var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const initial = Hooks.init(fail.allocator(), .{ .enabled = true, .home = world.home }) catch |err| {
            try std.testing.expect(err == error.OutOfMemory);
            try std.testing.expectEqual(fail.allocated_bytes, fail.freed_bytes);
            continue;
        };
        var hooks = initial;
        const checked = hooks.check(arena, scope, Cancel.none) catch |err| {
            try std.testing.expect(err == error.OutOfMemory);
            fail.fail_index = std.math.maxInt(usize);
            hooks.deinit();
            try std.testing.expectEqual(fail.allocated_bytes, fail.freed_bytes);
            continue;
        };
        _ = checked;
        _ = hooks.notify(.{ .kind = .question, .message = "Pick one" }, scope);
        for (hooks.tasks.items) |task| task.done.waitUncancelable(io_mod.getIo());
        fail.fail_index = std.math.maxInt(usize);
        hooks.deinit();
        try std.testing.expectEqual(fail.allocated_bytes, fail.freed_bytes);
        if (!fail.has_induced_failure) {
            finished = true;
            break;
        }
    }
    try std.testing.expect(finished);
}

test "a cancel after every started hook answered does not change the run" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "ok.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"ok\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "c8");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    var cancel_flag: std.atomic.Value(bool) = .init(false);
    var found_answer: std.atomic.Value(bool) = .init(false);
    const Controller = struct {
        hooks: *Hooks,
        trace_path: []const u8,
        cancel: *std.atomic.Value(bool),
        found: *std.atomic.Value(bool),
        ready: *std.Io.Event,
        fn run(self: @This()) void {
            const io = io_mod.getIo();
            self.hooks.log_mutex.lockUncancelable(io);
            self.ready.set(io);
            var spent: usize = 0;
            while (spent < 5000) : (spent += 1) {
                const text = std.Io.Dir.cwd().readFileAlloc(io, self.trace_path, std.heap.page_allocator, .limited(1 << 20)) catch {
                    yieldTick();
                    continue;
                };
                defer std.heap.page_allocator.free(text);
                if (std.mem.find(u8, text, "event=answer ") != null) {
                    self.found.store(true, .release);
                    self.cancel.store(true, .seq_cst);
                    break;
                }
                yieldTick();
            }
            self.hooks.log_mutex.unlock(io);
        }
    };
    var ready: std.Io.Event = .unset;
    const controller = try std.Thread.spawn(.{}, Controller.run, .{Controller{
        .hooks = &hooks,
        .trace_path = capture.path,
        .cancel = &cancel_flag,
        .found = &found_answer,
        .ready = &ready,
    }});
    ready.waitUncancelable(io_mod.getIo());
    const result = hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .{ .flag = &cancel_flag });
    controller.join();
    try std.testing.expect(found_answer.load(.acquire));
    const outcome = try result;
    try std.testing.expect(outcome.deny == null and !outcome.allow);
    const lines = try capturedAgentLines(arena, &capture, "c8");
    var saw_answer = false;
    var saw_result = false;
    var saw_act = false;
    for (lines) |line| {
        if (std.mem.find(u8, line, "event=answer ") != null) saw_answer = true;
        if (std.mem.endsWith(u8, line, "event=result agent=c8 run=1 value=none")) saw_result = true;
        if (std.mem.endsWith(u8, line, "event=act agent=c8 run=1 do=ask")) saw_act = true;
        try std.testing.expect(std.mem.find(u8, line, "value=cancelled") == null);
    }
    try std.testing.expect(saw_answer and saw_result and saw_act);
}

test "a run with a hook that never got a slot ends cancelled with act none" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    var hooks_text: std.ArrayList(u8) = .empty;
    try hooks_text.appendSlice(arena, "{\"hooks\":{\"PreToolUse\":[");
    for (0..8) |index| {
        if (index > 0) try hooks_text.append(arena, ',');
        const marker = try std.Io.Dir.path.join(arena, &.{ world.root, try std.fmt.allocPrint(arena, "slot{d}.started", .{index}) });
        const body = try std.fmt.allocPrint(arena, "touch '{s}'; sleep 30", .{marker});
        const script = try world.script(arena, try std.fmt.allocPrint(arena, "slot{d}.sh", .{index}), dir, body);
        try hooks_text.appendSlice(arena, try std.fmt.allocPrint(arena, "{{\"id\":\"slot{d}\",\"tool\":\"hold\",\"command\":\"{s}\"}}", .{ index, script }));
    }
    try hooks_text.appendSlice(arena, ",{\"id\":\"wait\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}]}}");
    try world.writeOwn(hooks_text.items);
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "c9");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const Worker = struct {
        hooks: *Hooks,
        workspace: []const u8,
        agent: []const u8,
        tool: []const u8,
        cancel: *const std.atomic.Value(bool),
        error_seen: ?anyerror = null,
        fn run(self: *@This()) void {
            var local = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer local.deinit();
            _ = self.hooks.run(local.allocator(), .pre_tool_use, prePayload(self.tool, "{}"), .{
                .session_id = self.agent,
                .cwd = self.workspace,
                .agent = self.agent,
            }, .{ .flag = self.cancel }) catch |err| {
                self.error_seen = err;
            };
        }
    };
    var cancel_hold: std.atomic.Value(bool) = .init(false);
    var hold_worker: Worker = .{
        .hooks = &hooks,
        .workspace = world.workspace,
        .agent = "c1",
        .tool = "hold",
        .cancel = &cancel_hold,
    };
    const hold_thread = try std.Thread.spawn(.{}, Worker.run, .{&hold_worker});
    for (0..8) |index| {
        const marker = try std.Io.Dir.path.join(arena, &.{ world.root, try std.fmt.allocPrint(arena, "slot{d}.started", .{index}) });
        try waitForFile(marker, 5000);
    }
    var cancel_wait: std.atomic.Value(bool) = .init(false);
    var wait_worker: Worker = .{
        .hooks = &hooks,
        .workspace = world.workspace,
        .agent = "c2",
        .tool = "shell",
        .cancel = &cancel_wait,
    };
    const wait_thread = try std.Thread.spawn(.{}, Worker.run, .{&wait_worker});
    try waitForTraceContains(capture.path, "event=fire agent=c2", 2000);
    cancel_wait.store(true, .seq_cst);
    wait_thread.join();
    const err = wait_worker.error_seen orelse return error.TestUnexpectedResult;
    try std.testing.expect(err == error.Cancelled);
    const lines = try capturedAgentLines(arena, &capture, "c2");
    try std.testing.expectEqual(@as(usize, 4), lines.len);
    try std.testing.expect(std.mem.startsWith(u8, lines[0], "event=fire agent=c2 "));
    try std.testing.expect(std.mem.startsWith(u8, lines[1], "event=match agent=c2 "));
    try std.testing.expect(std.mem.endsWith(u8, lines[2], " value=cancelled"));
    try std.testing.expect(std.mem.endsWith(u8, lines[3], " do=none"));
    cancel_hold.store(true, .seq_cst);
    hold_thread.join();
    try std.testing.expect(hold_worker.error_seen != null and hold_worker.error_seen.? == error.Cancelled);
}

const LoaderFileState = enum { missing, ok, bad, old };
const LoaderTrustState = enum { missing, bad, untrusted, trusted };

fn setLoaderFile(alloc: Allocator, path: []const u8, state: LoaderFileState, hook_id: []const u8) !void {
    switch (state) {
        .missing => std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        },
        .ok => try writeFile(path, try std.fmt.allocPrint(alloc, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"{s}\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}}]}}}}", .{hook_id}), 0o600),
        .bad => try writeFile(path, "{not json", 0o600),
        .old => try writeFile(path, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"old\",\"command\":\"/usr/bin/true\"}]}]}}", 0o600),
    }
}

test "random own, project, and trust changes keep check equal to a fresh Hooks" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0x2026_1228_10);
    const random = prng.random();
    const trust_file = try folder_trust.path(arena, world.home);
    var kept = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer kept.deinit();
    for (0..120) |step| {
        switch (random.uintLessThan(u8, 3)) {
            0 => try setLoaderFile(arena, world.own_file, @fromBackingInt(@intCast(random.uintLessThan(u8, 4))), "own"),
            1 => try setLoaderFile(arena, world.project_file, @fromBackingInt(@intCast(random.uintLessThan(u8, 4))), "proj"),
            else => switch (@as(LoaderTrustState, @fromBackingInt(@intCast(random.uintLessThan(u8, 4))))) {
                .missing => std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), trust_file) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                },
                .bad => try writeFile(trust_file, "{not json", 0o600),
                .untrusted, .trusted => |state| {
                    var store: folder_trust.Store = .{};
                    defer store.deinit(alloc);
                    if (state == .trusted) _ = try store.trustFolder(alloc, world.workspace);
                    try folder_trust.save(alloc, trust_file, &store);
                },
            },
        }
        const session = try std.fmt.allocPrint(arena, "s{d}", .{step});
        const kept_check = try kept.check(arena, .{ .session_id = session, .cwd = world.workspace }, Cancel.none);
        var fresh = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
        defer fresh.deinit();
        const fresh_check = try fresh.check(arena, .{ .session_id = session, .cwd = world.workspace }, Cancel.none);
        if (kept_check.stop == null) {
            try std.testing.expect(fresh_check.stop == null);
        } else {
            try std.testing.expect(fresh_check.stop != null);
            try std.testing.expectEqualStrings(fresh_check.stop.?, kept_check.stop.?);
        }
        try std.testing.expectEqual(fresh_check.messages.len, kept_check.messages.len);
        for (fresh_check.messages, kept_check.messages) |want, got| try std.testing.expectEqualStrings(want, got);
        const kept_snap = kept.activeSnapshot(world.workspace) orelse return error.TestUnexpectedResult;
        const fresh_snap = fresh.activeSnapshot(world.workspace) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(fresh_snap.own.state, kept_snap.own.state);
        try std.testing.expectEqual(fresh_snap.project.state, kept_snap.project.state);
        try std.testing.expectEqual(fresh_snap.trust_failed, kept_snap.trust_failed);
        try std.testing.expectEqual(fresh_snap.entries.len, kept_snap.entries.len);
        for (fresh_snap.entries, kept_snap.entries) |want, got| {
            try std.testing.expectEqualStrings(want.hook.id, got.hook.id);
            try std.testing.expectEqual(want.source, got.source);
            try std.testing.expectEqual(want.trust_state, got.trust_state);
        }
    }
}

test "failing allocator at every index over init, check, run, notify, and deinit" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    try world.writeOwn("{\"hooks\":{\"PreToolUse\":[{\"id\":\"pre\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}],\"Notification\":[{\"id\":\"note\",\"command\":\"/usr/bin/true\"}]}}");
    const scope = makeScope(&world, "sweep");

    var own_probe = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1_000_000 });
    const own_total = blk: {
        var h = try Hooks.init(own_probe.allocator(), .{ .enabled = true, .home = world.home });
        defer h.deinit();
        var check_arena = std.heap.ArenaAllocator.init(alloc);
        defer check_arena.deinit();
        _ = try h.check(check_arena.allocator(), scope, Cancel.none);
        var run_arena = std.heap.ArenaAllocator.init(alloc);
        defer run_arena.deinit();
        _ = try h.run(run_arena.allocator(), .pre_tool_use, prePayload("shell", "{}"), scope, .none);
        _ = h.notify(.{ .kind = .question, .message = "Pick one" }, scope);
        for (h.tasks.items) |task| task.done.waitUncancelable(io_mod.getIo());
        break :blk own_probe.alloc_index + 8;
    };
    var index: usize = 0;
    while (index < own_total) : (index += 1) {
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        if (Hooks.init(fail.allocator(), .{ .enabled = true, .home = world.home })) |initial| {
            var h = initial;
            var check_arena = std.heap.ArenaAllocator.init(alloc);
            defer check_arena.deinit();
            var checked = true;
            if (h.check(check_arena.allocator(), scope, Cancel.none)) |result| {
                try std.testing.expect(result.stop == null);
                try std.testing.expect(result.messages.len > 0);
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory);
                checked = false;
            }
            if (!checked) {
                fail.fail_index = std.math.maxInt(usize);
                var again_arena = std.heap.ArenaAllocator.init(alloc);
                defer again_arena.deinit();
                const again = try h.check(again_arena.allocator(), scope, Cancel.none);
                try std.testing.expect(again.stop == null);
                try std.testing.expect(again.messages.len > 0);
            } else {
                var run_arena = std.heap.ArenaAllocator.init(alloc);
                defer run_arena.deinit();
                _ = h.run(run_arena.allocator(), .pre_tool_use, prePayload("shell", "{}"), scope, .none) catch |err| {
                    try std.testing.expect(err == error.OutOfMemory);
                };
                _ = h.notify(.{ .kind = .question, .message = "Pick one" }, scope);
            }
            for (h.tasks.items) |task| task.done.waitUncancelable(io_mod.getIo());
            fail.fail_index = std.math.maxInt(usize);
            h.deinit();
            try std.testing.expectEqual(fail.allocated_bytes, fail.freed_bytes);
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory);
            try std.testing.expectEqual(fail.allocated_bytes, fail.freed_bytes);
        }
    }

    var caller_probe = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1_000_000 });
    const caller_total = blk: {
        var h = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
        defer h.deinit();
        {
            var check_arena = std.heap.ArenaAllocator.init(caller_probe.allocator());
            defer check_arena.deinit();
            _ = try h.check(check_arena.allocator(), scope, Cancel.none);
        }
        {
            var run_arena = std.heap.ArenaAllocator.init(caller_probe.allocator());
            defer run_arena.deinit();
            _ = try h.run(run_arena.allocator(), .pre_tool_use, prePayload("shell", "{}"), scope, .none);
        }
        callNotifier(&h, scope);
        for (h.tasks.items) |task| task.done.waitUncancelable(io_mod.getIo());
        break :blk caller_probe.alloc_index + 8;
    };
    index = 0;
    while (index < caller_total) : (index += 1) {
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        var h = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
        var checked = true;
        {
            var check_arena = std.heap.ArenaAllocator.init(fail.allocator());
            defer check_arena.deinit();
            if (h.check(check_arena.allocator(), scope, Cancel.none)) |result| {
                try std.testing.expect(result.stop == null);
                try std.testing.expect(result.messages.len > 0);
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory);
                checked = false;
            }
        }
        if (!checked) {
            var again_arena = std.heap.ArenaAllocator.init(alloc);
            defer again_arena.deinit();
            const again = try h.check(again_arena.allocator(), scope, Cancel.none);
            try std.testing.expect(again.stop == null);
            try std.testing.expect(again.messages.len > 0);
        } else {
            var run_arena = std.heap.ArenaAllocator.init(fail.allocator());
            defer run_arena.deinit();
            _ = h.run(run_arena.allocator(), .pre_tool_use, prePayload("shell", "{}"), scope, .none) catch |err| {
                try std.testing.expect(err == error.OutOfMemory);
            };
            callNotifier(&h, scope);
        }
        for (h.tasks.items) |task| task.done.waitUncancelable(io_mod.getIo());
        h.deinit();
    }
}

fn callNotifier(hooks: *Hooks, scope: Scope) void {
    _ = hooks.notify(.{ .kind = .question, .message = "Pick one" }, scope);
}

test "every hook text field in an outcome is terminal safe once" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try ownDir(arena, &world);
    const deny_esc = try world.script(arena, "deny_esc.sh", dir, "printf '%s' '{\"decision\":\"deny\",\"reason\":\"\\u001b[31mRED\\u001b[0m\"}'");
    const broken_cause = try world.script(arena, "broken_cause.sh", dir, "printf '%s' '{\"\\u001b\":1}'");
    const broken_stderr = try world.script(arena, "broken_stderr.sh", dir, "printf '\\377\\376' >&2; exit 2");
    const ctx_esc = try world.script(arena, "ctx_esc.sh", dir, "printf '%s' '{\"additional_context\":\"c\\u001b[31mRED\"}'");
    const stop_esc = try world.script(arena, "stop_esc.sh", dir, "printf '%s' '{\"decision\":\"continue\",\"reason\":\"s\\u001b[31m\"}'");
    const normal_ctx = try world.script(arena, "normal_ctx.sh", dir, "printf '%s' '{\"additional_context\":\"ok\\t tab\\n 日本語 🧑‍💻\"}'");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"deny-esc\",\"tool\":\"shell\",\"command\":\"{s}\"}},{{\"id\":\"broken-stderr\",\"tool\":\"stderr\",\"command\":\"{s}\"}},{{\"id\":\"broken-cause\",\"tool\":\"cause\",\"command\":\"{s}\"}}]," ++
        "\"SessionStart\":[{{\"id\":\"ctx-esc\",\"command\":\"{s}\"}}],\"Stop\":[{{\"id\":\"stop-esc\",\"command\":\"{s}\"}}],\"UserPromptSubmit\":[{{\"id\":\"normal-ctx\",\"command\":\"{s}\"}}]}}}}", .{ deny_esc, broken_stderr, broken_cause, ctx_esc, stop_esc, normal_ctx }));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "safe");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);

    const deny = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    const reason = switch (deny.deny orelse return error.TestUnexpectedResult) {
        .denied => |value| value.reason,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("\\x1b[31mRED\\x1b[0m", reason);

    const bad = try hooks.run(arena, .pre_tool_use, prePayload("stderr", "{}"), scope, .none);
    const stderr_line = switch (bad.deny orelse return error.TestUnexpectedResult) {
        .broken => |value| switch (value.cause) {
            .exit_code => |exit| exit.stderr_first_line,
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("\\xff\\xfe", stderr_line);

    const unknown = try hooks.run(arena, .pre_tool_use, prePayload("cause", "{}"), scope, .none);
    const unknown_key = switch (unknown.deny orelse return error.TestUnexpectedResult) {
        .broken => |value| switch (value.cause) {
            .unknown_key => |key| key,
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("\\x1b", unknown_key);

    const session = try hooks.run(arena, .session_start, {}, scope, .none);
    try std.testing.expectEqualStrings("c\\x1b[31mRED", session.context.?);
    const stop = try hooks.run(arena, .stop, .{ .continuation_active = false }, scope, .none);
    try std.testing.expectEqualStrings("s\\x1b[31m", stop.continue_reason.?);
    const normal = try hooks.run(arena, .user_prompt_submit, .{ .prompt = "hi" }, scope, .none);
    try std.testing.expectEqualStrings("ok\t tab\n 日本語 🧑‍💻", normal.context.?);
}

test "link and trailing slash use the same project trust and link retarget reloads" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const marker = try std.Io.Dir.path.join(arena, &.{ world.root, "ran" });
    const stdin_file = try std.Io.Dir.path.join(arena, &.{ world.root, "stdin.json" });
    const script = try world.script(arena, "guard.sh", try std.Io.Dir.path.join(arena, &.{ world.workspace, ".fx" }), try std.fmt.allocPrint(arena, "cat > '{s}'; printf ran > '{s}'; printf '%s' '{{\"decision\":\"allow\"}}'", .{ stdin_file, marker }));
    try world.writeProject(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var setup = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    _ = try setup.check(arena, makeScope(&world, "setup"), Cancel.none);
    try approveAll(&setup, &world, alloc);
    setup.deinit();

    const slash = try std.fmt.allocPrint(arena, "{s}/", .{world.workspace});
    const link = try std.Io.Dir.path.join(arena, &.{ world.root, "ws-link" });
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var run_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer run_arena_state.deinit();
    const run_arena = run_arena_state.allocator();
    for ([_][]const u8{ slash, link }) |cwd| {
        if (std.mem.eql(u8, cwd, link)) {
            try std.Io.Dir.cwd().symLink(io_mod.getIo(), world.workspace, link, .{ .is_directory = true });
        }
        if (std.Io.Dir.cwd().access(io_mod.getIo(), marker, .{})) |_| try std.Io.Dir.cwd().deleteFile(io_mod.getIo(), marker) else |_| {}
        const out = try hooks.run(run_arena, .pre_tool_use, prePayload("shell", "{}"), .{ .session_id = "s1", .cwd = cwd, .agent = "s1" }, .none);
        try std.testing.expect(out.allow);
        try std.Io.Dir.cwd().access(io_mod.getIo(), marker, .{});
        const input = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), stdin_file, run_arena, .limited(1 << 20));
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, run_arena, input, .{})).object;
        try std.testing.expectEqualStrings(cwd, root.get("cwd").?.string);
    }

    const other = try std.Io.Dir.path.join(arena, &.{ world.root, "workspace2" });
    const other_fx = try std.Io.Dir.path.join(arena, &.{ other, ".fx" });
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), other_fx);
    try writeFile(try std.Io.Dir.path.join(arena, &.{ other, ".fx", "hooks.json" }), "{not json", 0o600);
    const trust_file = try folder_trust.path(arena, world.home);
    var store = try folder_trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    _ = try store.trustFolder(alloc, other);
    try folder_trust.save(alloc, trust_file, &store);
    plan_retarget: {
        try std.Io.Dir.cwd().deleteFile(io_mod.getIo(), link);
        try std.Io.Dir.cwd().symLink(io_mod.getIo(), other, link, .{ .is_directory = true });
        const checked = try hooks.check(arena, .{ .session_id = "s2", .cwd = link, .agent = "s2" }, Cancel.none);
        try std.testing.expect(checked.stop != null);
        break :plan_retarget;
    }

    const missing = try std.Io.Dir.path.join(arena, &.{ world.root, "does-not-exist", "folder/" });
    const missing_check = try hooks.check(arena, .{ .session_id = "s3", .cwd = missing, .agent = "s3" }, Cancel.none);
    try std.testing.expect(missing_check.stop == null);
    const missing_snap = hooks.activeSnapshot(missing) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(missing, missing_snap.workspace_root);
}

test "tool input masks secrets in keys and falls back on a masked key collision" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const capture_file = try std.Io.Dir.path.join(arena, &.{ world.root, "stdin.json" });
    const script = try world.script(arena, "capture.sh", try ownDir(arena, &world), try std.fmt.allocPrint(arena, "cat > '{s}'", .{capture_file}));
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"cap\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "mask");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const secret = "sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCD";
    const key_input = try std.fmt.allocPrint(arena, "{{\"{s}\":\"value\",\"nested\":{{\"API_KEY\":\"{s}\"}},\"command\":\"{s}\"}}", .{ secret, secret, secret });
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", key_input), scope, .none);
    var input = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), capture_file, arena, .limited(1 << 20));
    var root = (try std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{})).object;
    try std.testing.expectEqualStrings(scope.cwd, root.get("cwd").?.string);
    try std.testing.expectEqualStrings(scope.session_id, root.get("session_id").?.string);
    const tool_input = root.get("tool_input").?.object;
    try std.testing.expect(tool_input.get(secret) == null);
    try std.testing.expect(tool_input.get("[redacted]") != null);
    const nested = tool_input.get("nested").?.object;
    try std.testing.expectEqualStrings("[redacted]", nested.get("API_KEY").?.string);
    try std.testing.expectEqualStrings("[redacted]", tool_input.get("command").?.string);

    const token_a = "sk-proj-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const token_b = "sk-proj-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const collision = try std.fmt.allocPrint(arena, "{{\"{s}\":\"1\",\"{s}\":\"2\"}}", .{ token_a, token_b });
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", collision), scope, .none);
    input = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), capture_file, arena, .limited(1 << 20));
    root = (try std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{})).object;
    const masked_input = switch (root.get("tool_input") orelse return error.TestUnexpectedResult) {
        .string => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.find(u8, masked_input, token_a) == null);
    try std.testing.expect(std.mem.find(u8, masked_input, token_b) == null);
    try std.testing.expect(std.mem.find(u8, masked_input, "[redacted]") != null);
}

test "hook environment removes fx identity variables and sets AI_AGENT and PATH" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("AI_AGENT", "outer");
    try env.put("FX_SOCKET", "/tmp/outer-socket");
    try env.put("FX_TOKEN", "outer-token");
    try env.put("FX_MCP_CALL_SOCKET", "/tmp/outer-mcp-socket");
    try env.put("FX_MCP_CALL_TOKEN", "outer-mcp-token");
    const previous = io_mod.environMap();
    io_mod.setEnvironMap(&env);
    defer if (previous) |saved| io_mod.setEnvironMap(saved) else io_mod.resetEnvironForTest();

    var built = try buildEnvironment(arena);
    defer built.deinit();
    try std.testing.expect(built.get("FX_SOCKET") == null);
    try std.testing.expect(built.get("FX_TOKEN") == null);
    try std.testing.expect(built.get("FX_MCP_CALL_SOCKET") == null);
    try std.testing.expect(built.get("FX_MCP_CALL_TOKEN") == null);
    try std.testing.expectEqualStrings("fx", built.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin:/bin", built.get("PATH").?);
}

test "B01 broken hook message keeps both lines" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const broken = try world.script(arena, "broken.sh", try ownDir(arena, &world), "exit 1");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"no-rm\",\"tool\":\"shell\",\"command\":\"{s}\"}}]}}}}", .{broken}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    const scope = makeScope(&world, "b01");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    const outcome = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    try std.testing.expect(outcome.deny != null);
    try std.testing.expectEqual(@as(usize, 1), outcome.messages.len);
    try std.testing.expectEqualStrings(
        "Hook no-rm broke, so fx blocked shell: it exited with code 1.\nTo continue without it, run: fx hook disable no-rm",
        outcome.messages[0],
    );
}

test "S08 no hook fits: match -, act ask, no result" {
    const alloc = std.testing.allocator;
    var world = try TestWorld.init(alloc);
    defer world.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try world.script(arena, "other.sh", try ownDir(arena, &world), "exit 0");
    try world.writeOwn(try std.fmt.allocPrint(arena, "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"other\",\"tool\":\"read_file\",\"command\":\"{s}\"}}]}}}}", .{script}));
    var hooks = try Hooks.init(alloc, .{ .enabled = true, .home = world.home });
    defer hooks.deinit();
    var capture = try steps.Capture.start(alloc);
    defer capture.stop(alloc);
    const scope = makeScope(&world, "s8");
    _ = try hooks.check(arena, scope, Cancel.none);
    try approveAll(&hooks, &world, alloc);
    _ = try hooks.run(arena, .pre_tool_use, prePayload("shell", "{}"), scope, .none);
    const lines = try capturedAgentLines(arena, &capture, "s8");
    try expectLines(lines, &.{
        "event=load agent=s8 file=own state=ok loop=no",
        "event=load agent=s8 file=project state=missing loop=no",
        "event=fire agent=s8 run=1 on=PreToolUse call=call_1",
        "event=match agent=s8 run=1 hooks=-",
        "event=act agent=s8 run=1 do=ask",
    });
}

test "maskToolInput sends deeply nested JSON as a masked string" {
    const alloc = std.testing.allocator;
    for ([_]usize{ 300, 10_000, 500_000 }) |depth| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = try arena.alloc(u8, depth * 2);
        @memset(text[0..depth], '[');
        @memset(text[depth..], ']');
        const masked = try maskToolInput(arena, text);
        try std.testing.expect(masked.len > text.len);
        try std.testing.expectEqual(@as(u8, '"'), masked[0]);
        try std.testing.expectEqual(@as(u8, '"'), masked[masked.len - 1]);
    }
}
