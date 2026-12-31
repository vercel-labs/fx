const std = @import("std");
const managed_execution = @import("../execution/managed_execution.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const display_width = @import("../shared/display_width.zig");
const action_executor = @import("action_executor.zig");
const client = @import("client.zig");
const contracts = @import("contracts.zig");
const identity = @import("identity.zig");
const operation = @import("operation.zig");
const store = @import("store.zig");
const session_child_store = @import("../session/session_child_store.zig");

const Allocator = std.mem.Allocator;
const timeout_settle_ms: u64 = 2_000;

pub const Context = struct {
    alloc: Allocator,
    lifecycle_allocator: Allocator,
    terminal_client: *client.Runtime,
    managed_runtime: *managed_execution.Runtime,
    owner: *session_child_store.SessionChildCapability,
    durable_session_id: []const u8,
    workspace_root: []const u8,
    transport_role: contracts.TransportRole,
    max_output_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const Observation = struct {
    state: managed_execution.SnapshotState,
    output: []u8,
    replay_output: []u8,
    next_cursor: managed_execution.TtyCursor,
    output_incomplete: bool,
    output_truncated: bool = false,
    timed_out: bool,

    pub fn deinit(self: *Observation, alloc: Allocator) void {
        alloc.free(self.output);
        alloc.free(self.replay_output);
        self.* = undefined;
    }
};

/// Caller owns the copied metadata and screen. Reading this view does not
/// acknowledge output or acquire a terminal write lease.
const InputReview = struct {
    session_id: []u8,
    launch_command: []u8,
    cwd: []u8,
    screen: []u8,

    pub fn deinit(self: *InputReview, alloc: Allocator) void {
        alloc.free(self.session_id);
        alloc.free(self.launch_command);
        alloc.free(self.cwd);
        alloc.free(self.screen);
        self.* = undefined;
    }
};

pub fn inspectInput(ctx: Context, session_id: []const u8) !InputReview {
    var authority = try reloadAuthority(ctx, session_id);
    defer authority.deinit();
    var inspected = try execute(ctx, .{ .inspect = .{
        .session_id = session_id,
        .authority = authority.view(),
    } });
    defer inspected.deinit(ctx.alloc);
    const value = switch (inspected.view()) {
        .failure => |failure| return mapTerminalFailure(failure),
        .success => |success| switch (success) {
            .inspect => |value| value,
            else => return error.InvalidTerminalResult,
        },
    };
    if (!std.mem.eql(u8, value.session.session_id, session_id)) return error.TerminalNotReady;
    switch (value.session.lifecycle) {
        .running => {},
        .starting => return error.TerminalNotReady,
        // Input can no longer reach a session that has ended.
        .exited, .lost, .closed => return error.TerminalSessionEnded,
    }
    if (value.session.timed_out) return error.TerminalSessionEnded;
    const command = value.command orelse return error.TerminalCommandUnavailable;
    const owned_id = try ctx.alloc.dupe(u8, session_id);
    errdefer ctx.alloc.free(owned_id);
    const owned_command = try ctx.alloc.dupe(u8, command);
    errdefer ctx.alloc.free(owned_command);
    const owned_cwd = try ctx.alloc.dupe(u8, value.cwd);
    errdefer ctx.alloc.free(owned_cwd);
    return .{
        .session_id = owned_id,
        .launch_command = owned_command,
        .cwd = owned_cwd,
        .screen = try currentScreenText(ctx, session_id, authority.view()),
    };
}

pub fn refresh(
    ctx: Context,
    execution_id: []const u8,
    command: []const u8,
) !void {
    const state = ctx.managed_runtime.stateFor(execution_id) orelse
        return error.ExecutionNotFound;
    var observed = observe(
        ctx,
        execution_id,
        state,
        ctx.managed_runtime.ttyCursorFor(execution_id),
    ) catch |err| {
        if (isDefinitiveLoss(err)) {
            ctx.managed_runtime.observeTtyState(execution_id, .lost);
        }
        return err;
    };
    defer observed.deinit(ctx.alloc);
    try ctx.managed_runtime.refreshTty(.{
        .execution_id = execution_id,
        .command = command,
        .state = observed.state,
        .output = observed.output,
        .replay_output = observed.replay_output,
        .next_cursor = observed.next_cursor,
        .output_incomplete = observed.output_incomplete,
        .output_truncated = observed.output_truncated,
        .error_name = if (observed.timed_out) "TimeoutExpired" else null,
        .max_output_bytes = ctx.max_output_bytes,
        .published_running = true,
    });
}

pub noinline fn observe(
    ctx: Context,
    session_id: []const u8,
    current_state: managed_execution.SnapshotState,
    previous_cursor: ?managed_execution.TtyCursor,
) !Observation {
    var authority = try reloadAuthority(ctx, session_id);
    defer authority.deinit();
    var inspected = try execute(ctx, .{ .inspect = .{
        .session_id = session_id,
        .authority = authority.view(),
    } });
    defer inspected.deinit(ctx.alloc);
    const facts = switch (inspected.view()) {
        .failure => |failure| return mapTerminalFailure(failure),
        .success => |success| switch (success) {
            .inspect => |value| value.session,
            else => return error.InvalidTerminalResult,
        },
    };

    var output_incomplete = false;
    var cursor = if (previous_cursor) |value|
        contracts.RawCursor{
            .segment = value.segment,
            .offset = value.offset,
        }
    else if (facts.raw_gap) |gap| blk: {
        output_incomplete = true;
        break :blk gap.available_from;
    } else if (facts.unread_range) |range|
        range.start
    else
        facts.output_cursor;
    if (facts.raw_gap) |gap| {
        if (contracts.compare_raw_cursors(cursor, gap.available_from) == .lt) {
            cursor = gap.available_from;
            output_incomplete = true;
        }
    }

    var target = facts.output_cursor;
    var observed_state = snapshotState(facts, null);
    var timed_out = facts.timed_out;
    var in_alt_end, var seg_len: usize = .{ facts.alternate_screen, 0 };
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(ctx.alloc);
    while (true) {
        if (contracts.compare_raw_cursors(cursor, target) != .lt) {
            if (current_state != .running or !timed_out or observed_state != .running) break;
            var settled = false;
            if (ctx.cancel_flag == null or !ctx.cancel_flag.?.load(.acquire)) {
                var waited = try execute(ctx, .{ .wait = .{ .session_id = session_id, .return_when = .exit, .safety_ceiling_ms = timeout_settle_ms, .authority = authority.view() } });
                defer waited.deinit(ctx.alloc);
                switch (waited.view()) {
                    .failure => |f| observed_state = resolveTimedOutWait(null, f.code),
                    .success => |s| {
                        const w = if (s == .wait) s.wait else return error.InvalidTerminalResult;
                        timed_out = timed_out or w.session.timed_out;
                        observed_state = snapshotState(w.session, w.outcome);
                        settled = observed_state != .running;
                        if (w.session.raw_gap) |g| if (contracts.compare_raw_cursors(cursor, g.available_from) == .lt) {
                            cursor = g.available_from;
                            output_incomplete = true;
                        };
                        target = w.session.output_cursor;
                    },
                }
            }
            observed_state = resolveTimedOutWait(observed_state, null);
            debug_trace.logf("terminal", "event=tty_timeout_settle id={s} settled={} state={t}", .{ session_id, settled, std.meta.activeTag(observed_state) });
            continue;
        }
        const page = blk: {
            var read = try execute(ctx, .{ .read = .{
                .session_id = session_id,
                .cursor = cursor,
                .authority = authority.view(),
            } });
            defer read.deinit(ctx.alloc);
            const result = switch (read.view()) {
                .failure => |failure| return mapTerminalFailure(failure),
                .success => |success| switch (success) {
                    .read => |value| value,
                    else => return error.InvalidTerminalResult,
                },
            };
            try raw.appendSlice(ctx.alloc, result.output);
            if (result.raw_range == null or std.meta.eql(result.raw_range.?.end, result.session.output_cursor)) in_alt_end = result.session.alternate_screen;
            const n = result.output.len;
            seg_len = if (result.raw_range) |r| if (r.end.segment == r.start.segment and r.end.offset -| r.start.offset == n) (if (std.meta.eql(r.start, cursor)) seg_len else 0) + n else 0 else 0;
            const page_state = snapshotState(result.session, null);
            if (page_state != .running and contracts.compare_raw_cursors(result.session.output_cursor, target) == .gt) target = result.session.output_cursor;
            break :blk .{
                .state = page_state,
                .timed_out = result.session.timed_out,
                .next = if (result.raw_range) |range|
                    range.end
                else
                    result.session.output_cursor,
            };
        };
        observed_state = reconcileObservedState(observed_state, page.state);
        timed_out = timed_out or page.timed_out;
        if (contracts.compare_raw_cursors(page.next, cursor) != .gt) {
            return error.TerminalReadDidNotAdvance;
        }
        cursor = page.next;
    }

    observed_state = try resolveCompletedStatus(
        ctx,
        session_id,
        observed_state,
        authority.view(),
        &timed_out,
    );
    const cleaned = try cleanTtyOutput(ctx.alloc, raw.items, if (current_state == .running and observed_state == .running) @intCast(@min(@as(u64, 4096), seg_len, cursor.offset)) else 0);
    raw.items.len, cursor.offset = .{ raw.items.len - cleaned.tail, cursor.offset - cleaned.tail };
    const use_screen = raw.items.len > 0 and ((if (cleaned.saw_alt) cleaned.in_alt else in_alt_end) or cleaned.clears >= 2);
    if (use_screen) ctx.alloc.free(cleaned.text);
    errdefer if (!use_screen) ctx.alloc.free(cleaned.text);

    const replay_output = try raw.toOwnedSlice(ctx.alloc);
    errdefer ctx.alloc.free(replay_output);
    const projected_output = if (use_screen) try currentScreenText(ctx, session_id, authority.view()) else cleaned.text;
    @import("../shared/debug_trace.zig").eventf("shell", "tty_observe_project_v1", .{}, "mode={s} raw={d} out={d} trunc={}", .{ @as([]const u8, if (use_screen) "screen" else "clean"), replay_output.len, projected_output.len, use_screen or cleaned.omitted });
    return .{
        .state = finalizeObservedState(current_state, observed_state, timed_out),
        .output = projected_output,
        .replay_output = replay_output,
        .next_cursor = .{
            .segment = cursor.segment,
            .offset = cursor.offset,
        },
        .output_incomplete = output_incomplete,
        .output_truncated = use_screen or cleaned.omitted,
        .timed_out = timed_out,
    };
}

pub const SyncOutcome = enum {
    /// The requested terminal is indexed, or this owner has no such terminal.
    indexed,
    /// The requested terminal ended with the fx process that started it.
    ended_with_owner,
};

/// Indexes this owner's terminals that the managed runtime does not know yet,
/// which happens after resume. Listing reconciles them first, so a terminal
/// whose owning fx process is gone reads as lost. Such terminals are never
/// reattached or indexed; `requested_session_id` reports whether it is one.
pub fn syncOwned(ctx: Context, requested_session_id: []const u8) !SyncOutcome {
    var catalog_authority = try reloadOwnerCatalogAuthority(ctx);
    defer catalog_authority.deinit();
    var listed = try execute(ctx, .{ .list = .{
        .owner_authority = catalog_authority.view(),
    } });
    defer listed.deinit(ctx.alloc);
    const sessions = switch (listed.view()) {
        .failure => |failure| return mapTerminalFailure(failure),
        .success => |success| switch (success) {
            .list => |value| value.sessions,
            else => return error.InvalidTerminalResult,
        },
    };
    var outcome: SyncOutcome = .indexed;
    for (sessions) |facts| {
        if (facts.lifecycle == .closed or
            ctx.managed_runtime.backendFor(facts.session_id) != null)
        {
            continue;
        }
        // This process starts and indexes its own terminals, so an unknown
        // lost terminal belonged to an fx process instance that has exited.
        if (facts.lifecycle == .lost) {
            if (std.mem.eql(u8, facts.session_id, requested_session_id)) {
                outcome = .ended_with_owner;
            }
            continue;
        }
        var authority = try reloadAuthority(ctx, facts.session_id);
        defer authority.deinit();
        var inspected = try execute(ctx, .{ .inspect = .{
            .session_id = facts.session_id,
            .authority = authority.view(),
        } });
        defer inspected.deinit(ctx.alloc);
        const inspect = switch (inspected.view()) {
            .failure => |failure| return mapTerminalFailure(failure),
            .success => |success| switch (success) {
                .inspect => |value| value,
                else => return error.InvalidTerminalResult,
            },
        };
        const command = inspect.command orelse continue;
        var observed = try observe(
            ctx,
            facts.session_id,
            snapshotState(facts, null),
            null,
        );
        defer observed.deinit(ctx.alloc);
        var prepared = try ctx.managed_runtime.registerTty(ctx.alloc, .{
            .execution_id = facts.session_id,
            .command = command,
            .cwd = inspect.cwd,
            .state = observed.state,
            .output = observed.output,
            .replay_output = observed.replay_output,
            .next_cursor = observed.next_cursor,
            .output_incomplete = observed.output_incomplete,
            .output_truncated = observed.output_truncated,
            .error_name = if (observed.timed_out) "TimeoutExpired" else null,
            .max_output_bytes = ctx.max_output_bytes,
            .published_running = true,
            .replay_capability = ctx.owner,
        });
        defer prepared.deinit(ctx.alloc);
        try ctx.managed_runtime.cancelDelivery(
            prepared.snapshot.execution_id,
            prepared.reservation_id,
        );
    }
    return outcome;
}

noinline fn resolveCompletedStatus(
    ctx: Context,
    session_id: []const u8,
    state: managed_execution.SnapshotState,
    authority: contracts.AuthorityClaim,
    timed_out: *bool,
) !managed_execution.SnapshotState {
    const status = switch (state) {
        .completed => |value| value,
        .running, .stopped, .lost => return state,
    };
    if (status != .finished) return state;

    var waited = try execute(ctx, .{ .wait = .{
        .session_id = session_id,
        .return_when = .exit,
        .safety_ceiling_ms = 1,
        .authority = authority,
    } });
    defer waited.deinit(ctx.alloc);
    return switch (waited.view()) {
        .failure => state,
        .success => |success| switch (success) {
            .wait => |value| blk: {
                timed_out.* = timed_out.* or value.session.timed_out;
                break :blk snapshotState(value.session, value.outcome);
            },
            else => error.InvalidTerminalResult,
        },
    };
}

pub fn resolveTimedOutWait(state: ?managed_execution.SnapshotState, failure: ?contracts.StructuredErrorCode) managed_execution.SnapshotState {
    if (state) |v| return if (v == .running) .{ .stopped = null } else v;
    return if (failure == .session_lost or failure == .session_not_found) .lost else .{ .stopped = null };
}

pub fn finalizeObservedState(current: managed_execution.SnapshotState, observed: managed_execution.SnapshotState, timed_out: bool) managed_execution.SnapshotState {
    const m = reconcileObservedState(current, observed);
    return if (timed_out and m == .running) .{ .stopped = null } else m;
}

pub fn snapshotState(
    facts: contracts.SessionFacts,
    outcome: ?contracts.ReturnOutcome,
) managed_execution.SnapshotState {
    return switch (facts.lifecycle) {
        .starting, .running => if (outcome) |value|
            if (statusFromOutcome(value)) |status| .{ .completed = status } else .running
        else
            .running,
        .exited => .{ .completed = if (outcome) |value|
            statusFromOutcome(value) orelse .finished
        else
            .finished },
        .lost => .lost,
        .closed => .{ .stopped = if (outcome) |value| statusFromOutcome(value) else null },
    };
}

fn reconcileObservedState(
    current: managed_execution.SnapshotState,
    observed: managed_execution.SnapshotState,
) managed_execution.SnapshotState {
    return switch (current) {
        .running => observed,
        .completed => |status| if (status == .finished) switch (observed) {
            .completed => |refined| if (refined == .finished) current else observed,
            .running, .stopped, .lost => current,
        } else current,
        .stopped, .lost => current,
    };
}

fn statusFromOutcome(outcome: contracts.ReturnOutcome) ?@import("../execution/command_contract.zig").CommandStatus {
    return switch (outcome) {
        .exited => |code| .{ .exit_code = code },
        .signal => |signal| .{ .signal = signal },
        .started, .condition_met, .safety_ceiling, .cancelled => null,
    };
}

/// Returns owned cleaned output text (caller frees with `alloc.free`).
noinline fn cleanTtyOutput(alloc: Allocator, bytes: []const u8, max_tail: usize) !struct { text: []u8, in_alt: bool, saw_alt: bool, omitted: bool, clears: usize, tail: usize } {
    var out: std.ArrayList(u8), var s: struct { i: usize = 0, line: usize = 0, clears: usize = 0, budget: usize, alt: bool = false, saw_alt: bool = false, omitted: bool = false, cr: bool = false, home: bool = false } = .{ .empty, .{ .budget = bytes.len } };
    errdefer out.deinit(alloc);
    while (s.i < bytes.len) : (s.i += 1) switch (if (s.alt and bytes[s.i] != 0x1b) 1 else bytes[s.i]) {
        0x1b => {
            const end, const ok: ?bool = if (s.i + 1 < bytes.len and std.mem.findScalar(u8, "PX^_", bytes[s.i + 1]) != null) (if (std.mem.findPos(u8, bytes, s.i + 2, "\x1b\\")) |st| .{ st + 2, true } else .{ bytes.len, false }) else .{ display_width.ansiSequenceEnd(bytes, s.i), null };
            if (end == bytes.len and bytes.len - s.i <= max_tail and !(ok orelse display_width.ansiSequenceComplete(bytes, s.i, end))) break;
            if (end > s.i + 2 and bytes[s.i + 1] == '[') {
                const final, const params = .{ bytes[end - 1], bytes[s.i + 2 .. end - 1] };
                if ((final == 'h' or final == 'l') and params.len > 0 and params[0] == '?') {
                    var it = std.mem.splitScalar(u8, params[1..], ';');
                    while (it.next()) |p| if (std.mem.eql(u8, p, "47") or std.mem.eql(u8, p, "1047") or std.mem.eql(u8, p, "1049")) {
                        if (final == 'l' and !s.saw_alt) s.omitted, s.line, s.clears, s.cr, s.home, out.items.len = .{ out.items.len > 0, 0, 0, false, false, 0 };
                        s.alt, s.saw_alt = .{ final == 'h', true };
                    };
                } else if (!s.alt) switch (final) {
                    'K' => if ((params.len == 1 and (params[0] == '1' or params[0] == '2')) or (s.cr and (params.len == 0 or std.mem.eql(u8, params, "0")))) out.shrinkRetainingCapacity(s.line),
                    'A', 'F' => for (0..if (std.mem.findNone(u8, params, "0123456789") == null) @min(64, @max(1, if (params.len == 0) 1 else std.fmt.parseInt(usize, params, 10) catch 64)) else 0) |_| {
                        s.cr, s.home = .{ true, false };
                        var p = if (s.line > 0 and s.budget > 0) s.line - 1 else break;
                        while (p > 0 and s.budget > 1 and out.items[p - 1] != '\n') p, s.budget = .{ p - 1, s.budget - 1 };
                        s.budget, s.line = .{ s.budget - 1, if (p == 0 or out.items[p - 1] == '\n') p else s.line };
                    },
                    'H', 'f' => s.home = if (std.mem.findScalar(u8, params, ';')) |k| k <= 1 and params.len - k <= 2 and (k == 0 or params[0] == '0' or params[0] == '1') and
                        (k + 1 == params.len or params[k + 1] == '0' or params[k + 1] == '1') else params.len == 0 or (params.len == 1 and (params[0] == '0' or params[0] == '1')),
                    'J' => if (s.cr and !s.home and (params.len == 0 or std.mem.eql(u8, params, "0"))) out.shrinkRetainingCapacity(s.line) else {
                        if (out.items.len > s.line) try out.append(alloc, '\n');
                        s.clears, s.line, s.cr, s.home = .{ s.clears + @intFromBool(std.mem.eql(u8, params, "2") or (s.home and (params.len == 0 or std.mem.eql(u8, params, "0")))), out.items.len, false, false };
                    },
                    else => s.home = s.home and final == 'm',
                };
            }
            s.alt, s.cr, s.home, s.i = if (end == s.i + 2 and bytes[s.i + 1] == 'c') .{ false, false, false, end - 1 } else .{ s.alt, s.cr, s.home, end - 1 };
        },
        1 => s.omitted = s.omitted or (bytes[s.i] >= 0x20 and bytes[s.i] != 0x7f),
        '\r' => s.cr = true,
        0x08 => if (!s.cr) while (out.items.len > s.line and out.pop().? & 0xc0 == 0x80) {},
        else => |c| if (c == '\n' or c == '\t' or (c >= 0x20 and c != 0x7f)) {
            if (s.cr and c != '\n') out.items.len = s.line;
            try out.append(alloc, c);
            s.cr, s.home, s.line = .{ false, false, if (c == '\n') out.items.len else s.line };
        },
    };
    return .{ .text = try out.toOwnedSlice(alloc), .in_alt = s.alt, .saw_alt = s.saw_alt, .omitted = s.omitted, .clears = s.clears, .tail = bytes.len - s.i };
}

fn currentScreenText(
    ctx: Context,
    session_id: []const u8,
    authority: contracts.AuthorityClaim,
) ![]u8 {
    var screen = try execute(ctx, .{ .screen = .{
        .session_id = session_id,
        .authority = authority,
    } });
    defer screen.deinit(ctx.alloc);
    const snapshot = switch (screen.view()) {
        .failure => |failure| return mapTerminalFailure(failure),
        .success => |success| switch (success) {
            .screen => |value| value.snapshot,
            else => return error.InvalidTerminalResult,
        },
    };
    return renderScreenText(ctx.alloc, snapshot);
}

fn renderScreenText(
    alloc: Allocator,
    snapshot: contracts.RenderSnapshot,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const columns: usize = snapshot.dimensions.columns;
    const rows: usize = snapshot.dimensions.rows;
    var last_nonempty_row: ?usize = null;
    for (0..rows) |row| {
        const cells = snapshot.cells[row * columns ..][0..columns];
        for (cells) |cell| switch (cell.kind) {
            .single, .wide => last_nonempty_row = row,
            .blank, .continuation => {},
        };
    }
    const last = last_nonempty_row orelse return alloc.dupe(u8, "");
    for (0..last + 1) |row| {
        const cells = snapshot.cells[row * columns ..][0..columns];
        var last_column: usize = 0;
        for (cells, 0..) |cell, column| switch (cell.kind) {
            .single, .wide => last_column = column + 1,
            .blank, .continuation => {},
        };
        if (row != 0) try out.writer.writeByte('\n');
        for (cells[0..last_column]) |cell| switch (cell.kind) {
            .blank => try out.writer.writeByte(' '),
            .single, .wide => try out.writer.writeAll(cell.text),
            .continuation => {},
        };
    }
    return out.toOwnedSlice();
}

noinline fn execute(ctx: Context, request: contracts.ActionRequest) !contracts.OwnedResult {
    if (comptime @import("builtin").is_test) if (MockObserve.active != null) return MockObserve.run(ctx.alloc, request);
    return action_executor.execute(.{
        .alloc = ctx.alloc,
        .lifecycle_allocator = ctx.lifecycle_allocator,
        .runtime = ctx.terminal_client,
        .cancel_flag = ctx.cancel_flag,
    }, request);
}

fn reloadAuthority(
    ctx: Context,
    session_id: []const u8,
) !operation.OwnedAuthorityClaim {
    if (comptime @import("builtin").is_test) if (MockObserve.active != null) return MockObserve.makeAuth(ctx.alloc);
    var profile_user_buffer: [64]u8 = undefined;
    const profile_user = identity.profileUser(&profile_user_buffer) orelse
        return error.TerminalAuthorityUnavailable;
    return store.reloadOwnerAuthorityClaim(ctx.alloc, ctx.owner, .{
        .terminal_session_id = session_id,
        .profile_user = profile_user,
        .durable_session_id = ctx.durable_session_id,
        .workspace_root = ctx.workspace_root,
        .transport_role = ctx.transport_role,
        .actor = .agent,
    });
}

fn reloadOwnerCatalogAuthority(
    ctx: Context,
) !operation.OwnedOwnerCatalogClaim {
    var profile_user_buffer: [64]u8 = undefined;
    const profile_user = identity.profileUser(&profile_user_buffer) orelse
        return error.TerminalAuthorityUnavailable;
    return store.loadOrCreateOwnerCatalogClaim(ctx.alloc, ctx.owner, .{
        .profile_user = profile_user,
        .durable_session_id = ctx.durable_session_id,
        .workspace_root = ctx.workspace_root,
        .transport_role = ctx.transport_role,
        .actor = .agent,
    });
}

fn mapTerminalFailure(failure: contracts.StructuredError) anyerror {
    return switch (failure.code) {
        .session_not_found => error.TerminalSessionNotFound,
        .session_lost => error.TerminalSessionLost,
        .authority_denied, .authority_retired => error.TerminalAuthorityLost,
        .cancelled => error.Cancelled,
        // Only a busy refusal can run again later.
        .capacity_exceeded => if (failure.isBusyRefusal())
            error.TerminalCapacityExceeded
        else
            error.TerminalObservationFailed,
        else => error.TerminalObservationFailed,
    };
}

fn isDefinitiveLoss(err: anyerror) bool {
    return err == error.TerminalSessionNotFound or
        err == error.TerminalSessionLost or
        err == error.TerminalAuthorityLost;
}

test "only a capacity refusal marked retryable maps to the retryable error" {
    // The client's admission refusal, which can run again later.
    try std.testing.expectEqual(
        error.TerminalCapacityExceeded,
        mapTerminalFailure(.{ .action = .read, .code = .capacity_exceeded, .retryable = true }),
    );
    // The host's own store or monitor limit, which a retry does not lift.
    try std.testing.expectEqual(
        error.TerminalObservationFailed,
        mapTerminalFailure(.{ .action = .read, .code = .capacity_exceeded, .retryable = false }),
    );
    try std.testing.expectEqual(
        error.TerminalSessionLost,
        mapTerminalFailure(.{ .action = .wait, .code = .session_lost, .retryable = true }),
    );
}

test "screen projection collapses blank repaint rows" {
    const cells = [_]contracts.RenderCell{
        .{},                               .{}, .{},                               .{},
        .{ .kind = .single, .text = "A" }, .{}, .{ .kind = .single, .text = "B" }, .{},
        .{},                               .{}, .{},                               .{},
    };
    const text = try renderScreenText(std.testing.allocator, .{
        .dimensions = .{ .rows = 3, .columns = 4 },
        .cursor = .{ .row = 1, .column = 3 },
        .cells = &cells,
    });
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("\nA B", text);
}

test "observed status refines only an unknown completed state" {
    try std.testing.expectEqual(
        managed_execution.SnapshotState{ .completed = .{ .exit_code = 0 } },
        reconcileObservedState(
            .{ .completed = .finished },
            .{ .completed = .{ .exit_code = 0 } },
        ),
    );
    try std.testing.expectEqual(
        managed_execution.SnapshotState{ .completed = .{ .exit_code = 1 } },
        reconcileObservedState(
            .{ .completed = .{ .exit_code = 1 } },
            .{ .completed = .{ .exit_code = 0 } },
        ),
    );
    try std.testing.expectEqual(
        managed_execution.SnapshotState{ .completed = .finished },
        reconcileObservedState(.{ .completed = .finished }, .running),
    );
    try std.testing.expectEqual(
        managed_execution.SnapshotState{ .stopped = null },
        reconcileObservedState(
            .{ .stopped = null },
            .{ .completed = .{ .exit_code = 0 } },
        ),
    );
}

test "cleanTtyOutput preserves normal output, clears, grep, folding, and progress bars" {
    const H = struct {
        fn expectCleanEq(expected: []const u8, input: []const u8) !void {
            const r = try cleanTtyOutput(std.testing.allocator, input, 0);
            defer std.testing.allocator.free(r.text);
            try std.testing.expectEqualStrings(expected, r.text);
        }
    };
    const alloc = std.testing.allocator;

    // 200 colored lines.
    var raw200: std.ArrayList(u8) = .empty;
    defer raw200.deinit(alloc);
    var exp200: std.ArrayList(u8) = .empty;
    defer exp200.deinit(alloc);
    for (1..201) |i| {
        var lb: [32]u8 = undefined;
        try raw200.appendSlice(alloc, try std.mem.print(&lb, "\x1b[32mline-{d:0>3}\x1b[0m\n", .{i}));
        try exp200.appendSlice(alloc, try std.mem.print(&lb, "line-{d:0>3}\n", .{i}));
    }
    const r200 = try cleanTtyOutput(alloc, raw200.items, 4096);
    defer alloc.free(r200.text);
    try std.testing.expectEqualStrings(exp200.items, r200.text);
    try std.testing.expect(!r200.in_alt and !r200.omitted and r200.clears == 0 and r200.tail == 0);

    // 4,553 B + CSI 2J + CSI H (mid-line inserts '\n'; line-terminated keeps exact length).
    var body: [4553]u8 = undefined;
    @memset(&body, 'a');
    var clear_raw: [4553 + 7]u8 = undefined;
    @memcpy(clear_raw[0..4553], &body);
    @memcpy(clear_raw[4553..], "\x1b[2J\x1b[H");
    const rclr = try cleanTtyOutput(alloc, &clear_raw, 0);
    defer alloc.free(rclr.text);
    try std.testing.expectEqual(@as(usize, 4554), rclr.text.len);
    try std.testing.expectEqualStrings(&body, rclr.text[0..4553]);
    try std.testing.expectEqual(@as(u8, '\n'), rclr.text[4553]);
    try std.testing.expectEqual(@as(usize, 1), rclr.clears);
    try std.testing.expect(!rclr.omitted);

    clear_raw[4552] = '\n';
    const rclr_nl = try cleanTtyOutput(alloc, &clear_raw, 0);
    defer alloc.free(rclr_nl.text);
    try std.testing.expectEqual(@as(usize, 4553), rclr_nl.text.len);
    try std.testing.expectEqual(@as(usize, 1), rclr_nl.clears);

    // grep CSI m + CSI K, CSI 3K, CSI 1K/2K.
    try H.expectCleanEq("foo:1:hit:end\n", "foo:1:\x1b[01;31m\x1b[Khit\x1b[m\x1b[K:end\n");
    try H.expectCleanEq("abcdef", "abc\x1b[3Kdef");
    try H.expectCleanEq("def", "abc\x1b[1Kdef");
    try H.expectCleanEq("def", "abc\x1b[2Kdef");

    // CR lazy folding, CRLF, CR + CSI K/0K.
    try H.expectCleanEq("100%\ndone\n", "10%\r50%\r100%\ndone\n");
    try H.expectCleanEq("hi\n", "hi\r\n");
    try H.expectCleanEq("new\n", "old_long\r\x1b[Knew\n");
    try H.expectCleanEq("new\n", "old_long\r\x1b[0Knew\n");

    // CSI n A/F + CSI 2K, CSI J / CSI 0J progress bars.
    try H.expectCleanEq("hdr\nnew1\nnew2\n", "hdr\nold1\nold2\n\x1b[2A\x1b[2Knew1\nnew2\n");
    try H.expectCleanEq("hdr\nnew1\n", "hdr\nold1\nold2\n\x1b[2F\x1b[2Knew1\n");
    try H.expectCleanEq("new1\nnew2", "line1\nline2\x1b[1A\r\x1b[Jnew1\nnew2");
    try H.expectCleanEq("new1", "line1\nline2\x1b[1F\x1b[0Jnew1");
    try H.expectCleanEq("done\n", "10%\r\x1b[J20%\r\x1b[Jdone\n");

    // CSI n A clamp, non-digit ignored, overflow clamp.
    try H.expectCleanEq("x", "a\nb\nc\n\x1b[999A\x1b[2Kx");
    try H.expectCleanEq("a\nbx", "a\nb\x1b[1;2Ax");
    try H.expectCleanEq("x", "a\nb\n\x1b[99999999999999999999999A\x1b[2Kx");
}

test "cleanTtyOutput classifies CUP home forms, screen clears, opaque escapes, and tails" {
    const alloc = std.testing.allocator;
    const home_params = [_][]const u8{ "", "0", "1", ";", ";0", ";1", "0;", "0;0", "0;1", "1;", "1;0", "1;1" };
    for (home_params) |p| {
        for ([_]u8{ 'H', 'f' }) |fin| {
            var buf: [32]u8 = undefined;
            const s = try std.mem.print(&buf, "\x1b[{s}{c}\x1b[J", .{ p, fin });
            const r = try cleanTtyOutput(alloc, s, 0);
            defer alloc.free(r.text);
            try std.testing.expectEqual(@as(usize, 1), r.clears);
        }
    }
    const non_home = [_][]const u8{ "2", "2;1", "1;2", "10;1", "1;1;1", "a;1", "1;a", "01;01" };
    for (non_home) |p| {
        var buf: [32]u8 = undefined;
        const s = try std.mem.print(&buf, "\x1b[{s}H\x1b[J", .{p});
        const r = try cleanTtyOutput(alloc, s, 0);
        defer alloc.free(r.text);
        try std.testing.expectEqual(@as(usize, 0), r.clears);
    }

    const r_sgr = try cleanTtyOutput(alloc, "\x1b[H\x1b[31m\x1b[J", 0);
    defer alloc.free(r_sgr.text);
    try std.testing.expectEqual(@as(usize, 1), r_sgr.clears);

    const r_move = try cleanTtyOutput(alloc, "\x1b[H\x1b[2B\x1b[J", 0);
    defer alloc.free(r_move.text);
    try std.testing.expectEqual(@as(usize, 0), r_move.clears);

    const r_h2j = try cleanTtyOutput(alloc, "\x1b[H\x1b[2J", 0);
    defer alloc.free(r_h2j.text);
    try std.testing.expectEqual(@as(usize, 1), r_h2j.clears);

    const r_two = try cleanTtyOutput(alloc, "\x1b[H\x1b[Ja\x1b[H\x1b[Jb", 0);
    defer alloc.free(r_two.text);
    try std.testing.expectEqual(@as(usize, 2), r_two.clears);

    const r_h3j = try cleanTtyOutput(alloc, "\x1b[H\x1b[3J", 0);
    defer alloc.free(r_h3j.text);
    try std.testing.expectEqual(@as(usize, 0), r_h3j.clears);

    // DCS/SOS/PM/APC (ESC P/X/^/_).
    const r_op = try cleanTtyOutput(alloc, "a\x1bPdcs\x1b\\b\x1bXsos\x1b\\c\x1b^pm\x1b\\d\x1b_apc\x1b\\e", 4096);
    defer alloc.free(r_op.text);
    try std.testing.expectEqualStrings("abcde", r_op.text);
    try std.testing.expectEqual(@as(usize, 0), r_op.tail);

    // 5005-byte mid-OSC exceeds 4096 max_tail -> tail == 0.
    var long_osc: [5005]u8 = undefined;
    @memcpy(long_osc[0..4], "\x1b]0;");
    @memset(long_osc[4..], 'a');
    const r_osc = try cleanTtyOutput(alloc, &long_osc, 4096);
    defer alloc.free(r_osc.text);
    try std.testing.expectEqual(@as(usize, 0), r_osc.tail);
    try std.testing.expectEqualStrings("", r_osc.text);

    // ESC c reset.
    const r_ris = try cleanTtyOutput(alloc, "\x1b[?1049hALT\x1bcAFTER", 0);
    defer alloc.free(r_ris.text);
    try std.testing.expectEqualStrings("AFTER", r_ris.text);
    try std.testing.expect(!r_ris.in_alt and r_ris.omitted);

    const r_ris_cr = try cleanTtyOutput(alloc, "abc\r\x1bcdef", 0);
    defer alloc.free(r_ris_cr.text);
    try std.testing.expectEqualStrings("abcdef", r_ris_cr.text);

    const r_ris_h = try cleanTtyOutput(alloc, "\x1b[H\x1bc\x1b[J", 0);
    defer alloc.free(r_ris_h.text);
    try std.testing.expectEqual(@as(usize, 0), r_ris_h.clears);

    // ESC + >=0x80 leaves high byte intact.
    const r_hi = try cleanTtyOutput(alloc, "\x1b\x80\x1b\xffok", 0);
    defer alloc.free(r_hi.text);
    try std.testing.expectEqualStrings("\x80\xffok", r_hi.text);
}

test "cleanTtyOutput handles alt-screen transitions, cross-poll exits, UTF-8 backspace, and controls" {
    const alloc = std.testing.allocator;

    // Compound CSI ? 1;1049 h/l.
    const r_cmp = try cleanTtyOutput(alloc, "a\x1b[?1;1049hALT\x1b[?1;1049lb", 0);
    defer alloc.free(r_cmp.text);
    try std.testing.expectEqualStrings("ab", r_cmp.text);
    try std.testing.expect(!r_cmp.in_alt and r_cmp.omitted);

    // Enter+exit with no printable alt bytes -> omitted == false.
    const r_empty_alt = try cleanTtyOutput(alloc, "a\x1b[?1049h\x1b[?1049lb", 0);
    defer alloc.free(r_empty_alt.text);
    try std.testing.expectEqualStrings("ab", r_empty_alt.text);
    try std.testing.expect(!r_empty_alt.in_alt and !r_empty_alt.omitted);

    // Cross-poll alt-screen exit: ROW1\x1b[?1049lAFTER.
    const r_x1 = try cleanTtyOutput(alloc, "ROW1\x1b[?1049lAFTER", 0);
    defer alloc.free(r_x1.text);
    try std.testing.expectEqualStrings("AFTER", r_x1.text);
    try std.testing.expect(!r_x1.in_alt and r_x1.omitted and r_x1.clears == 0);

    // Cross-poll alt-screen exit: 2 alt clears + ?1049l + 100 normal lines.
    var alt_mix: std.ArrayList(u8) = .empty;
    defer alt_mix.deinit(alloc);
    var alt_exp: std.ArrayList(u8) = .empty;
    defer alt_exp.deinit(alloc);
    try alt_mix.appendSlice(alloc, "\x1b[2J\x1b[HF1\x1b[2J\x1b[HF2\x1b[?1049l");
    for (1..101) |i| {
        var lb: [16]u8 = undefined;
        const line = try std.mem.print(&lb, "N{d:0>3}\n", .{i});
        try alt_mix.appendSlice(alloc, line);
        try alt_exp.appendSlice(alloc, line);
    }
    const r_x2 = try cleanTtyOutput(alloc, alt_mix.items, 0);
    defer alloc.free(r_x2.text);
    try std.testing.expectEqualStrings(alt_exp.items, r_x2.text);
    try std.testing.expect(!r_x2.in_alt and r_x2.omitted and r_x2.clears == 0);

    // Clean cross-poll exit (nothing before ?1049l).
    const r_x3 = try cleanTtyOutput(alloc, "\x1b[?1049lAFTER", 0);
    defer alloc.free(r_x3.text);
    try std.testing.expectEqualStrings("AFTER", r_x3.text);
    try std.testing.expect(!r_x3.in_alt and !r_x3.omitted);

    // Duplicate exit after enter+exit must not wipe prior normal text.
    const r_x4 = try cleanTtyOutput(alloc, "before\x1b[?1049hALT\x1b[?1049l\x1b[?1049lafter", 0);
    defer alloc.free(r_x4.text);
    try std.testing.expectEqualStrings("beforeafter", r_x4.text);
    try std.testing.expect(!r_x4.in_alt and r_x4.omitted);

    // Compound cross-poll exit ?1049;47l.
    const r_x5 = try cleanTtyOutput(alloc, "ROW1\x1b[?1049;47lAFTER", 0);
    defer alloc.free(r_x5.text);
    try std.testing.expectEqualStrings("AFTER", r_x5.text);
    try std.testing.expect(!r_x5.in_alt and r_x5.omitted);

    // UTF-8 backspace and invalid UTF-8 backspace.
    const r_bs1 = try cleanTtyOutput(alloc, "a\xc3\xa9\x08b", 0);
    defer alloc.free(r_bs1.text);
    try std.testing.expectEqualStrings("ab", r_bs1.text);

    const r_bs2 = try cleanTtyOutput(alloc, "a\x80\x80\x08b", 0);
    defer alloc.free(r_bs2.text);
    try std.testing.expectEqualStrings("b", r_bs2.text);

    const r_bs3 = try cleanTtyOutput(alloc, "\x80\x80\x08", 0);
    defer alloc.free(r_bs3.text);
    try std.testing.expectEqualStrings("", r_bs3.text);

    const r_bs4 = try cleanTtyOutput(alloc, "a\n\x08b", 0);
    defer alloc.free(r_bs4.text);
    try std.testing.expectEqualStrings("a\nb", r_bs4.text);

    // C0/DEL dropped (except \t, \n); invalid UTF-8 0xff preserved.
    const r_ctl = try cleanTtyOutput(alloc, "\x00\x01\x07\x09\x0a\x0b\x0c\x0e\x1fA\x7f", 0);
    defer alloc.free(r_ctl.text);
    try std.testing.expectEqualStrings("\t\nA", r_ctl.text);

    const r_ff = try cleanTtyOutput(alloc, "hi\xff!", 0);
    defer alloc.free(r_ff.text);
    try std.testing.expectEqualStrings("hi\xff!", r_ff.text);

    // Allocation failure safety.
    const H = struct {
        fn run(a: Allocator) !void {
            const sample = "hello\x1b[32mworld\x1b[0m\x1b[2J\x1b[?1049hALT\x1b[?1049l10%\r20%\r\x1b[Jdone\n\x1b[3";
            const res = try cleanTtyOutput(a, sample, 4096);
            a.free(res.text);
        }
    };
    try std.testing.checkAllAllocationFailures(alloc, H.run, .{});
}

test "cleanTtyOutput exhaustive split-at-every-offset property" {
    const H = struct {
        fn expectClean(text: []const u8) !void {
            for (text) |b| {
                if (b == 0x7f or (b < 0x20 and b != '\t' and b != '\n')) return error.TestUnexpectedResult;
            }
        }

        fn appendGeneral(rng: std.Random, buf: *std.ArrayList(u8), alloc: Allocator) !void {
            const tokens = [_][]const u8{
                "a",            "Z",               "\t",           "\n",
                "\r",           "\x08",            "\x07",         "\x00",
                "\x0b",         "\x0c",            "\x0e",         "\x7f",
                "\xc3\xa9",     "\xff",            "\x1b[0m",      "\x1b[32m",
                "\x1b[K",       "\x1b[1K",         "\x1b[2K",      "\x1b[3K",
                "\x1b[J",       "\x1b[0J",         "\x1b[2J",      "\x1b[3J",
                "\x1b[H",       "\x1b[1;1H",       "\x1b[2;3H",    "\x1b[1A",
                "\x1b[2F",      "\x1b[?1049h",     "\x1b[?1049l",  "\x1b[?1;47h",
                "\x1b]0;t\x07", "\x1b]8;;u\x1b\\", "\x1bPd\x1b\\", "\x1bXs\x1b\\",
                "\x1b^p\x1b\\", "\x1b_a\x1b\\",    "\x1b7",        "\x1bc",
                "\x1b(B",       "\x1b[",           "\x1b",         "\x1b\x80",
            };
            const n = rng.intRangeAtMost(usize, 0, 12);
            for (0..n) |_| try buf.appendSlice(alloc, tokens[rng.uintLessThan(usize, tokens.len)]);
        }

        fn appendPure(rng: std.Random, buf: *std.ArrayList(u8), alloc: Allocator) !void {
            const tokens = [_][]const u8{
                "a",                "bc",             "\t",             "\n",
                "\x00",             "\x07",           "\x0b",           "\x0c",
                "\x0e",             "\x7f",           "\x1b[0m",        "\x1b[1;32m",
                "\x1b[38;5;196m",   "\x1b[2C",        "\x1b[?25h",      "\x1b]0;ti\x07",
                "\x1b]133;A\x1b\\", "\x1bPdcs\x1b\\", "\x1bXsos\x1b\\", "\x1b^pm\x1b\\",
                "\x1b_apc\x1b\\",   "\x1b7",          "\x1b8",          "\x1b(B",
            };
            const n = rng.intRangeAtMost(usize, 0, 12);
            for (0..n) |_| try buf.appendSlice(alloc, tokens[rng.uintLessThan(usize, tokens.len)]);
        }
    };

    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7710_1001);
    const rng = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);

    // 512 general random sequences: every 2-way split + 4 3-way splits.
    for (0..512) |_| {
        buf.clearRetainingCapacity();
        try H.appendGeneral(rng, &buf, alloc);
        const input = buf.items;
        const full = try cleanTtyOutput(alloc, input, 0);
        defer alloc.free(full.text);
        try H.expectClean(full.text);
        try std.testing.expectEqual(@as(usize, 0), full.tail);

        for (0..input.len + 1) |k| {
            const r1 = try cleanTtyOutput(alloc, input[0..k], k);
            defer alloc.free(r1.text);
            try std.testing.expect(r1.tail <= k);
            try H.expectClean(r1.text);
            const r2 = try cleanTtyOutput(alloc, input[k - r1.tail ..], 0);
            defer alloc.free(r2.text);
            try std.testing.expectEqual(@as(usize, 0), r2.tail);
            try H.expectClean(r2.text);
        }

        for (0..4) |_| {
            const a = rng.intRangeAtMost(usize, 0, input.len);
            const b = rng.intRangeAtMost(usize, 0, input.len);
            const k1, const k2 = .{ @min(a, b), @max(a, b) };
            const r1 = try cleanTtyOutput(alloc, input[0..k1], k1);
            defer alloc.free(r1.text);
            const s1 = k1 - r1.tail;
            const r2 = try cleanTtyOutput(alloc, input[s1..k2], k2 - s1);
            defer alloc.free(r2.text);
            const s2 = k2 - r2.tail;
            const r3 = try cleanTtyOutput(alloc, input[s2..], 0);
            defer alloc.free(r3.text);
            try H.expectClean(r1.text);
            try H.expectClean(r2.text);
            try H.expectClean(r3.text);
        }
    }

    // 256 pure escape+text sequences: exact concat equality across every 2-way split and 3-way splits.
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (0..256) |_| {
        buf.clearRetainingCapacity();
        try H.appendPure(rng, &buf, alloc);
        const input = buf.items;
        try std.testing.expect(input.len <= 4096);
        const full = try cleanTtyOutput(alloc, input, 0);
        defer alloc.free(full.text);
        try H.expectClean(full.text);

        for (0..input.len + 1) |k| {
            const r1 = try cleanTtyOutput(alloc, input[0..k], k);
            defer alloc.free(r1.text);
            const r2 = try cleanTtyOutput(alloc, input[k - r1.tail ..], 0);
            defer alloc.free(r2.text);
            joined.clearRetainingCapacity();
            try joined.appendSlice(alloc, r1.text);
            try joined.appendSlice(alloc, r2.text);
            try std.testing.expectEqualStrings(full.text, joined.items);
        }

        for (0..4) |_| {
            const a = rng.intRangeAtMost(usize, 0, input.len);
            const b = rng.intRangeAtMost(usize, 0, input.len);
            const k1, const k2 = .{ @min(a, b), @max(a, b) };
            const r1 = try cleanTtyOutput(alloc, input[0..k1], k1);
            defer alloc.free(r1.text);
            const s1 = k1 - r1.tail;
            const r2 = try cleanTtyOutput(alloc, input[s1..k2], k2 - s1);
            defer alloc.free(r2.text);
            const s2 = k2 - r2.tail;
            const r3 = try cleanTtyOutput(alloc, input[s2..], 0);
            defer alloc.free(r3.text);
            joined.clearRetainingCapacity();
            try joined.appendSlice(alloc, r1.text);
            try joined.appendSlice(alloc, r2.text);
            try joined.appendSlice(alloc, r3.text);
            try std.testing.expectEqualStrings(full.text, joined.items);
        }
    }
}

test "tty_output_clean preserves control-byte and tail invariants on fuzzed bytes" {
    const buffer_bytes: usize = 4096;
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tty_output_clean, buffer_bytes);
    const H = struct {
        fn expectClean(text: []const u8) !void {
            for (text) |b| {
                if (b == 0x7f or (b < 0x20 and b != '\t' and b != '\n')) return error.TestUnexpectedResult;
            }
        }

        fn fuzz(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            var buf: [buffer_bytes]u8 = undefined;
            const len: usize = @intCast(smith.slice(&buf));
            const data = buf[0..len];
            const max_tail: usize = smith.valueRangeAtMost(u16, 0, @intCast(buffer_bytes));
            const split: usize = smith.valueRangeAtMost(u16, 0, @intCast(len));

            const full = try cleanTtyOutput(alloc, data, max_tail);
            defer alloc.free(full.text);
            try std.testing.expect(full.tail <= @min(data.len, max_tail));
            try expectClean(full.text);

            const p1 = try cleanTtyOutput(alloc, data[0..split], max_tail);
            defer alloc.free(p1.text);
            try std.testing.expect(p1.tail <= @min(split, max_tail));
            try expectClean(p1.text);

            const p2 = try cleanTtyOutput(alloc, data[split - p1.tail ..], 0);
            defer alloc.free(p2.text);
            try std.testing.expectEqual(@as(usize, 0), p2.tail);
            try expectClean(p2.text);
        }
    };
    try std.testing.fuzz({}, H.fuzz, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b",
            "\x1b[32mhello\x1b[0m\n",
            "line1\nline2\x1b[1A\r\x1b[Jnew1\nnew2",
            "ROW1\x1b[2J\x1b[HF1\x1b[?1049lAFTER",
            "before\x1b[?1;1049hALT\x1b[?1049l\x1b[?1049lafter",
            "\x1b]0;title\x07\x1bPdcs\x1b\\\x1bXsos\x1b\\\x1b^pm\x1b\\\x1b_apc\x1b\\",
            "\x1b[99999999999999999999999Aa\xc3\xa9\x08\x80\x08\x1b\xff\x1bc",
        }) ++ @import("fuzz_corpus").tty_output_clean.*),
    });
}

test "cleanTtyOutput reports saw_alt across plain, enter, exit, and enter+exit inputs" {
    const alloc = std.testing.allocator;

    const r_plain = try cleanTtyOutput(alloc, "plain text\n", 0);
    defer alloc.free(r_plain.text);
    try std.testing.expect(!r_plain.saw_alt and !r_plain.in_alt);

    const r_color = try cleanTtyOutput(alloc, "\x1b[32mgreen\x1b[0m\n", 0);
    defer alloc.free(r_color.text);
    try std.testing.expect(!r_color.saw_alt and !r_color.in_alt);

    const r_enter = try cleanTtyOutput(alloc, "\x1b[?1049hBODY", 0);
    defer alloc.free(r_enter.text);
    try std.testing.expect(r_enter.saw_alt and r_enter.in_alt);

    const r_exit = try cleanTtyOutput(alloc, "\x1b[?1049lAFTER", 0);
    defer alloc.free(r_exit.text);
    try std.testing.expect(r_exit.saw_alt and !r_exit.in_alt);

    const r_both = try cleanTtyOutput(alloc, "before\x1b[?1049hALT\x1b[?1049lafter", 0);
    defer alloc.free(r_both.text);
    try std.testing.expect(r_both.saw_alt and !r_both.in_alt);
}

test "cleanTtyOutput bounds CSI n A backward scans while preserving line boundaries" {
    const alloc = std.testing.allocator;
    var prefix: [4097]u8 = undefined;
    @memset(prefix[0..4096], 'a');
    prefix[4096] = '\n';

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    try input.appendSlice(alloc, &prefix);
    for (0..400) |_| try input.appendSlice(alloc, "\x1b[64A\n");
    try input.appendSlice(alloc, "END");

    const r = try cleanTtyOutput(alloc, input.items, 0);
    defer alloc.free(r.text);
    try std.testing.expect(std.mem.startsWith(u8, r.text, &prefix));
    try std.testing.expect(std.mem.endsWith(u8, r.text, "END"));
}

test "resolveTimedOutWait preserves terminal outcomes and maps unresolved waits" {
    const S = managed_execution.SnapshotState;
    try std.testing.expectEqual(S{ .completed = .{ .signal = 9 } }, resolveTimedOutWait(.{ .completed = .{ .signal = 9 } }, null));
    try std.testing.expectEqual(S{ .completed = .{ .exit_code = 124 } }, resolveTimedOutWait(.{ .completed = .{ .exit_code = 124 } }, null));
    try std.testing.expectEqual(S{ .completed = .finished }, resolveTimedOutWait(.{ .completed = .finished }, null));
    try std.testing.expectEqual(S{ .stopped = .{ .signal = 15 } }, resolveTimedOutWait(.{ .stopped = .{ .signal = 15 } }, null));
    try std.testing.expectEqual(S.lost, resolveTimedOutWait(.lost, null));
    try std.testing.expectEqual(S{ .stopped = null }, resolveTimedOutWait(.running, null));
    try std.testing.expectEqual(S{ .stopped = null }, resolveTimedOutWait(null, null));

    for (std.enums.values(contracts.StructuredErrorCode)) |code| {
        const expected: S = switch (code) {
            .session_lost, .session_not_found => .lost,
            else => .{ .stopped = null },
        };
        try std.testing.expectEqual(expected, resolveTimedOutWait(null, code));
    }

    const outcomes = [_]contracts.ReturnOutcome{ .started, .condition_met, .safety_ceiling, .cancelled, .{ .exited = 7 }, .{ .signal = 9 } };
    for (std.enums.values(contracts.Lifecycle)) |lifecycle| {
        for (outcomes) |outcome| {
            const snap = snapshotState(.{
                .session_id = "t",
                .lifecycle = lifecycle,
                .attention = .{},
                .backend = .native,
                .timed_out = true,
                .output_cursor = .{ .segment = 0, .offset = 0 },
                .screen_recovery = .{ .unavailable = .missing },
            }, outcome);
            const resolved = resolveTimedOutWait(snap, null);
            try std.testing.expect(resolved != .running);
            if (snap != .running) try std.testing.expectEqual(snap, resolved);
        }
    }
}

test "finalizeObservedState never leaves a timed-out session running" {
    const S = managed_execution.SnapshotState;
    try std.testing.expectEqual(S.running, finalizeObservedState(.running, .running, false));
    try std.testing.expectEqual(S{ .stopped = null }, finalizeObservedState(.running, .running, true));
    try std.testing.expectEqual(S{ .completed = .{ .signal = 9 } }, finalizeObservedState(.running, .{ .completed = .{ .signal = 9 } }, true));
    try std.testing.expectEqual(S{ .completed = .{ .exit_code = 1 } }, finalizeObservedState(.{ .completed = .finished }, .{ .completed = .{ .exit_code = 1 } }, true));
    try std.testing.expectEqual(S{ .completed = .{ .signal = 9 } }, finalizeObservedState(.{ .completed = .{ .signal = 9 } }, .{ .completed = .finished }, true));
    try std.testing.expectEqual(S.lost, finalizeObservedState(.lost, .{ .completed = .{ .exit_code = 0 } }, true));
    try std.testing.expectEqual(S{ .stopped = null }, finalizeObservedState(.{ .stopped = null }, .{ .completed = .{ .exit_code = 0 } }, true));
}

const MockObserve = struct {
    const Page = struct {
        start: contracts.RawCursor,
        end: contracts.RawCursor,
        output: []const u8,
        lifecycle: contracts.Lifecycle,
        output_cursor: contracts.RawCursor,
        alt: bool = false,
        raw_range_null: bool = false,
    };

    const Script = struct {
        inspect_lifecycle: contracts.Lifecycle = .running,
        inspect_cursor: contracts.RawCursor,
        inspect_alt: bool = false,
        inspect_unread: ?contracts.RawRange = null,
        pages: []const Page,
        wait_outcome: contracts.ReturnOutcome = .{ .exited = 0 },
    };

    var active: ?*const Script = null;
    var read_calls: usize = 0;
    var screen_calls: usize = 0;
    var wait_calls: usize = 0;

    fn install(script: *const Script) void {
        active = script;
        read_calls = 0;
        screen_calls = 0;
        wait_calls = 0;
    }

    fn clear() void {
        active = null;
    }

    fn ctx(alloc: Allocator) Context {
        return .{
            .alloc = alloc,
            .lifecycle_allocator = alloc,
            .terminal_client = @ptrFromInt(@alignOf(client.Runtime)),
            .managed_runtime = @ptrFromInt(@alignOf(managed_execution.Runtime)),
            .owner = @ptrFromInt(@alignOf(session_child_store.SessionChildCapability)),
            .durable_session_id = "sess-1",
            .workspace_root = "/workspace",
            .transport_role = .headless,
            .max_output_bytes = 64 * 1024,
        };
    }

    fn makeAuth(alloc: Allocator) !operation.OwnedAuthorityClaim {
        return operation.ownAuthorityClaim(alloc, .{
            .principal = .{
                .profile_user = "test-user",
                .durable_session_id = "sess-1",
                .workspace_root = "/workspace",
                .cwd = "/workspace",
                .transport_role = .headless,
                .backend = .native,
            },
            .actor = .agent,
            .generation = .{ .value = 1 },
            .proof = .{ .bytes = @splat(1) },
        }, .full());
    }

    fn facts(
        lifecycle: contracts.Lifecycle,
        cursor: contracts.RawCursor,
        alt: bool,
        unread: ?contracts.RawRange,
    ) contracts.SessionFacts {
        return .{
            .session_id = "term-1",
            .lifecycle = lifecycle,
            .attention = .{},
            .backend = .native,
            .alternate_screen = alt,
            .output_cursor = cursor,
            .unread_range = unread,
            .screen_recovery = .{ .unavailable = .missing },
        };
    }

    fn lastFacts(s: *const Script) contracts.SessionFacts {
        if (read_calls > 0) {
            const p = s.pages[read_calls - 1];
            return facts(p.lifecycle, p.output_cursor, p.alt, null);
        }
        return facts(s.inspect_lifecycle, s.inspect_cursor, s.inspect_alt, s.inspect_unread);
    }

    fn run(alloc: Allocator, request: contracts.ActionRequest) !contracts.OwnedResult {
        const s = active.?;
        return switch (request) {
            .inspect => contracts.OwnedResult.init(alloc, .{ .success = .{ .inspect = .{
                .session = facts(s.inspect_lifecycle, s.inspect_cursor, s.inspect_alt, s.inspect_unread),
                .shell = "/bin/sh",
                .cwd = "/workspace",
                .command = "cmd",
            } } }),
            .read => blk: {
                if (read_calls >= s.pages.len) return error.TestUnexpectedResult;
                const p = s.pages[read_calls];
                const res = try contracts.OwnedResult.init(alloc, .{ .success = .{ .read = .{
                    .session = facts(p.lifecycle, p.output_cursor, p.alt, null),
                    .output = p.output,
                    .raw_range = if (p.raw_range_null) null else .{ .start = p.start, .end = p.end },
                } } });
                read_calls += 1;
                break :blk res;
            },
            .wait => blk: {
                const res = try contracts.OwnedResult.init(alloc, .{ .success = .{ .wait = .{
                    .session = lastFacts(s),
                    .outcome = s.wait_outcome,
                } } });
                wait_calls += 1;
                break :blk res;
            },
            .screen => blk: {
                const cells = [_]contracts.RenderCell{.{ .kind = .single, .text = "S" }};
                const res = try contracts.OwnedResult.init(alloc, .{ .success = .{ .screen = .{
                    .session = lastFacts(s),
                    .snapshot = .{
                        .dimensions = .{ .rows = 1, .columns = 1 },
                        .cursor = .{ .row = 0, .column = 0 },
                        .cells = &cells,
                    },
                } } });
                screen_calls += 1;
                break :blk res;
            },
            else => error.TestUnexpectedResult,
        };
    }
};

test "observe drains full multi-page exit burst past frozen inspect target and tracks final alt screen" {
    const alloc = std.testing.allocator;
    defer MockObserve.clear();
    const total: usize = 150 * 1024;
    const p1_end: usize = 64 * 1024;
    const p2_end: usize = 128 * 1024;
    const payload = try alloc.alloc(u8, total);
    defer alloc.free(payload);
    for (payload, 0..) |*b, i| b.* = 'A' + @as(u8, @intCast((i * 7 + 3) % 26));

    // Final page alternate_screen = false after inspect/intermediate true.
    const pages_normal = [_]MockObserve.Page{
        .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = p1_end }, .output = payload[0..p1_end], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = total }, .alt = true },
        .{ .start = .{ .segment = 1, .offset = p1_end }, .end = .{ .segment = 1, .offset = p2_end }, .output = payload[p1_end..p2_end], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = total }, .alt = true },
        .{ .start = .{ .segment = 1, .offset = p2_end }, .end = .{ .segment = 1, .offset = total }, .output = payload[p2_end..total], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = total }, .alt = false },
    };
    const script_normal: MockObserve.Script = .{
        .inspect_lifecycle = .running,
        .inspect_cursor = .{ .segment = 1, .offset = 100 },
        .inspect_alt = true,
        .pages = &pages_normal,
    };
    MockObserve.install(&script_normal);
    var obs = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = 1, .offset = 0 });
    defer obs.deinit(alloc);
    try std.testing.expectEqual(total, obs.replay_output.len);
    try std.testing.expectEqualSlices(u8, payload, obs.replay_output);
    try std.testing.expectEqualSlices(u8, payload, obs.output);
    try std.testing.expectEqual(managed_execution.TtyCursor{ .segment = 1, .offset = total }, obs.next_cursor);
    try std.testing.expectEqual(managed_execution.SnapshotState{ .completed = .{ .exit_code = 0 } }, obs.state);
    try std.testing.expectEqual(@as(usize, 3), MockObserve.read_calls);
    try std.testing.expectEqual(@as(usize, 0), MockObserve.screen_calls);
    try std.testing.expect(!obs.output_truncated);

    // Final page alternate_screen = true after inspect/intermediate false.
    const pages_alt = [_]MockObserve.Page{
        .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = p1_end }, .output = payload[0..p1_end], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = total }, .alt = false },
        .{ .start = .{ .segment = 1, .offset = p1_end }, .end = .{ .segment = 1, .offset = p2_end }, .output = payload[p1_end..p2_end], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = total }, .alt = false },
        .{ .start = .{ .segment = 1, .offset = p2_end }, .end = .{ .segment = 1, .offset = total }, .output = payload[p2_end..total], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = total }, .alt = true },
    };
    const script_alt: MockObserve.Script = .{
        .inspect_lifecycle = .running,
        .inspect_cursor = .{ .segment = 1, .offset = 100 },
        .inspect_alt = false,
        .pages = &pages_alt,
    };
    MockObserve.install(&script_alt);
    var obs_alt = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = 1, .offset = 0 });
    defer obs_alt.deinit(alloc);
    try std.testing.expectEqual(total, obs_alt.replay_output.len);
    try std.testing.expectEqual(managed_execution.TtyCursor{ .segment = 1, .offset = total }, obs_alt.next_cursor);
    try std.testing.expectEqual(@as(usize, 1), MockObserve.screen_calls);
    try std.testing.expect(obs_alt.output_truncated);
    try std.testing.expectEqualStrings("S", obs_alt.output);
}

test "observe drains cross-segment exit burst and stopped or lost transitions" {
    const alloc = std.testing.allocator;
    defer MockObserve.clear();

    var seg1: [1000]u8 = undefined;
    @memset(&seg1, 'x');
    var seg2: [500]u8 = undefined;
    @memset(&seg2, 'y');
    const cross_pages = [_]MockObserve.Page{
        .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = 1000 }, .output = &seg1, .lifecycle = .exited, .output_cursor = .{ .segment = 2, .offset = 500 } },
        .{ .start = .{ .segment = 2, .offset = 0 }, .end = .{ .segment = 2, .offset = 500 }, .output = &seg2, .lifecycle = .exited, .output_cursor = .{ .segment = 2, .offset = 500 } },
    };
    const cross_script: MockObserve.Script = .{
        .inspect_cursor = .{ .segment = 1, .offset = 100 },
        .pages = &cross_pages,
    };
    MockObserve.install(&cross_script);
    var cross = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = 1, .offset = 0 });
    defer cross.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1500), cross.replay_output.len);
    try std.testing.expectEqualSlices(u8, &seg1, cross.replay_output[0..1000]);
    try std.testing.expectEqualSlices(u8, &seg2, cross.replay_output[1000..1500]);
    try std.testing.expectEqual(managed_execution.TtyCursor{ .segment = 2, .offset = 500 }, cross.next_cursor);
    try std.testing.expectEqual(@as(usize, 2), MockObserve.read_calls);

    const cases = [_]struct { lc: contracts.Lifecycle, state: managed_execution.SnapshotState }{
        .{ .lc = .closed, .state = .{ .stopped = null } },
        .{ .lc = .lost, .state = .lost },
    };
    for (cases) |c| {
        const pages = [_]MockObserve.Page{
            .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = 100 }, .output = seg1[0..100], .lifecycle = c.lc, .output_cursor = .{ .segment = 1, .offset = 250 } },
            .{ .start = .{ .segment = 1, .offset = 100 }, .end = .{ .segment = 1, .offset = 250 }, .output = seg2[0..150], .lifecycle = c.lc, .output_cursor = .{ .segment = 1, .offset = 250 } },
        };
        const script: MockObserve.Script = .{
            .inspect_cursor = .{ .segment = 1, .offset = 50 },
            .pages = &pages,
        };
        MockObserve.install(&script);
        var obs = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = 1, .offset = 0 });
        defer obs.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 250), obs.replay_output.len);
        try std.testing.expectEqual(managed_execution.TtyCursor{ .segment = 1, .offset = 250 }, obs.next_cursor);
        try std.testing.expectEqual(c.state, obs.state);
        try std.testing.expectEqual(@as(usize, 2), MockObserve.read_calls);
        try std.testing.expectEqual(@as(usize, 0), MockObserve.wait_calls);
    }

    // Mid-drain gap skip (raw_range == null) advances directly to output_cursor without looping.
    const gap_pages = [_]MockObserve.Page{
        .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = 100 }, .output = seg1[0..100], .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = 500 } },
        .{ .start = .{ .segment = 1, .offset = 500 }, .end = .{ .segment = 1, .offset = 500 }, .output = "", .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = 500 }, .raw_range_null = true },
    };
    const gap_script: MockObserve.Script = .{ .inspect_cursor = .{ .segment = 1, .offset = 50 }, .pages = &gap_pages };
    MockObserve.install(&gap_script);
    var gap_obs = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = 1, .offset = 0 });
    defer gap_obs.deinit(alloc);
    try std.testing.expectEqual(managed_execution.TtyCursor{ .segment = 1, .offset = 500 }, gap_obs.next_cursor);
    try std.testing.expectEqual(@as(usize, 2), MockObserve.read_calls);
}

test "observe keeps target frozen for a live running producer" {
    const alloc = std.testing.allocator;
    defer MockObserve.clear();
    const page_len: usize = 64 * 1024;
    const page = try alloc.alloc(u8, page_len);
    defer alloc.free(page);
    @memset(page, 'z');

    const pages = [_]MockObserve.Page{
        .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = page_len }, .output = page, .lifecycle = .running, .output_cursor = .{ .segment = 1, .offset = 200 * 1024 } },
        .{ .start = .{ .segment = 1, .offset = page_len }, .end = .{ .segment = 1, .offset = 2 * page_len }, .output = page, .lifecycle = .running, .output_cursor = .{ .segment = 1, .offset = 200 * 1024 } },
    };
    const script: MockObserve.Script = .{
        .inspect_lifecycle = .running,
        .inspect_cursor = .{ .segment = 1, .offset = 100 },
        .pages = &pages,
    };
    MockObserve.install(&script);
    var obs = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = 1, .offset = 0 });
    defer obs.deinit(alloc);
    try std.testing.expectEqual(page_len, obs.replay_output.len);
    try std.testing.expectEqual(managed_execution.TtyCursor{ .segment = 1, .offset = page_len }, obs.next_cursor);
    try std.testing.expectEqual(managed_execution.SnapshotState.running, obs.state);
    try std.testing.expectEqual(@as(usize, 1), MockObserve.read_calls);
    try std.testing.expectEqual(@as(usize, 0), MockObserve.wait_calls);
}

test "observe does not leak on allocation failure during extra drain pages" {
    defer MockObserve.clear();
    const H = struct {
        fn run(a: Allocator, final_alt: bool) !void {
            const a64: [64]u8 = @splat('a');
            const b64: [64]u8 = @splat('b');
            const c64: [64]u8 = @splat('c');
            const pages = [_]MockObserve.Page{
                .{ .start = .{ .segment = 1, .offset = 0 }, .end = .{ .segment = 1, .offset = 64 }, .output = &a64, .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = 192 }, .alt = false },
                .{ .start = .{ .segment = 1, .offset = 64 }, .end = .{ .segment = 1, .offset = 128 }, .output = &b64, .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = 192 }, .alt = false },
                .{ .start = .{ .segment = 1, .offset = 128 }, .end = .{ .segment = 1, .offset = 192 }, .output = &c64, .lifecycle = .exited, .output_cursor = .{ .segment = 1, .offset = 192 }, .alt = final_alt },
            };
            const script: MockObserve.Script = .{
                .inspect_cursor = .{ .segment = 1, .offset = 16 },
                .pages = &pages,
            };
            MockObserve.install(&script);
            var obs = observe(MockObserve.ctx(a), "term-1", .running, .{ .segment = 1, .offset = 0 }) catch |err| {
                // `renderScreenText` uses `std.Io.Writer.Allocating`, which surfaces OOM as `WriteFailed`.
                return if (final_alt and err == error.WriteFailed) error.OutOfMemory else err;
            };
            obs.deinit(a);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, H.run, .{false});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, H.run, .{true});
}

test "tty_observe_drain drains remaining pages on terminal transition without chasing live output" {
    const buffer_bytes: usize = 256;
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tty_observe_drain, buffer_bytes);
    const H = struct {
        const max_pages = 8;
        const max_page_len = 64;
        const stream_buf: [max_pages * max_page_len]u8 = blk: {
            var b: [max_pages * max_page_len]u8 = undefined;
            for (&b, 0..) |*c, i| c.* = 'A' + @as(u8, @intCast(i % 26));
            break :blk b;
        };

        fn next(data: []const u8, pos: *usize) u8 {
            if (pos.* >= data.len) return 0;
            const v = data[pos.*];
            pos.* += 1;
            return v;
        }

        fn fuzz(_: void, smith: *std.testing.Smith) !void {
            const alloc = std.testing.allocator;
            defer MockObserve.clear();
            var buf: [buffer_bytes]u8 = undefined;
            const len: usize = @intCast(smith.slice(&buf));
            const data = buf[0..len];
            var pos: usize = 0;

            const page_count: usize = next(data, &pos) % (max_pages + 1);
            const init_seg: u64 = 1 + (next(data, &pos) % 2);
            const init_off: u64 = next(data, &pos) % 16;
            const flags = next(data, &pos);
            const inspect_alt = (flags & 1) != 0;
            const exit_mode = next(data, &pos) % 4;
            const term_lc: contracts.Lifecycle = switch (exit_mode) {
                0 => .running,
                1 => .exited,
                2 => .closed,
                else => .lost,
            };
            const exit_at: usize = if (exit_mode == 0) page_count + 1 else next(data, &pos) % (page_count + 1);

            const start_cursor: contracts.RawCursor = .{ .segment = init_seg, .offset = init_off };
            var pages: [max_pages]MockObserve.Page = undefined;
            var seg = init_seg;
            var off = init_off;
            var total: usize = 0;
            for (0..page_count) |i| {
                const pb = next(data, &pos);
                if (i > 0 and (pb & 1) != 0) {
                    seg += 1;
                    off = 0;
                }
                const plen: usize = 1 + (next(data, &pos) % max_page_len);
                pages[i] = .{
                    .start = .{ .segment = seg, .offset = off },
                    .end = .{ .segment = seg, .offset = off + plen },
                    .output = stream_buf[total .. total + plen],
                    .lifecycle = .running,
                    .output_cursor = .{ .segment = seg, .offset = off + plen },
                    .alt = (pb & 2) != 0,
                };
                off += plen;
                total += plen;
            }
            const final_cursor = if (page_count == 0) start_cursor else pages[page_count - 1].end;

            var initial_target = start_cursor;
            if (page_count > 0) {
                if (exit_at == 0) {
                    initial_target = final_cursor;
                } else if ((flags & 2) == 0) {
                    const tp = next(data, &pos) % page_count;
                    const span = pages[tp].end.offset - pages[tp].start.offset;
                    initial_target = .{
                        .segment = pages[tp].start.segment,
                        .offset = pages[tp].start.offset + 1 + (next(data, &pos) % span),
                    };
                }
            }

            var pub_cursor = initial_target;
            for (0..page_count) |i| {
                const is_term = (i + 1) >= exit_at;
                pages[i].lifecycle = if (is_term) term_lc else .running;
                if (is_term) {
                    pub_cursor = final_cursor;
                } else {
                    if (contracts.compare_raw_cursors(pages[i].end, pub_cursor) == .gt) pub_cursor = pages[i].end;
                    const extra_idx = i + (next(data, &pos) % (page_count - i));
                    if (contracts.compare_raw_cursors(pages[extra_idx].end, pub_cursor) == .gt) pub_cursor = pages[extra_idx].end;
                }
                pages[i].output_cursor = pub_cursor;
            }

            const script: MockObserve.Script = .{
                .inspect_lifecycle = if (exit_at == 0) term_lc else .running,
                .inspect_cursor = initial_target,
                .inspect_alt = inspect_alt,
                .pages = pages[0..page_count],
            };
            MockObserve.install(&script);
            var obs = try observe(MockObserve.ctx(alloc), "term-1", .running, .{ .segment = init_seg, .offset = init_off });
            defer obs.deinit(alloc);

            const nc: contracts.RawCursor = .{ .segment = obs.next_cursor.segment, .offset = obs.next_cursor.offset };
            if (obs.state != .running) {
                try std.testing.expectEqual(final_cursor, nc);
                try std.testing.expectEqualSlices(u8, stream_buf[0..total], obs.replay_output);
                try std.testing.expectEqual(page_count, MockObserve.read_calls);
                if (total > 0) {
                    const exp_alt = pages[page_count - 1].alt;
                    try std.testing.expectEqual(exp_alt, MockObserve.screen_calls == 1);
                    try std.testing.expectEqual(exp_alt, obs.output_truncated);
                } else {
                    try std.testing.expectEqual(@as(usize, 0), MockObserve.screen_calls);
                    try std.testing.expect(!obs.output_truncated);
                }
            } else {
                try std.testing.expect(contracts.compare_raw_cursors(nc, initial_target) != .lt);
                var exp_reads: usize = 0;
                var exp_len: usize = 0;
                var exp_alt = inspect_alt;
                var cur = start_cursor;
                while (exp_reads < page_count and contracts.compare_raw_cursors(cur, initial_target) == .lt) : (exp_reads += 1) {
                    exp_len += pages[exp_reads].output.len;
                    cur = pages[exp_reads].end;
                    if (std.meta.eql(pages[exp_reads].end, pages[exp_reads].output_cursor)) exp_alt = pages[exp_reads].alt;
                }
                try std.testing.expectEqual(exp_reads, MockObserve.read_calls);
                try std.testing.expectEqual(cur, nc);
                try std.testing.expectEqualSlices(u8, stream_buf[0..exp_len], obs.replay_output);
                if (exp_len > 0) {
                    try std.testing.expectEqual(exp_alt, MockObserve.screen_calls == 1);
                    try std.testing.expectEqual(exp_alt, obs.output_truncated);
                } else {
                    try std.testing.expectEqual(@as(usize, 0), MockObserve.screen_calls);
                    try std.testing.expect(!obs.output_truncated);
                }
            }
        }
    };
    try std.testing.fuzz({}, H.fuzz, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x03\x00\x00\x00\x01\x01\x02\x20\x01\x20\x00\x20\x00\x00",
            "\x04\x01\x05\x01\x02\x02\x00\x10\x03\x10\x01\x10\x00\x10\x01\x00",
            "\x03\x00\x00\x00\x00\x00\x00\x3f\x00\x3f\x00\x3f\x00\x00",
        }) ++ @import("fuzz_corpus").tty_observe_drain.*),
    });
}
