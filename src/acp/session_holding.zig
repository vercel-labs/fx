//! Which connections hold and lead each ACP session: the membership list and the holder count,
//! the last holder, and the close and leave steps that follow from them. `server.zig` re-exports
//! these names, so its callers keep their spelling.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../core/shared/io.zig");
const prompt_test_controls = @import("../protocol/libfx/prompt_test_controls.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const prompt_line = @import("../protocol/libfx/prompt_line.zig");
const server = @import("server.zig");

/// The record of the main client, with a hold that the caller drops with `Member.drop` after its
/// last read. Takes `audience_mutex`, so the caller must not hold it already.
pub fn holdMain(session: *server.ActiveSessionState) *server.Member {
    var audience = server.lockAudience(session);
    defer audience.unlock();
    const main = server.mainLocked(session).?;
    main.hold();
    return main;
}

/// Closes `session`: stops its turns and answers what waits for them, joins its subagents, and
/// ends every member. Its last holder frees it. Every other session runs on
/// (`tests/tla/acp/AcpSessions.tla` OthersUntouched).
pub fn closeSession(state: *server.ServerState, session: *server.ActiveSessionState) void {
    prompt_test_controls.noteSessionClose();
    server.startClose(state, session);
    server.cancelAndReapPrompt(state, session);
    server.clearPendingLegacyUrls(session);
    server.disableSubagentHost(session);
    server.closeMembers(session);
    removeMembershipForSession(state, session);
}

/// Ends every membership this connection holds as `fx acp` exits. A session it left while another
/// member still leads stays open: only this membership goes. A session it left with no member closes
/// only when this connection holds it last (`releaseMembershipAt`), so of two connections whose
/// members both left it, one closes it and the other lets go.
pub fn closeAllSessions(state: *server.ServerState) void {
    while (state.memberships.items.len > 0) {
        const index = state.memberships.items.len - 1;
        const membership = state.memberships.items[index];
        switch (standing(membership)) {
            .follows => detachFollowerAt(state, index, .left),
            .led => closeSession(state, membership.session),
            .left => releaseMembershipAt(state, index, .left),
        }
    }
}

/// Whether this connection's end closes the session `membership` names: it leads the session, or it
/// has left, no member remains, nobody closed it, and this connection holds it last. A follow is not
/// closed here, and neither is a session another member leads or another holder closes.
pub fn endsSession(membership: server.Membership) bool {
    return switch (standing(membership)) {
        .led => true,
        .follows => false,
        .left => lastHolderOfEmpty(membership.session),
    };
}

/// Closes every open session where the connection holds one, before it
/// opens another.
pub fn closeSessionsBeforeOpen(state: *server.ServerState) void {
    if (server.holdsOneSession(state)) {
        while (server.firstSession(state)) |session| {
            server.startClose(state, session);
            server.cancelAndReapPrompt(state, session);
            server.stopSubagentsForSwitch(session);
            closeSession(state, session);
        }
    }
}

/// Takes the live member for `connection_id` out of the audience and makes its record gone.
/// The oldest remaining member becomes the main. Returns whether a member remains; with none,
/// the main stays the record of the member that left last. The caller holds `audience_mutex`.
pub fn removeMemberLocked(session: *server.ActiveSessionState, connection_id: server.ConnectionId) bool {
    for (session.members.items, 0..) |listed, index| {
        if (listed.connection_id != connection_id) continue;
        _ = session.members.orderedRemove(index);
        session.list_dirty = true;
        markMemberGone(listed);
        releaseLeftLocked(session, listed);
        break;
    }
    prompt_test_controls.noteMemberRemoved();
    markOwedRequests(session, connection_id);
    if (session.members.items.len == 0) return false;
    // Only where follow_supported holds can another member take the session.
    if (comptime !server.follow_supported) return false;
    clearWriterDrop(session);
    return true;
}

/// Drops the list's reference to a record that left. The last member to leave hands its reference
/// to `last_main`, so a kept turn can still read the main client. The caller holds `audience_mutex`.
pub fn releaseLeftLocked(session: *server.ActiveSessionState, left: *server.Member) void {
    if (session.members.items.len == 0) {
        session.last_main = left;
        return;
    }
    left.drop();
}

/// Marks `member` gone before its connection's frame ends, so nothing writes through its writer
/// after that. Takes `legacy_url_mutex`, so a completion that is being written finishes first.
pub fn markMemberGone(member: *server.Member) void {
    member.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer member.legacy_url_mutex.unlock(io_mod.getIo());
    member.gone = true;
}

/// Whether the record of `connection_id` is the session's only live member, so that its leave
/// leaves the session with no member. Takes `audience_mutex`.
pub fn isOnlyMember(session: *server.ActiveSessionState, connection_id: server.ConnectionId) bool {
    var audience = server.lockAudience(session);
    defer audience.unlock();
    return session.members.items.len == 1 and session.members.items[0].connection_id == connection_id;
}

/// A client leaves `session`: its input ended (`leave` is `.left`), or it closed the session (`.closed`).
/// Its record leaves the audience under `audience_mutex`. Returns whether a member remains. The caller
/// removes the session from its own lists, on its own thread.
pub fn leaveMember(state: *server.ServerState, session: *server.ActiveSessionState, leave: FollowerLeave) bool {
    // The leaver's waiting input is withdrawn only when another member remains to take the turn. A close
    // answers it, because the client is still there to read the answer; an ended input has no reader. The
    // last member's close leaves it to the session's close, which ends all work.
    const member = server.ownMember(state, session);
    var taken: prompt_line.Drained = .{};
    defer taken.deinit(member.alloc);
    // A client that joins before the one step below is a member when the leave decides, so the leaver's
    // input is withdrawn for it (`leave_window_hook` lets a test join there).
    if (comptime builtin.is_test) if (server.leave_window_hook) |hook| hook(session);
    const remains = leaveWithInput(member, session, leave, .others_remain, true, leave == .closed, &taken);
    server.finishFollowerWithdrawal(member, session, &taken, leave);
    return remains;
}

/// Which leaves take the leaver's waiting input with it.
pub const LeaveInputRule = enum {
    /// Only while another member remains (`leaveMember`).
    others_remain,
    /// On a close, or while another member remains (`detachFollowerAt`).
    close_or_others_remain,
};

/// Takes `member`'s record out of `session`'s audience, and its waiting input with it when `rule` says
/// so for the members at that moment. A leaver that leaves no member behind is the last member, and the
/// last member's input end keeps its queued prompts and steers, which run (src/protocol/spec/sh-fx.md
/// "Keeping turns after a disconnect"; `tests/tla/acp/AcpSessionStaysOpen.tla` LastInputEndKeepsQueue).
/// The decision, the removal and the take are one step for every other leave and every turn: the line
/// lock is held around the audience hold that decides and removes, and the steering runtime's lock is
/// taken inside that (line, audience, steering; see `session_write_mutex`). With `mark_ended`, an ended
/// input is recorded on the record before it leaves. The withdrawn input goes to `taken`, for
/// `finishFollowerWithdrawal`. Returns whether a member remains.
pub fn leaveWithInput(
    member: *server.Member,
    session: *server.ActiveSessionState,
    leave: FollowerLeave,
    rule: LeaveInputRule,
    mark_ended: bool,
    /// The caller closes the session when no member remains (`handleCloseSession`), so that answer is the
    /// decision to close.
    close_when_last: bool,
    taken: *prompt_line.Drained,
) bool {
    server.lockLine(session);
    var line_held = true;
    defer if (line_held) session.turn.waiting_prompts.unlock();
    var audience = server.lockAudience(session);
    defer audience.unlock();
    const listed = server.findMemberLocked(session, member.connection_id);
    const others = listed != null and session.members.items.len > 1;
    const withdraws = server.follow_supported and listed != null and switch (rule) {
        .others_remain => others,
        .close_or_others_remain => leave == .closed or others,
    };
    if (withdraws) takeLeaverInputLocked(member, session, taken);
    // A kept turn that is left with no member reads the record that left last (`mainLocked`), so its
    // input must already say that it has ended.
    if (mark_ended and leave == .left) {
        if (listed) |record| server.markInputEndedLocked(record);
    }
    const remains = removeMemberLocked(session, member.connection_id);
    if (close_when_last and !remains) session.close_decided = true;
    // The line goes first: the audience's unlock may write the list of clients.
    session.turn.waiting_prompts.unlock();
    line_held = false;
    return remains;
}

/// Moves `member`'s late steers and queued prompts out of the line, and its steers that the running
/// turn has not taken out of the steering runtime, into `taken`. Both moves allocate before they remove
/// anything, so a failure leaves that part of the input where it was, and it is traced. The caller holds
/// the line lock.
pub fn takeLeaverInputLocked(member: *server.Member, session: *server.ActiveSessionState, taken: *prompt_line.Drained) void {
    taken.* = session.turn.waiting_prompts.takeFromLocked(member.alloc, member.connection_id) catch |err| {
        debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=out_of_memory err={s}", .{ session.session_id, @errorName(err) });
        return;
    };
    session.turn.steering.takeRequestsFrom(member.alloc, member.connection_id, &taken.late) catch |err| {
        debug_trace.logf("acp", "event=waiting_input_kept session={s} reason=out_of_memory err={s}", .{ session.session_id, @errorName(err) });
    };
}

/// Answers each request that `leaver` still owes `session` and nobody has answered yet with `no_client`, and
/// drops the leaver's open copy of each permission question: the others keep the question.
pub fn markOwedRequests(session: *server.ActiveSessionState, leaver: server.ConnectionId) void {
    const io = io_mod.getIo();
    session.turn.outbound.mutex.lockUncancelable(io);
    defer session.turn.outbound.mutex.unlock(io);
    var pending = session.turn.outbound.pending.iterator();
    while (pending.next()) |entry| {
        if (entry.key_ptr.connection != leaver or entry.value_ptr.response != null) continue;
        if (entry.value_ptr.question != null) continue;
        entry.value_ptr.response = .{ .no_client = true };
    }
    server.dropOpenCopiesLocked(session, leaver);
    session.turn.outbound.cond.broadcast(io);
}

/// A new main has not failed, so the forwarding writer's drop flag, which a failed write
/// to the old main set, is cleared.
pub fn clearWriterDrop(session: *server.ActiveSessionState) void {
    const io = io_mod.getIo();
    session.client_writer.mutex.lockUncancelable(io);
    defer session.client_writer.mutex.unlock(io);
    session.client_writer.dropping = false;
}

/// How this connection stands in a session, read once under `audience_mutex`: `led` when its
/// record is the live main client, `follows` when another record is, and `left` when its record left.
pub const Standing = enum { led, follows, left };

pub fn standing(membership: server.Membership) Standing {
    var audience = server.lockAudience(membership.session);
    defer audience.unlock();
    if (membership.member.gone or membership.session.closed) return .left;
    if (server.mainLocked(membership.session) == membership.member) return .led;
    return .follows;
}

pub fn leadsMembership(membership: server.Membership) bool {
    return standing(membership) == .led;
}

/// The index of this connection's membership of the session `session_id` names, or null.
pub fn membershipIndex(state: *const server.ServerState, session_id: []const u8) ?usize {
    for (state.memberships.items, 0..) |membership, index| {
        if (std.mem.eql(u8, membership.session.session_id, session_id)) return index;
    }
    return null;
}

/// Whether this connection follows `session_id`: it has the session open, and another record leads it.
pub fn followsSession(state: *server.ServerState, session_id: []const u8) bool {
    const index = membershipIndex(state, session_id) orelse return false;
    return standing(state.memberships.items[index]) == .follows;
}

/// Adds `member` as this connection's membership of `session`, with a hold on the record. The
/// caller reserved room in `memberships`, and holds `audience_mutex` or owns a session not yet shared.
pub fn addMembershipLocked(state: *server.ServerState, session: *server.ActiveSessionState, member: *server.Member) void {
    member.hold();
    session.holders += 1;
    state.memberships.appendAssumeCapacity(.{ .session = session, .member = member });
}

/// Removes the membership at `index`: this connection stops having the session open. It drops the
/// membership's hold on the record, and frees the session when it is closed and this was its last
/// holder. Only this connection's reader thread calls it.
pub fn removeMembershipAt(state: *server.ServerState, index: usize) void {
    const session = state.memberships.items[index].session;
    var audience = server.lockAudience(session);
    const freed = lowerHoldersLocked(session);
    audience.unlock();
    finishRemovalAt(state, index, freed);
}

/// Lowers `session`'s holder count by the caller's hold, and returns whether the session is closed
/// and that was its last holder, so the caller frees it. The caller holds `audience_mutex`.
pub fn lowerHoldersLocked(session: *server.ActiveSessionState) bool {
    session.holders -= 1;
    return session.closed and session.holders == 0;
}

/// Takes the membership at `index` off this connection's list, after its hold was counted out
/// (`lowerHoldersLocked`), drops its hold on the record, and frees the session when `freed`.
pub fn finishRemovalAt(state: *server.ServerState, index: usize, freed: bool) void {
    const membership = state.memberships.orderedRemove(index);
    membership.member.drop();
    if (freed) server.destroySession(state, membership.session);
}

/// Removes this connection's membership of `session`, if it has one.
pub fn removeMembershipForSession(state: *server.ServerState, session: *server.ActiveSessionState) void {
    for (state.memberships.items, 0..) |membership, index| {
        if (membership.session == session) return removeMembershipAt(state, index);
    }
}

/// Forgets this connection's membership of `session_id`, if it has one.
pub fn forgetFollowing(state: *server.ServerState, session_id: []const u8) void {
    const index = membershipIndex(state, session_id) orelse return;
    removeMembershipAt(state, index);
}

/// Why a connection stops following a session. `closed`: it closed the session and
/// still hears its answers. `left`: its connection ended or its writes failed, so
/// it hears nothing more.
pub const FollowerLeave = enum { closed, left };

/// Ends `state`'s follow of `session_id`: its record leaves the session, and the input it still
/// has waiting is withdrawn, unless it is the last member and its input ended (`leaveWithInput`).
/// Its membership ends too.
pub fn detachFollower(state: *server.ServerState, session_id: []const u8, leave: FollowerLeave) void {
    // A follower can exist only where `follow_supported` holds.
    if (comptime !server.follow_supported) return;
    const index = membershipIndex(state, session_id) orelse return;
    detachFollowerAt(state, index, leave);
}

pub fn detachFollowerAt(state: *server.ServerState, index: usize, leave: FollowerLeave) void {
    const membership = state.memberships.items[index];
    debug_trace.logf("acp", "event=follower_detached session={s} reason={s}", .{
        membership.session.session_id,
        switch (leave) {
            .closed => "close",
            .left => "connection_end",
        },
    });
    if (leave == .closed) server.answerClosingTurn(state, membership.session);
    // The standing this connection read may be stale: whether its input leaves with it is decided by
    // the members at the leave. A record that a drop already took out has nothing left to withdraw.
    {
        const alloc = membership.member.alloc;
        var taken: prompt_line.Drained = .{};
        defer taken.deinit(alloc);
        _ = leaveWithInput(membership.member, membership.session, leave, .close_or_others_remain, false, false, &taken);
        server.finishFollowerWithdrawal(membership.member, membership.session, &taken, leave);
    }
    releaseMembershipAt(state, index, leave);
}

/// Ends this connection's membership of `session` after its record left the session's members.
pub fn releaseMembershipForSession(state: *server.ServerState, session: *server.ActiveSessionState, leave: FollowerLeave) void {
    for (state.memberships.items, 0..) |membership, index| {
        if (membership.session == session) return releaseMembershipAt(state, index, leave);
    }
}

/// Ends the membership at `index` after its record left the session's members. The last holder of a
/// session that has no member left and that nobody closed closes it, as `closeAllSessions` closes a
/// session its connection left with no member. Two clients that end at once can each see the other as
/// a member while they read their own standing, and each then only lets go of the session; the holder
/// count names one of them last, because each holder looks at it and lowers it in one step
/// (`keepIfLastHolder`). When the leaver's input ended (`left`),
/// the running turn runs to its end only when the leaver kept it or a client that keeps started it;
/// otherwise it stops. The queued prompts and steers run after it either way, and the session closes
/// when they end (src/protocol/spec/sh-fx.md "Keeping turns after a disconnect";
/// `tests/tla/acp/AcpSessionStaysOpen.tla` LastLeaveStopsUnkeptTurn and LastInputEndKeepsQueue). A
/// close stops all work, as every last close does (LastCloseEndsQueuedWork).
pub fn releaseMembershipAt(state: *server.ServerState, index: usize, leave: FollowerLeave) void {
    const membership = state.memberships.items[index];
    if (!keepIfLastHolder(state, index, .not_last, leave != .left)) return;
    debug_trace.logf("acp", "event=session_closed_by_last_holder session={s}", .{membership.session.session_id});
    if (leave == .left) {
        // Each call takes the line lock first, with no other lock of the session held. The stdio
        // connection's end loop has already decided, and traced, what its input end does with a
        // running turn, and its reap has ended the turn by the time it gets here, so only a running
        // turn is decided and traced, once for each input end.
        if (server.sessionPromptRunning(membership.session)) {
            const keeps = server.keepsTurns(membership.member) or server.runningTurnKeeps(membership.session);
            if (!keeps) server.handleCancel(membership.session, false);
            server.traceLastInputEnd(membership.session, membership.member.connection_id, keeps);
        }
        server.reapSessionPrompt(membership.session, true);
        // A client that joined during the wait keeps the session: this holder only lets go of it, and
        // that client's leave closes it later (`tests/tla/acp/AcpSessionStaysOpen.tla`
        // StaysOpenWhileMember, mutant-b-wait-no-recheck).
        if (!keepIfLastHolder(state, index, .joined_during_wait, true)) return;
    }
    prompt_test_controls.noteCloseDecided();
    closeSession(state, membership.session);
}

/// Whether the caller's hold is the last one on `session`, which nobody closed and which has no member
/// left. The caller holds `audience_mutex`.
pub fn lastHolderOfEmptyLocked(session: *const server.ActiveSessionState) bool {
    return !session.closed and session.holders == 1 and session.members.items.len == 0;
}

/// `lastHolderOfEmptyLocked` under `audience_mutex`. A look only: the answer can change once the
/// lock is let go, so a holder that closes or lets go on it decides in `keepIfLastHolder`.
pub fn lastHolderOfEmpty(session: *server.ActiveSessionState) bool {
    var audience = server.lockAudience(session);
    defer audience.unlock();
    return lastHolderOfEmptyLocked(session);
}

/// Why a holder looks at whether it holds a session last: as it leaves, or again after it waited
/// for the kept work, when a client may have joined meanwhile.
pub const HolderLook = enum { not_last, joined_during_wait };

/// Keeps this connection's hold on the session of the membership at `index`, and returns true, when
/// that hold is the last one on a session that nobody closed and that has no member left: the
/// caller then closes it. Otherwise it lets go of the membership and returns false. The look and the
/// lower holder count are one hold of `audience_mutex`, which a join also takes to list its member.
/// So of two holders that let go at once, the second sees the first one's hold gone and closes the
/// session (`tests/tla/acp/AcpSessionStaysOpen.tla` LastHolderCloses, mutant-b-stale-holders). The
/// caller holds no other lock of the session.
pub fn keepIfLastHolder(state: *server.ServerState, index: usize, look: HolderLook, decides: bool) bool {
    const session = state.memberships.items[index].session;
    var audience = server.lockAudience(session);
    if (lastHolderOfEmptyLocked(session)) {
        // A true answer that the caller closes on is the decision: from here no client joins.
        if (decides) session.close_decided = true;
        audience.unlock();
        return true;
    }
    if (look == .joined_during_wait) debug_trace.logf("acp", "event=session_kept_by_joiner session={s}", .{session.session_id});
    const freed = lowerHoldersLocked(session);
    audience.unlock();
    prompt_test_controls.noteHolderLetsGo();
    finishRemovalAt(state, index, freed);
    return false;
}
