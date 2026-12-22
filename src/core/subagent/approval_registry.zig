const std = @import("std");
const cond_wait = @import("../shared/cond_wait.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const permission_request = @import("../permissions/permission_request.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");

const Allocator = std.mem.Allocator;
pub const max_pending: usize = 64;

pub const Error = error{
    OutOfMemory,
    CapacityExceeded,
    CommitFailed,
    RegistryClosed,
    RequestConflict,
    RequestNotFound,
    StaleRequest,
    WrongChild,
};

const ResolveResult = enum { accepted, rejected };

pub const WorkerRoute = struct {
    context: *anyopaque,
    submit_fn: *const fn (
        *anyopaque,
        u64,
        permission_request.OwnedPermissionResponse,
        ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult,
    cancel_fn: *const fn (*anyopaque) void,
    pin_fn: *const fn (*anyopaque) bool,
    release_fn: *const fn (*anyopaque) void,

    fn eql(self: WorkerRoute, other: WorkerRoute) bool {
        return self.context == other.context and
            self.submit_fn == other.submit_fn and
            self.cancel_fn == other.cancel_fn and
            self.pin_fn == other.pin_fn and
            self.release_fn == other.release_fn;
    }

    fn submit(
        self: WorkerRoute,
        request_id: u64,
        response: permission_request.OwnedPermissionResponse,
        commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        return self.submit_fn(self.context, request_id, response, commit);
    }

    fn cancel(self: WorkerRoute) void {
        self.cancel_fn(self.context);
    }

    fn pin(self: WorkerRoute) bool {
        return self.pin_fn(self.context);
    }

    fn release(self: WorkerRoute) void {
        self.release_fn(self.context);
    }
};

/// Bounds the lifetime of a stack- or struct-owned `WorkerRoute` handed to the
/// registry. `pin` runs lock-free under the registry mutex before the mutex is
/// unlocked, so `closeAndWait` (called after withdrawing any matching binding)
/// blocks until every in-flight `submit` or `cancel` finishes and releases.
pub const WorkerGate = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    worker: *worker_runtime.WorkerRuntime,
    closed: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(usize) = .init(0),

    pub fn init(worker: *worker_runtime.WorkerRuntime) WorkerGate {
        return .{ .worker = worker };
    }

    pub fn workerRoute(self: *WorkerGate) WorkerRoute {
        return .{
            .context = self,
            .submit_fn = submit,
            .cancel_fn = cancel,
            .pin_fn = pin,
            .release_fn = release,
        };
    }

    /// Rejects future pins and waits for every active pinned caller to finish.
    /// Call only after removing every binding pointing at this gate from the registry.
    pub fn closeAndWait(self: *WorkerGate) void {
        const io = io_mod.getIo();
        self.closed.store(true, .seq_cst);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.refs.load(.seq_cst) > 0) {
            self.changed.waitUncancelable(io, &self.mutex);
        }
    }

    fn pin(raw: *anyopaque) bool {
        const self: *WorkerGate = @ptrCast(@alignCast(raw));
        if (self.closed.load(.seq_cst)) return false;
        _ = self.refs.fetchAdd(1, .seq_cst);
        return true;
    }

    fn release(raw: *anyopaque) void {
        const self: *WorkerGate = @ptrCast(@alignCast(raw));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const prev = self.refs.fetchSub(1, .seq_cst);
        std.debug.assert(prev > 0);
        if (prev == 1) self.changed.broadcast(io);
        self.mutex.unlock(io);
    }

    fn submit(
        raw: *anyopaque,
        request_id: u64,
        response: permission_request.OwnedPermissionResponse,
        commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        const self: *WorkerGate = @ptrCast(@alignCast(raw));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed.load(.seq_cst)) {
            var owned = response;
            owned.deinit();
            return .no_pending;
        }
        return self.worker.submitPermissionResponseAfterCommit(request_id, response, commit);
    }

    fn cancel(raw: *anyopaque) void {
        const self: *WorkerGate = @ptrCast(@alignCast(raw));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed.load(.seq_cst)) return;
        _ = self.worker.cancelApprovalWait(.not_kept);
    }
};

const Binding = struct {
    request_id: []u8,
    child_id: []u8,
    root_id: []u8,
    work_id: []u8,
    request: permission_request.OwnedPermissionRequest,
    /// The exact call the subagent's approval is for, owned like the request.
    call: types.ToolCall,
    /// Whether the request's note to its parent was posted (`markNoted`).
    noted: bool = false,
    worker: WorkerRoute,
    worker_request_id: u64,

    fn deinit(self: *Binding, alloc: Allocator) void {
        alloc.free(self.request_id);
        alloc.free(self.child_id);
        alloc.free(self.root_id);
        alloc.free(self.work_id);
        self.request.deinit(alloc);
        freeCall(alloc, &self.call);
        self.* = undefined;
    }
};

const PendingRequest = struct {
    request_id: []u8,
    child_id: []u8,
    request: permission_request.OwnedPermissionRequest,
    /// The exact call the request waits on, owned by the caller with it.
    call: types.ToolCall,

    pub fn deinit(self: *PendingRequest, alloc: Allocator) void {
        alloc.free(self.request_id);
        alloc.free(self.child_id);
        self.request.deinit(alloc);
        freeCall(alloc, &self.call);
        self.* = undefined;
    }
};

/// The exact call, with its strings owned by `alloc` and the fields that
/// borrow from the turn cleared: only the call itself outlives it. A toolbox
/// open or search keeps what it stands for (`ToolCall.toolbox_lookup`), so the
/// parent's answer decides it by the rules for the tool it replaced.
fn dupeCall(alloc: Allocator, call: types.ToolCall) Allocator.Error!types.ToolCall {
    const id = try alloc.dupe(u8, call.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(name);
    const arguments_json = try alloc.dupe(u8, call.arguments_json);
    errdefer alloc.free(arguments_json);
    const toolbox_lookup = if (call.toolbox_lookup) |lookup| try dupeLookup(alloc, lookup) else null;
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = call.argument_integrity,
        .argument_diagnostic = call.argument_diagnostic,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
        .toolbox_lookup = toolbox_lookup,
    };
}

fn dupeLookup(alloc: Allocator, lookup: types.ToolboxLookup) Allocator.Error!types.ToolboxLookup {
    const permission = try alloc.dupe(u8, lookup.permission);
    errdefer alloc.free(permission);
    return .{ .permission = permission, .target = try alloc.dupe(u8, lookup.target) };
}

fn freeCall(alloc: Allocator, call: *types.ToolCall) void {
    alloc.free(call.id);
    alloc.free(call.name);
    alloc.free(call.arguments_json);
    if (call.toolbox_lookup) |lookup| {
        alloc.free(lookup.permission);
        alloc.free(lookup.target);
    }
    call.* = undefined;
}

pub const Registry = struct {
    alloc: Allocator,
    mutex: std.Io.Mutex = .init,
    bindings: std.ArrayList(Binding) = .empty,
    /// Counts each change of the pending requests, under `mutex`.
    pending_revision: u64 = 0,
    /// Signaled under `mutex` with each move of `pending_revision`.
    pending_changed: std.Io.Condition = .init,
    closed: bool = false,

    pub fn pendingRevision(self: *Registry) u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.pending_revision;
    }

    /// Waits until the pending requests change after `seen`, a
    /// `pendingRevision` read before the caller looked at them, or until
    /// `timeout` passes. A duration counts from this call, not from each
    /// wake.
    pub fn waitForPendingChange(self: *Registry, seen: u64, timeout: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        const io = io_mod.getIo();
        const deadline = timeout.toDeadline(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const Changed = struct {
            registry: *const Registry,
            seen: u64,
            pub fn done(changed: @This()) bool {
                return changed.registry.pending_revision != changed.seen;
            }
        };
        if (!try cond_wait.waitUntil(io, &self.pending_changed, &self.mutex, deadline, Changed{ .registry = self, .seen = seen })) return error.Timeout;
    }

    fn notePendingChangeLocked(self: *Registry) void {
        self.pending_revision +|= 1;
        self.pending_changed.broadcast(io_mod.getIo());
    }

    pub fn firstPendingRequest(
        self: *Registry,
        alloc: Allocator,
        root_id: []const u8,
    ) Error!?PendingRequest {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return error.RegistryClosed;
        for (self.bindings.items) |*binding| {
            if (!std.mem.eql(u8, binding.root_id, root_id)) continue;
            return try dupePendingRequestLocked(alloc, binding);
        }
        return null;
    }

    /// Snapshots the request ids of every currently noted request waiting on
    /// `root_id`, so a caller can ask only approvals left unanswered by the
    /// ended turn without stealing newly posted requests (`AskClient`).
    pub fn notedRequestIds(
        self: *Registry,
        alloc: Allocator,
        root_id: []const u8,
    ) Error![][]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return error.RegistryClosed;
        var ids: std.ArrayList([]u8) = .empty;
        errdefer {
            for (ids.items) |id| alloc.free(id);
            ids.deinit(alloc);
        }
        for (self.bindings.items) |*binding| {
            if (!binding.noted) continue;
            if (!std.mem.eql(u8, binding.root_id, root_id)) continue;
            try ids.append(alloc, try alloc.dupe(u8, binding.request_id));
        }
        return try ids.toOwnedSlice(alloc);
    }

    /// Returns a copy of the noted request `request_id` if it is still waiting
    /// on `root_id`. The caller frees it.
    pub fn pendingNotedById(
        self: *Registry,
        alloc: Allocator,
        root_id: []const u8,
        request_id: []const u8,
    ) Error!?PendingRequest {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return error.RegistryClosed;
        const index = self.find(request_id) orelse return null;
        const binding = &self.bindings.items[index];
        if (!binding.noted or !std.mem.eql(u8, binding.root_id, root_id)) return null;
        return try dupePendingRequestLocked(alloc, binding);
    }

    /// The first request waiting on `child_id`, as `firstPendingRequest`
    /// takes a caller's first by `root_id`. The caller frees it.
    pub fn firstPendingForChild(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
    ) Error!?PendingRequest {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return error.RegistryClosed;
        for (self.bindings.items) |*binding| {
            if (!std.mem.eql(u8, binding.child_id, child_id)) continue;
            return try dupePendingRequestLocked(alloc, binding);
        }
        return null;
    }

    fn dupePendingRequestLocked(alloc: Allocator, binding: *const Binding) Error!PendingRequest {
        const request_id = try alloc.dupe(u8, binding.request_id);
        errdefer alloc.free(request_id);
        const child_id = try alloc.dupe(u8, binding.child_id);
        errdefer alloc.free(child_id);
        const request = permission_request.OwnedPermissionRequest.dupe(
            alloc,
            binding.request.view(),
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommitFailed,
        };
        errdefer {
            var owned = request;
            owned.deinit(alloc);
        }
        var call = try dupeCall(alloc, binding.call);
        errdefer freeCall(alloc, &call);
        return .{
            .request_id = request_id,
            .child_id = child_id,
            .request = request,
            .call = call,
        };
    }

    pub fn registerTool(
        self: *Registry,
        stable_request_id: []const u8,
        child_id: []const u8,
        root_id: []const u8,
        work_id: []const u8,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        _: []const types.PermissionGrant,
        worker: WorkerRoute,
        _: i64,
    ) Error!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return error.RegistryClosed;
        if (self.find(stable_request_id)) |index| {
            const existing = self.bindings.items[index];
            if (!std.mem.eql(u8, existing.child_id, child_id) or
                !std.mem.eql(u8, existing.work_id, work_id) or
                !existing.worker.eql(worker) or
                existing.worker_request_id != request.id)
            {
                return error.RequestConflict;
            }
            return;
        }
        if (self.bindings.items.len >= max_pending) return error.CapacityExceeded;
        var projected = request;
        projected.origin = .{ .subagent = child_id };
        const owned_request = permission_request.OwnedPermissionRequest.dupe(
            self.alloc,
            projected,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommitFailed,
        };
        errdefer {
            var value = owned_request;
            value.deinit(self.alloc);
        }
        const owned_request_id = try self.alloc.dupe(u8, stable_request_id);
        errdefer self.alloc.free(owned_request_id);
        const owned_child_id = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child_id);
        const owned_root_id = try self.alloc.dupe(u8, root_id);
        errdefer self.alloc.free(owned_root_id);
        const owned_work_id = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(owned_work_id);
        const owned_call = try dupeCall(self.alloc, call);
        errdefer {
            var value = owned_call;
            freeCall(self.alloc, &value);
        }
        try self.bindings.append(self.alloc, .{
            .request_id = owned_request_id,
            .child_id = owned_child_id,
            .root_id = owned_root_id,
            .work_id = owned_work_id,
            .request = owned_request,
            .call = owned_call,
            .worker = worker,
            .worker_request_id = request.id,
        });
        self.notePendingChangeLocked();
    }

    pub fn resolve(
        self: *Registry,
        request_id: []const u8,
        child_id: []const u8,
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        now_ms: i64,
    ) Error!ResolveResult {
        return self.resolveWithReason(request_id, child_id, decision, feedback, null, now_ms);
    }

    /// Resolves `request_id` for `child_id` with an optional explicit
    /// `denial_reason` when `decision == .deny` (for example `.parent_denied`).
    pub fn resolveWithReason(
        self: *Registry,
        request_id: []const u8,
        child_id: []const u8,
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        denial_reason: ?types.ToolPermissionDenialReason,
        _: i64,
    ) Error!ResolveResult {
        const owned_feedback = if (feedback) |value|
            try self.alloc.dupe(u8, value)
        else
            null;
        var feedback_owned = owned_feedback != null;
        errdefer if (feedback_owned) self.alloc.free(owned_feedback.?);

        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.closed) {
            self.mutex.unlock(io_mod.getIo());
            return error.RegistryClosed;
        }
        const index = self.find(request_id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return error.RequestNotFound;
        };
        const binding = &self.bindings.items[index];
        if (!std.mem.eql(u8, binding.child_id, child_id)) {
            self.mutex.unlock(io_mod.getIo());
            return error.WrongChild;
        }
        return self.resolveIndexLocked(index, decision, owned_feedback, &feedback_owned, denial_reason);
    }

    /// Removes binding `index` and submits `decision` to its worker. The
    /// registry mutex is held on entry and released here, before the worker is
    /// called, so an answer never waits on a worker holding this lock.
    fn resolveIndexLocked(
        self: *Registry,
        index: usize,
        decision: types.ToolPermissionDecision,
        owned_feedback: ?[]u8,
        feedback_owned: *bool,
        denial_reason: ?types.ToolPermissionDenialReason,
    ) Error!ResolveResult {
        const binding = &self.bindings.items[index];
        if (!binding.worker.pin()) {
            var removed = self.bindings.orderedRemove(index);
            self.notePendingChangeLocked();
            self.mutex.unlock(io_mod.getIo());
            defer removed.deinit(self.alloc);
            if (feedback_owned.*) {
                self.alloc.free(owned_feedback.?);
                feedback_owned.* = false;
            }
            return .rejected;
        }
        var removed = self.bindings.orderedRemove(index);
        self.notePendingChangeLocked();
        self.mutex.unlock(io_mod.getIo());
        defer removed.deinit(self.alloc);
        defer removed.worker.release();

        const submission = removed.worker.submit(
            removed.worker_request_id,
            permission_request.OwnedPermissionResponse.initWithReason(
                self.alloc,
                decision,
                owned_feedback,
                denial_reason,
            ),
            .{ .context = self, .commit_fn = commitNoop },
        ) catch |err| {
            feedback_owned.* = false;
            removed.worker.cancel();
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.PermissionCapacityExceeded => error.CapacityExceeded,
                error.PermissionCommitFailed => error.CommitFailed,
            };
        };
        feedback_owned.* = false;
        if (submission != .accepted) return .rejected;
        return .accepted;
    }

    /// Marks the request's note as posted: only a noted request may be
    /// refused by fx ask's fallback (`tests/tla/subagent/ParentApproval.tla`
    /// `Note`). A missing id does nothing, since a note can outlive its
    /// request.
    pub fn markNoted(self: *Registry, request_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const index = self.find(request_id) orelse return;
        self.bindings.items[index].noted = true;
    }

    /// Drops the request without answering its worker. The caller is the
    /// request's own observer, whose error path clears the worker's pending
    /// request before it waits, so nothing there is left waiting.
    pub fn withdraw(self: *Registry, request_id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const index = self.find(request_id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return;
        };
        var removed = self.bindings.orderedRemove(index);
        self.notePendingChangeLocked();
        self.mutex.unlock(io_mod.getIo());
        removed.deinit(self.alloc);
    }

    /// Whether `child_id`'s worker request `worker_request_id` still waits
    /// here with its note posted: its parent was told and has not answered.
    pub fn waitsNoted(self: *Registry, child_id: []const u8, worker_request_id: u64) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.bindings.items) |binding| {
            if (binding.worker_request_id != worker_request_id or !std.mem.eql(u8, binding.child_id, child_id)) continue;
            return binding.noted;
        }
        return false;
    }

    /// Whether this root has at least one request waiting and every one of
    /// its requests has had its note posted. False for a request still being
    /// noted, so the fallback never counts one main was not told of.
    pub fn allPendingNoted(self: *Registry, root_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var found = false;
        for (self.bindings.items) |binding| {
            if (!std.mem.eql(u8, binding.root_id, root_id)) continue;
            if (!binding.noted) return false;
            found = true;
        }
        return found;
    }

    /// Whether `child_id` currently has an approval request waiting in this registry.
    pub fn hasPendingForChild(self: *Registry, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.bindings.items) |binding| {
            if (std.mem.eql(u8, binding.child_id, child_id)) return true;
        }
        return false;
    }

    /// Distinct child ids that currently have a waiting approval request.
    /// Caller owns the returned slice and each id string.
    pub fn pendingChildIds(self: *Registry, alloc: Allocator) Allocator.Error![][]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var ids: std.ArrayList([]u8) = .empty;
        errdefer {
            for (ids.items) |id| alloc.free(id);
            ids.deinit(alloc);
        }
        for (self.bindings.items) |binding| {
            const seen = for (ids.items) |id| {
                if (std.mem.eql(u8, id, binding.child_id)) break true;
            } else false;
            if (seen) continue;
            const owned = try alloc.dupe(u8, binding.child_id);
            errdefer alloc.free(owned);
            try ids.append(alloc, owned);
        }
        return ids.toOwnedSlice(alloc);
    }

    /// What `refuseNoted` dropped: the requests whose worker took the refusal,
    /// and those no longer waiting, whose worker was gone or already had its
    /// answer (RULES.md R3.8: the trace must not undercount what was dropped).
    pub const RefusedCounts = struct { accepted: usize = 0, gone: usize = 0 };

    /// Refuses every noted request of `root_id`, as `resolve` refuses one.
    /// Only noted requests are touched: one whose note never went out is not
    /// main's to refuse.
    pub fn refuseNoted(self: *Registry, root_id: []const u8, feedback: []const u8) RefusedCounts {
        var counts: RefusedCounts = .{};
        while (true) {
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.closed) {
                self.mutex.unlock(io_mod.getIo());
                break;
            }
            const index = self.firstNotedIndexLocked(root_id) orelse {
                self.mutex.unlock(io_mod.getIo());
                break;
            };
            const remaining = self.bindings.items.len;
            const owned_feedback = self.alloc.dupe(u8, feedback) catch |err| {
                self.mutex.unlock(io_mod.getIo());
                // R3.8: say what was left unrefused and why, never the request's text.
                debug_trace.logf("subagent", "approval refusals stopped root={s} refused={d} gone={d} left={d} err={s}", .{ root_id, counts.accepted, counts.gone, remaining, @errorName(err) });
                break;
            };
            var feedback_owned = true;
            const outcome = self.resolveIndexLocked(index, .deny, owned_feedback, &feedback_owned, .parent_unanswered) catch |err| {
                // R3.8: the refusal stopped after `counts`; name the rest.
                debug_trace.logf("subagent", "approval refusals stopped root={s} refused={d} gone={d} err={s}", .{ root_id, counts.accepted, counts.gone, @errorName(err) });
                break;
            };
            switch (outcome) {
                .accepted => counts.accepted += 1,
                .rejected => counts.gone += 1,
            }
        }
        return counts;
    }

    /// Refuses every pending request of `child_id` with `feedback`: what a stop
    /// or a close of that subagent does once it has cancelled the turn, so
    /// nothing runs and the call is saved as cancelled
    /// (`tests/tla/subagent/ParentApproval.tla` StopEnd).
    /// Takes only the registry's mutex, and releases it before answering a
    /// worker (`resolveIndexLocked`), so a caller that holds no other lock
    /// cannot deadlock with a stopper (admission, then owner, then worker).
    /// The note path holds no worker lock (`WorkerRuntime.requestPermissionWhen`).
    /// Logs the ids and counts, never the content (RULES.md R3.8).
    pub fn refuseChild(self: *Registry, child_id: []const u8, feedback: []const u8) RefusedCounts {
        var counts: RefusedCounts = .{};
        var ids: [192]u8 = undefined;
        var ids_len: usize = 0;
        while (true) {
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.closed) {
                self.mutex.unlock(io_mod.getIo());
                break;
            }
            const index = self.firstIndexForChildLocked(child_id) orelse {
                self.mutex.unlock(io_mod.getIo());
                break;
            };
            const id = self.bindings.items[index].request_id;
            if (ids_len + 1 + id.len <= ids.len) {
                if (ids_len > 0) {
                    ids[ids_len] = ',';
                    ids_len += 1;
                }
                @memcpy(ids[ids_len..][0..id.len], id);
                ids_len += id.len;
            }
            const owned_feedback = self.alloc.dupe(u8, feedback) catch |err| {
                self.mutex.unlock(io_mod.getIo());
                debug_trace.logf("subagent", "approval refusals stopped child={s} refused={d} gone={d} err={s}", .{ child_id, counts.accepted, counts.gone, @errorName(err) });
                break;
            };
            var feedback_owned = true;
            const outcome = self.resolveIndexLocked(index, .deny, owned_feedback, &feedback_owned, .parent_denied) catch |err| {
                debug_trace.logf("subagent", "approval refusals stopped child={s} refused={d} gone={d} err={s}", .{ child_id, counts.accepted, counts.gone, @errorName(err) });
                break;
            };
            switch (outcome) {
                .accepted => counts.accepted += 1,
                .rejected => counts.gone += 1,
            }
        }
        if (counts.accepted > 0 or counts.gone > 0) {
            debug_trace.logf("subagent", "approval requests refused child={s} refused={d} gone={d} ids={s}", .{ child_id, counts.accepted, counts.gone, ids[0..ids_len] });
        }
        return counts;
    }

    fn firstIndexForChildLocked(self: *Registry, child_id: []const u8) ?usize {
        for (self.bindings.items, 0..) |binding, index| {
            if (std.mem.eql(u8, binding.child_id, child_id)) return index;
        }
        return null;
    }

    fn firstNotedIndexLocked(self: *Registry, root_id: []const u8) ?usize {
        for (self.bindings.items, 0..) |binding, index| {
            if (!binding.noted) continue;
            if (!std.mem.eql(u8, binding.root_id, root_id)) continue;
            return index;
        }
        return null;
    }

    /// Drops every binding of `child_id` without answering its worker: the
    /// person already answered it on the child's own screen, so the worker has
    /// its decision and the binding must not outlive it. Main's later answer
    /// then finds nothing and says the request is no longer waiting. Takes the
    /// registry's mutex and no other lock, so a listener's worker never waits
    /// behind it.
    pub fn withdrawChild(self: *Registry, child_id: []const u8) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        var removed: usize = 0;
        var index = self.bindings.items.len;
        while (index > 0) {
            index -= 1;
            if (!std.mem.eql(u8, self.bindings.items[index].child_id, child_id)) continue;
            var binding = self.bindings.items[index];
            _ = self.bindings.orderedRemove(index);
            binding.deinit(self.alloc);
            removed += 1;
        }
        if (removed > 0) {
            self.notePendingChangeLocked();
            debug_trace.logf("subagent", "approval requests withdrawn child={s} count={d} reason=answered_on_screen", .{ child_id, removed });
        }
        self.mutex.unlock(io_mod.getIo());
        return removed;
    }

    pub fn invalidateChild(
        self: *Registry,
        child_id: []const u8,
    ) Error!usize {
        // The workers are cancelled after the mutex is released: `cancel` takes
        // the owner's mutex, and a stop holds that while it waits for a child's
        // worker, so cancelling under this mutex would close the same cycle the
        // lock-free `pin` opens (worker -> registry -> owner -> worker).
        var cancelled: [max_pending]WorkerRoute = undefined;
        var cancelled_len: usize = 0;
        var changed: usize = 0;
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            var index = self.bindings.items.len;
            while (index > 0) {
                index -= 1;
                if (!std.mem.eql(u8, self.bindings.items[index].child_id, child_id)) continue;
                var removed = self.bindings.orderedRemove(index);
                if (removed.worker.pin()) {
                    cancelled[cancelled_len] = removed.worker;
                    cancelled_len += 1;
                }
                removed.deinit(self.alloc);
                changed += 1;
            }
            if (changed > 0) self.notePendingChangeLocked();
        }
        if (changed > 0) {
            // R3.8: the requests this call dropped, never their content.
            debug_trace.logf("subagent", "approval requests dropped child={s} count={d} reason=child_invalidated", .{ child_id, changed });
        }
        // Outside the registry's mutex: `cancel` takes the owner's, and a stop
        // holds that while it waits for the child's worker.
        for (cancelled[0..cancelled_len]) |route| {
            defer route.release();
            route.cancel();
        }
        return changed;
    }

    pub fn deinit(self: *Registry) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.closed = true;
        for (self.bindings.items) |*binding| {
            binding.worker.cancel();
            binding.deinit(self.alloc);
        }
        self.bindings.deinit(self.alloc);
        self.mutex.unlock(io_mod.getIo());
        self.* = undefined;
    }

    fn find(self: *Registry, request_id: []const u8) ?usize {
        for (self.bindings.items, 0..) |binding, index| {
            if (std.mem.eql(u8, binding.request_id, request_id)) return index;
        }
        return null;
    }

    fn commitNoop(_: *anyopaque) error{
        OutOfMemory,
        PermissionCapacityExceeded,
        PermissionCommitFailed,
    }!void {}
};

pub fn preparedRequestFingerprint(
    request: permission_request.PermissionRequest,
) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.approval.v1\x00");
    hashString(&hash, request.label);
    hashOptional(&hash, request.explanation);
    hashOptional(&hash, request.tool_arguments_preview);
    hashOptional(&hash, request.command);
    var result: [32]u8 = undefined;
    hash.final(&result);
    return result;
}

pub fn stableApprovalId(
    child_id: []const u8,
    work_id: []const u8,
    prepared: [32]u8,
) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("fx.subagent.approval-id.v1\x00");
    hashString(&hash, child_id);
    hashString(&hash, work_id);
    hash.update(&prepared);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn hashString(hash: *std.crypto.hash.sha2.Sha256, value: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, value.len, .little);
    hash.update(&length);
    hash.update(value);
}

fn hashOptional(hash: *std.crypto.hash.sha2.Sha256, value: ?[]const u8) void {
    if (value) |text| hashString(hash, text) else hash.update("none\x00");
}

test "approval identity is deterministic" {
    const request = permission_request.PermissionRequest{ .label = "shell.run" };
    const prepared = preparedRequestFingerprint(request);
    try std.testing.expectEqual(
        stableApprovalId("child", "work", prepared),
        stableApprovalId("child", "work", prepared),
    );
}

test "a command approval's identity and grant target keep the bytes an earlier fx gave them" {
    const command_environment = @import("../execution/command_environment.zig");
    const alloc = std.testing.allocator;
    // The approval command as fx wrote it before its display read in words.
    const earlier = "# shell.run profile=user shell=/bin/bash\ntouch x";
    const now = try command_environment.formatApprovalCommand(alloc, .{ .user = "/bin/bash" }, "touch x");
    defer alloc.free(now);
    // A child's grant targets the request's command, so the same bytes match it.
    try std.testing.expectEqualStrings(earlier, now);
    const label = "Running touch x";
    const before = preparedRequestFingerprint(.{ .label = label, .command = earlier });
    const after = preparedRequestFingerprint(.{ .label = label, .command = now });
    try std.testing.expectEqual(before, after);
    try std.testing.expectEqual(stableApprovalId("child", "work", before), stableApprovalId("child", "work", after));
}

test "firstPendingForChild finds only that child's waiting request" {
    const alloc = std.testing.allocator;
    var registry = Registry{ .alloc = alloc };
    defer registry.deinit();
    const Worker = struct {
        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    const route = WorkerRoute{
        .context = &context,
        .submit_fn = Worker.submit,
        .cancel_fn = Worker.cancel,
        .pin_fn = Worker.pin,
        .release_fn = Worker.release,
    };
    try registry.registerTool("request-a", "child-a", "root", "work", .{ .id = 1, .label = "run a" }, .{ .id = "call-a", .name = "shell", .arguments_json = "{\"command\":\"ls a\"}" }, &.{}, route, 1);
    try registry.registerTool("request-b", "child-b", "root", "work", .{ .id = 2, .label = "run b" }, .{ .id = "call-b", .name = "shell", .arguments_json = "{\"command\":\"ls b\"}" }, &.{}, route, 2);

    var pending = (try registry.firstPendingForChild(alloc, "child-b")) orelse return error.TestUnexpectedResult;
    defer pending.deinit(alloc);
    try std.testing.expectEqualStrings("request-b", pending.request_id);
    try std.testing.expectEqualStrings("child-b", pending.child_id);
    try std.testing.expectEqualStrings("run b", pending.request.view().label);
    // The parent's answer checks the exact call that was registered.
    try std.testing.expectEqualStrings("call-b", pending.call.id);
    try std.testing.expectEqualStrings("shell", pending.call.name);
    try std.testing.expectEqualStrings("{\"command\":\"ls b\"}", pending.call.arguments_json);
    try std.testing.expect((try registry.firstPendingForChild(alloc, "child-c")) == null);
}

test "a subagent's pending toolbox open keeps the tool it stands for" {
    const alloc = std.testing.allocator;
    var registry = Registry{ .alloc = alloc };
    defer registry.deinit();
    const Worker = struct {
        fn submit(
            _: *anyopaque,
            _: u64,
            _: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}
    };
    var context: u8 = 0;
    const route = WorkerRoute{
        .context = &context,
        .submit_fn = Worker.submit,
        .cancel_fn = Worker.cancel,
        .pin_fn = Worker.pin,
        .release_fn = Worker.release,
    };
    // The call's own strings and lookup live only for the registration, as a
    // turn's do.
    var lookup_permission = "skill".*;
    var lookup_target = "workflow".*;
    try registry.registerTool("request", "child", "root", "work", .{ .id = 1, .label = "open workflow" }, .{
        .id = "call",
        .name = "toolbox",
        .arguments_json = "{\"open\":\"workflow\"}",
        .toolbox_lookup = .{ .permission = &lookup_permission, .target = &lookup_target },
    }, &.{}, route, 1);
    @memset(&lookup_permission, 'x');
    @memset(&lookup_target, 'x');

    var pending = (try registry.firstPendingForChild(alloc, "child")) orelse return error.TestUnexpectedResult;
    defer pending.deinit(alloc);
    // The parent's answer decides the open by the rules for the tool it
    // replaced, so the copy keeps what the open stands for.
    const lookup = pending.call.toolbox_lookup orelse return error.TestExpectedToolboxLookup;
    try std.testing.expectEqualStrings("skill", lookup.permission);
    try std.testing.expectEqualStrings("workflow", lookup.target);
}

test "a request counts as noted only after its note, and the fallback refuses only noted ones" {
    const alloc = std.testing.allocator;
    var registry = Registry{ .alloc = alloc };
    defer registry.deinit();
    const Recorder = struct {
        decision: ?types.ToolPermissionDecision = null,
        feedback_buf: [256]u8 = undefined,
        feedback_len: usize = 0,

        fn submit(
            raw: *anyopaque,
            _: u64,
            response: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var owned = response;
            defer owned.deinit();
            self.decision = owned.decision;
            self.feedback_len = 0;
            if (owned.feedback) |feedback| {
                const length = @min(feedback.len, self.feedback_buf.len);
                @memcpy(self.feedback_buf[0..length], feedback[0..length]);
                self.feedback_len = length;
            }
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}

        fn route(self: *@This()) WorkerRoute {
            return .{
                .context = self,
                .submit_fn = submit,
                .cancel_fn = cancel,
                .pin_fn = pin,
                .release_fn = release,
            };
        }

        fn feedbackText(self: *const @This()) []const u8 {
            return self.feedback_buf[0..self.feedback_len];
        }
    };
    var first: Recorder = .{};
    var second: Recorder = .{};
    try registry.registerTool("request-a", "child-a", "root", "work", .{ .id = 1, .label = "run a" }, .{ .id = "call-a", .name = "shell", .arguments_json = "{}" }, &.{}, first.route(), 1);
    try registry.registerTool("request-b", "child-b", "root", "work", .{ .id = 2, .label = "run b" }, .{ .id = "call-b", .name = "shell", .arguments_json = "{}" }, &.{}, second.route(), 2);

    // A registered request whose note has not gone out is not the fallback's
    // (the model's `early_stall`): main was never told of it.
    try std.testing.expect(!registry.allPendingNoted("root"));
    registry.markNoted("request-a");
    try std.testing.expect(!registry.allPendingNoted("root"));
    // Another root's requests never count.
    try std.testing.expect(!registry.allPendingNoted("other"));
    // A missing id does nothing.
    registry.markNoted("request-missing");

    // Only noted requests are refused.
    const first_refused = registry.refuseNoted("root", "main did not answer");
    try std.testing.expectEqual(@as(usize, 1), first_refused.accepted);
    try std.testing.expectEqual(@as(usize, 0), first_refused.gone);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), first.decision);
    try std.testing.expectEqualStrings("main did not answer", first.feedbackText());
    try std.testing.expect(second.decision == null);
    var pending = (try registry.firstPendingForChild(alloc, "child-b")) orelse return error.TestUnexpectedResult;
    pending.deinit(alloc);

    // Once its note goes out, the second request is the fallback's too.
    registry.markNoted("request-b");
    try std.testing.expect(registry.allPendingNoted("root"));
    const second_refused = registry.refuseNoted("root", "again");
    try std.testing.expectEqual(@as(usize, 1), second_refused.accepted);
    try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), second.decision);
    try std.testing.expectEqualStrings("again", second.feedbackText());
    try std.testing.expect(!registry.allPendingNoted("root"));
}

/// How long a test here waits for another thread to reach a state.
const test_wait_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

/// A worker for the tests of `waitForPendingChange`: it takes every answer,
/// and its `pin` gives `pinned`.
const TestWorker = struct {
    pinned: bool = true,

    fn submit(
        _: *anyopaque,
        _: u64,
        response: permission_request.OwnedPermissionResponse,
        _: ?worker_runtime.WorkerRuntime.PermissionCommit,
    ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
        var owned = response;
        owned.deinit();
        return .accepted;
    }

    fn cancel(_: *anyopaque) void {}

    fn pin(raw: *anyopaque) bool {
        const self: *TestWorker = @ptrCast(@alignCast(raw));
        return self.pinned;
    }

    fn release(_: *anyopaque) void {}

    fn route(self: *TestWorker) WorkerRoute {
        return .{ .context = self, .submit_fn = submit, .cancel_fn = cancel, .pin_fn = pin, .release_fn = release };
    }

    fn register(self: *TestWorker, registry: *Registry) !void {
        try registry.registerTool("request", "child", "root", "work", .{ .id = 1, .label = "run" }, .{ .id = "call", .name = "shell", .arguments_json = "{}" }, &.{}, self.route(), 1);
    }
};

/// Each call that changes the pending requests.
const PendingChange = enum { register, resolve, resolve_unpinned, withdraw, withdraw_child, invalidate_child };

/// Makes `change` once a wait on another thread waits for it, and checks
/// that the change ends that wait, with one move of the revision.
fn expectChangeEndsWait(registry: *Registry, change: PendingChange, worker: *TestWorker) !void {
    const Waiter = struct {
        registry: *Registry,
        seen: u64,
        ran_out: bool = false,

        fn run(self: *@This()) void {
            self.registry.waitForPendingChange(self.seen, test_wait_limit) catch {
                self.ran_out = true;
            };
        }
    };
    var waiter = Waiter{ .registry = registry, .seen = registry.pendingRevision() };
    var seen_wait: cond_wait.TestWaker = .{ .condition = &registry.pending_changed, .mutex = &registry.mutex };
    seen_wait.watch();
    defer seen_wait.unwatch();
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    var joined = false;
    // A check that fails leaves the wait to its own limit.
    defer if (!joined) thread.join();
    // The wait holds the registry's lock until it waits, so the change,
    // which takes that lock, finds it waiting.
    try seen_wait.waiting.waitTimeout(io_mod.getIo(), test_wait_limit);
    switch (change) {
        .register => try worker.register(registry),
        .resolve, .resolve_unpinned => _ = try registry.resolve("request", "child", .deny, null, 0),
        .withdraw => registry.withdraw("request"),
        .withdraw_child => try std.testing.expectEqual(@as(usize, 1), registry.withdrawChild("child")),
        .invalidate_child => try std.testing.expectEqual(@as(usize, 1), try registry.invalidateChild("child")),
    }
    thread.join();
    joined = true;
    try std.testing.expect(!waiter.ran_out);
    try std.testing.expectEqual(waiter.seen + 1, registry.pendingRevision());
}

test "a wait for a pending change ends on each call that changes the pending requests" {
    for (std.enums.values(PendingChange)) |change| {
        var registry = Registry{ .alloc = std.testing.allocator };
        defer registry.deinit();
        var worker = TestWorker{ .pinned = change != .resolve_unpinned };
        if (change != .register) try worker.register(&registry);
        try expectChangeEndsWait(&registry, change, &worker);
        var pending = try registry.firstPendingForChild(std.testing.allocator, "child");
        defer if (pending) |*request| request.deinit(std.testing.allocator);
        try std.testing.expectEqual(change == .register, pending != null);
    }
}

test "a wait for a pending change returns at once when the requests changed after what it saw" {
    var registry = Registry{ .alloc = std.testing.allocator };
    defer registry.deinit();
    var worker = TestWorker{};
    const seen = registry.pendingRevision();
    try worker.register(&registry);
    // A limit already spent: a wait that waited would run out.
    try registry.waitForPendingChange(seen, .{ .duration = .{ .clock = .awake, .raw = .zero } });
}

test "a wait for a pending change runs out at its limit when nothing changes" {
    var registry = Registry{ .alloc = std.testing.allocator };
    defer registry.deinit();
    try std.testing.expectError(error.Timeout, registry.waitForPendingChange(registry.pendingRevision(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } }));
}

test "a wait for a pending change counts its limit from the call, not from each wake" {
    // Wakes that change nothing come one after another, each once the wait
    // waits again. A limit counted from each wake would not run out while
    // they come, so the wait would last until the waker gives up.
    var registry = Registry{ .alloc = std.testing.allocator };
    defer registry.deinit();
    var waker: cond_wait.TestWaker = .{ .condition = &registry.pending_changed, .mutex = &registry.mutex };
    try waker.start();
    defer waker.finish();
    try std.testing.expectError(error.Timeout, registry.waitForPendingChange(registry.pendingRevision(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(200) } }));
    // The waker was still waking the wait when its limit ran out.
    try std.testing.expect(waker.wakes.load(.seq_cst) > 0);
    try std.testing.expect(!waker.gave_up.load(.seq_cst));
}

test "approval registry hasPendingForChild, pendingChildIds, and WorkerGate pin during invalidateChild" {
    const alloc = std.testing.allocator;
    var registry = Registry{ .alloc = alloc };
    defer registry.deinit();
    var worker = TestWorker{};

    try std.testing.expect(!registry.hasPendingForChild("child"));
    const empty = try registry.pendingChildIds(alloc);
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    try worker.register(&registry);
    try std.testing.expect(registry.hasPendingForChild("child"));
    try std.testing.expect(!registry.hasPendingForChild("other"));
    const ids = try registry.pendingChildIds(alloc);
    defer {
        for (ids) |id| alloc.free(id);
        alloc.free(ids);
    }
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expectEqualStrings("child", ids[0]);

    // invalidateChild skips cancel when pin returns false, and pins+releases when open.
    worker.pinned = false;
    try std.testing.expectEqual(@as(usize, 1), try registry.invalidateChild("child"));
    try std.testing.expect(!registry.hasPendingForChild("child"));

    // WorkerGate waits in closeAndWait until a pinned caller releases.
    var live_worker = worker_runtime.WorkerRuntime{};
    defer live_worker.deinit(alloc);
    var gate = WorkerGate.init(&live_worker);
    const route = gate.workerRoute();
    try std.testing.expect(route.pin());
    var closed_event: std.Io.Event = .unset;
    const Closer = struct {
        fn run(g: *WorkerGate, ev: *std.Io.Event) void {
            g.closeAndWait();
            ev.set(io_mod.getIo());
        }
    };
    const thread = try std.Thread.spawn(.{}, Closer.run, .{ &gate, &closed_event });
    try std.testing.expectError(error.Timeout, closed_event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } }));
    try std.testing.expect(!route.pin());
    route.release();
    try closed_event.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    thread.join();
}
