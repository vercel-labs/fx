const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const suffix_shape = @import("suffix_shape.zig");

const Allocator = std.mem.Allocator;
const paste_start_marker = "\x1b[200~";
const paste_end_marker = "\x1b[201~";

pub const Owner = enum {
    none,
    composer,
    decision_prompt,
    question_freeform,
    approval_amendment,
    auth_code,
    /// The `/login` key field or a device sign-in. Its text goes to the key
    /// field when the paste ends; a device sign-in has no text field.
    auth_picker,
    /// A compact command menu, which draws in the composer's place and takes
    /// no text: the paste is counted, never kept, and dropped with a notice.
    compact_menu,
};

/// How long a paste may wait for its next read. A paste that waits longer has
/// lost its end marker, or its sender paused. Every owner's paste ends so
/// (`State.stalled`): one that kept waiting would take every later key, Esc
/// and Ctrl+C included, as paste bytes. What it still sends is dropped
/// (`LateRest`) until its late end marker or as long again with no bytes.
pub const paste_stall_ms: i64 = 1000;

/// Whether `owner` holds a secret, which the paste wipes when it ends.
fn holdsSecret(owner: Owner) bool {
    return owner == .auth_code or owner == .auth_picker;
}

/// What is left of a paste that a stall ended. Its sender may only have
/// paused, and the bytes it still sends must never run as keys: an Enter in
/// them would answer a prompt, approve an action, amend an approval, or send
/// the draft. So they are dropped and counted, up to the end of the delivery
/// that carries the paste's late end marker: the bytes after the marker in
/// that delivery came with the paste, as `Finish` says of a paste that did
/// not stall, such as the rest of a paste that held an end marker of its
/// own, or the terminal's next block of it (vercel-labs/fx/164). A new
/// paste, or `paste_stall_ms` with no bytes, ends the drop too, so a key
/// after a quiet gap is the person's. The caller still lets Esc and Ctrl+C
/// act as keys while it drops, so a person can always get out. In the
/// paste's next block, whose markers frame them as pasted (`inNextBlock`),
/// only an Esc or a Ctrl+C after a quiet gap acts (`cancelActs`). Its trace
/// has the count and the reason, never the text.
///
/// A decision's paste is the exception, over an approval, its amendment, or
/// a choice: a paste can pause in transit for any length of time, so no
/// quiet gap tells that it ended, and a digit or an Enter it sends late
/// would approve or choose (vercel-labs/fx/163, vercel-labs/fx/204). Its hold
/// never ends by a quiet gap, in any block, nor when its decision closes,
/// by a cancel key or from elsewhere: the paste's rest must answer no later
/// approval (vercel-labs/fx/177) and type no command into the composer
/// (vercel-labs/fx/181, vercel-labs/fx/219). It ends only at the end of the
/// delivery that carried its end marker, or with a new paste, whose text
/// goes to its owner as a paste. Esc and Ctrl+C still cancel, deny, or arm
/// the exit.
pub const LateRest = struct {
    /// The owner of the paste that stalled, or `.none` when nothing is dropped.
    owner: Owner = .none,
    /// The drop ends only at its end marker's delivery, never by a quiet gap.
    until_end_marker: bool = false,
    /// The end marker came: the drop ends with the delivery that carried it.
    end_marker_seen: bool = false,
    /// A start marker in the end marker's delivery opened the paste's next
    /// block. Its own markers frame it, so every byte up to its end marker
    /// is pasted, Esc and Ctrl+C included, on every owner.
    in_next_block: bool = false,
    /// A quiet stall passed before the first byte of the event the decoder
    /// makes now: an Esc or a Ctrl+C in it is the person's.
    event_after_gap: bool = false,
    /// A quiet stall passed before the last byte. When the decoder makes
    /// that byte the first of an event of its own, the event takes it.
    last_byte_after_gap: bool = false,
    /// When the last byte came, from the caller's clock.
    last_byte_ms: i64 = 0,
    /// Bytes that came since the last event the decoder made of them.
    undecided_bytes: usize = 0,
    dropped_bytes: usize = 0,

    pub const End = enum { late_end_marker, new_paste, stalled, shutdown };

    pub fn active(self: *const LateRest) bool {
        return self.owner != .none;
    }

    /// The paste owned by `owner` stalled at `now_ms`.
    pub fn begin(self: *LateRest, owner: Owner, now_ms: i64) void {
        std.debug.assert(owner != .none);
        self.* = .{ .owner = owner, .last_byte_ms = now_ms, .until_end_marker = isDecision(owner) };
    }

    /// Whether a paste owned by `owner` approves or chooses, so a late byte
    /// of it must never answer.
    fn isDecision(owner: Owner) bool {
        return owner == .decision_prompt or owner == .approval_amendment;
    }

    /// `owner` would take a paste that starts now. When it is a decision and
    /// the bytes come in the paste's next block, the hold becomes a
    /// decision's hold: that block's markers frame every byte up to its end
    /// marker as pasted, so a quiet gap in it never tells that the paste
    /// ended, and a digit it sends late would approve or choose, as the next
    /// block of a decision's own paste would (vercel-labs/fx/224). An
    /// unframed rest keeps its own owner's rule. Returns whether the hold
    /// became one.
    pub fn holdNextBlockForDecision(self: *LateRest, owner: Owner) bool {
        if (!self.inNextBlock() or self.until_end_marker or !isDecision(owner)) return false;
        self.until_end_marker = true;
        return true;
    }

    /// Whether a decision's paste is open: until its end marker's delivery,
    /// no byte can be told from the person's typing, on any screen.
    pub fn holdsDecisionPaste(self: *const LateRest) bool {
        return self.active() and self.until_end_marker;
    }

    /// The drop ends only at its end marker's delivery, as a decision's
    /// does: for a paste over a menu, where Enter acts as on a decision,
    /// such as `/settings` setting the permission mode
    /// (vercel-labs/fx#6281 review B3).
    pub fn holdToEndMarker(self: *LateRest) void {
        std.debug.assert(self.active());
        self.until_end_marker = true;
    }

    /// The paste's late end marker came. The drop goes on to the end of this
    /// delivery (`endsAtDelivery`).
    pub fn noteEndMarker(self: *LateRest) void {
        self.end_marker_seen = true;
        self.in_next_block = false;
    }

    /// A start marker came. Returns whether it starts a new paste, which
    /// ends the drop. After the end marker, in its delivery, it is the
    /// terminal's next block of the same paste instead
    /// (`State.continueAfterEndMarker`), so the drop goes on to that
    /// block's own end marker. Inside that block, it is pasted text.
    pub fn noteStartMarker(self: *LateRest) bool {
        if (self.in_next_block) return false;
        if (!self.end_marker_seen) return true;
        self.end_marker_seen = false;
        self.in_next_block = true;
        return false;
    }

    /// Whether the bytes come inside the paste's next block, whose markers
    /// frame them: none of them is a key.
    pub fn inNextBlock(self: *const LateRest) bool {
        return self.active() and self.in_next_block;
    }

    /// Whether an Esc or a Ctrl+C in the event the decoder makes now acts as
    /// a key. In the next block it acts only after a quiet gap.
    pub fn cancelActs(self: *const LateRest) bool {
        return !self.in_next_block or self.event_after_gap;
    }

    /// Whether the drop ends where the current delivery ends.
    pub fn endsAtDelivery(self: *const LateRest) bool {
        return self.active() and self.end_marker_seen;
    }

    /// A byte came at `now_ms`, before the decoder makes it into an event.
    pub fn noteByte(self: *LateRest, now_ms: i64) void {
        if (!self.active()) return;
        self.last_byte_after_gap = now_ms - self.last_byte_ms >= paste_stall_ms;
        if (self.undecided_bytes == 0) self.event_after_gap = self.last_byte_after_gap;
        self.last_byte_ms = @max(self.last_byte_ms, now_ms);
        self.undecided_bytes +|= 1;
    }

    /// The decoder made the bytes since the last event into an event that
    /// is dropped, or dropped them with no event.
    pub fn dropEvent(self: *LateRest) void {
        self.dropped_bytes +|= self.undecided_bytes;
        self.undecided_bytes = 0;
    }

    /// The decoder made them into a key the person keeps, Esc or Ctrl+C.
    pub fn keepEvent(self: *LateRest) void {
        self.undecided_bytes = 0;
    }

    /// The decoder made every byte since the last event but the last one
    /// into a key the person keeps: a bare Esc, whose next byte it replays
    /// as an event of its own.
    pub fn keepEventBeforeLastByte(self: *LateRest) void {
        self.undecided_bytes = @min(self.undecided_bytes, 1);
        self.event_after_gap = self.last_byte_after_gap;
    }

    /// The decoder dropped every byte since the last event but the last one
    /// with no event, and that byte starts a new sequence: an Esc after an
    /// unfinished one.
    pub fn dropBeforeLastByte(self: *LateRest) void {
        const dropped = self.undecided_bytes -| 1;
        self.dropped_bytes +|= dropped;
        self.undecided_bytes -= dropped;
        self.event_after_gap = self.last_byte_after_gap;
    }

    /// How long the decoder may wait for the rest of an unfinished
    /// sequence before it ends it, when it waits `escape_timeout_ms`
    /// otherwise. After the late end marker, in its delivery, a sequence
    /// that `may_start_paste` may be the start marker of the paste's next
    /// block, which a read cut: it waits a stall's time, as a paste that
    /// did not stall waits for its next block (`State.continuationStalled`),
    /// so the block never runs as keys.
    pub fn sequenceTimeoutMs(self: *const LateRest, may_start_paste: bool, escape_timeout_ms: i64) i64 {
        if (!self.endsAtDelivery() or !may_start_paste) return escape_timeout_ms;
        return @max(escape_timeout_ms, paste_stall_ms);
    }

    /// Whether no byte came for `paste_stall_ms` up to `now_ms`. A decision's
    /// hold is never quiet, in any block: a quiet gap never tells that its
    /// paste ended (vercel-labs/fx/204). A cancel key keeps it live (R2.1).
    /// Nor is a drop after its late end marker: it ends with that marker's
    /// delivery, once the decoder ends the sequence the delivery cut
    /// (`sequenceTimeoutMs`), which may be a kept Esc, not a dropped byte.
    pub fn quiet(self: *const LateRest, now_ms: i64) bool {
        if (!self.active() or self.until_end_marker or self.end_marker_seen) return false;
        return now_ms - self.last_byte_ms >= paste_stall_ms;
    }

    /// Ends the drop for `reason`, traces it, and returns how many bytes it
    /// dropped. The bytes of a late end marker are not counted. A stall or
    /// fx's exit drops the bytes that no event took yet.
    pub fn end(self: *LateRest, reason: End) usize {
        std.debug.assert(self.active());
        if (reason == .stalled or reason == .shutdown) self.dropEvent();
        const dropped = self.dropped_bytes;
        debug_trace.logf(
            "input",
            "{s} paste late input dropped bytes={d} reason={t}",
            .{ ownerLabel(self.owner), dropped, reason },
        );
        self.* = .{};
        return dropped;
    }
};

pub const InputLimits = struct {
    composer_bytes: usize = 8 * 1024 * 1024,
    decision_bytes: usize = 4096,

    pub fn single(max_bytes: usize) InputLimits {
        return .{
            .composer_bytes = max_bytes,
            .decision_bytes = max_bytes,
        };
    }

    pub fn forOwner(self: InputLimits, owner: Owner) usize {
        return switch (owner) {
            .composer => self.composer_bytes,
            .none, .decision_prompt, .question_freeform, .approval_amendment, .auth_code, .auth_picker, .compact_menu => self.decision_bytes,
        };
    }
};

pub const default_input_limits: InputLimits = .{};

pub const FinalizeFailure = struct {
    owner: Owner,
    error_name: []const u8,
};

pub const ResetReason = union(enum) {
    decision_prompt_active,
    session_reset,
    shutdown,
    finalize_failed: FinalizeFailure,
    input_limit: Owner,
    invalid_utf8,
    /// `owner`'s filter removed every byte the paste brought. The owner is
    /// named here because the paste may have ended its framing already.
    unsupported_bytes: Owner,
    new_paste_stale_state,
    stalled,
};

pub const BoundaryState = enum {
    capturing,
    end_candidate,
};

pub const Settlement = union(enum) {
    none,
    finish: Finish,
};

/// A paste that ended in this delivery epoch. Bytes that followed its end
/// marker in the same epoch are never input: they may be clipboard content
/// after an end marker embedded in the paste, so they are only counted. A
/// start marker right after the end marker is the terminal's next block of
/// the same paste instead (`State.continueAfterEndMarker`).
const Finish = struct {
    /// The suffix bytes that were not a reply the terminal owed fx.
    dropped_suffix_bytes: usize,
    /// The suffix bytes that were whole replies the terminal owed fx
    /// (`State.noteSuffixReply`). They were dropped too.
    reply_bytes: usize = 0,
};

/// Whether a paste owned by `owner` keeps `byte`. Other bytes are dropped
/// silently, so every paste path shares one rule for control bytes.
fn acceptsPastedByte(owner: Owner, byte: u8) bool {
    const is_printable = byte >= 32 and byte != 127;
    return switch (owner) {
        .composer => byte == '\r' or byte == '\n' or byte == '\t' or is_printable,
        .question_freeform => byte == '\r' or byte == '\n' or is_printable,
        .approval_amendment => byte == '\r' or byte == '\n' or byte == '\t' or is_printable,
        .auth_code, .auth_picker => is_printable,
        .none, .decision_prompt, .compact_menu => false,
    };
}

pub const State = struct {
    owner: Owner = .none,
    boundary: BoundaryState = .capturing,
    /// Bytes that followed the end marker in the delivery that ended the paste.
    /// Kept through `beginHandling` so the empty-paste check can read them.
    unsafe_suffix_bytes: usize = 0,
    /// The suffix bytes that were whole replies the terminal owed fx
    /// (`noteSuffixReply`), counted in `unsafe_suffix_bytes` too.
    reply_suffix_bytes: usize = 0,
    /// What the suffix bytes were, by kind, for the trace (`suffix_shape.zig`).
    suffix: suffix_shape.Shape = .{},
    /// How much of a start marker came right after the end marker.
    continuation_match_len: usize = 0,
    end_match_len: usize = 0,
    end_candidate_buffer_len: usize = 0,
    end_candidate_overflow_bytes: usize = 0,
    overflow_bytes: usize = 0,
    buffer_limit: usize = std.math.maxInt(usize),
    decision_bytes: usize = 0,
    /// Payload bytes the paste carried before the owner's filter, excluding its
    /// end marker. A paste of only dropped bytes is not an empty paste.
    carried_bytes: usize = 0,
    /// When a delivery last brought this paste new bytes, from the caller's
    /// clock, and how many bytes the paste had seen then.
    last_bytes_ms: i64 = 0,
    seen_bytes_at_last: usize = 0,
    /// Every byte the paste has seen, its end marker included.
    seen_bytes: usize = 0,
    /// How many key fields had opened when the paste began, which its owner
    /// gives (`input_paste_runtime.PasteCaptureTarget`) and reads at its end.
    key_entries_opened: u32 = 0,
    /// A key entry held the composer when this composer paste began, which
    /// its owner gives (`input_paste_runtime.PasteCaptureTarget`). Its bytes
    /// may be the key, so they are counted and never kept: no buffer ever
    /// holds them, and its owner drops the paste at its end.
    key_entry_held: bool = false,
    buffer: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.resetWithTrace(.shutdown);
        self.buffer.deinit(alloc);
    }

    pub fn active(self: *const State) bool {
        return self.owner != .none;
    }

    pub fn begin(self: *State, owner: Owner, max_buffer_len: usize) void {
        self.resetWithTrace(.new_paste_stale_state);
        self.owner = owner;
        self.buffer_limit = max_buffer_len;
    }

    /// Records that the open paste started at `now_ms`.
    pub fn noteStarted(self: *State, now_ms: i64) void {
        self.last_bytes_ms = now_ms;
        self.seen_bytes_at_last = self.seen_bytes;
    }

    /// Whether the open paste ends at `now_ms` because no bytes came for too
    /// long, whatever its owner. It is dropped, not kept in part, so a stalled
    /// paste never puts half a key in the key field or half a paste in a
    /// draft or an answer, and a paste over a prompt or menu that takes no
    /// text ends as it would have. Each check that finds new bytes since the
    /// last one moves the paste's clock to `now_ms`, so the clock follows the
    /// bytes however the caller reads and settles them.
    pub fn stalled(self: *State, now_ms: i64) bool {
        if (!self.active()) return false;
        if (self.boundary == .end_candidate) return false;
        return self.quietFor(now_ms, paste_stall_ms);
    }

    /// Whether a paste that ended, followed so far only by the start of a
    /// start marker, has had no bytes for too long. Its own text came whole,
    /// so every owner stops waiting then and keeps it
    /// (`stopAwaitingContinuation`).
    pub fn continuationStalled(self: *State, now_ms: i64) bool {
        if (!self.active() or self.boundary != .end_candidate or !self.awaitsContinuation()) return false;
        return self.quietFor(now_ms, paste_stall_ms);
    }

    /// Ends the wait for a start marker after the end marker. The bytes it
    /// matched stay counted as dropped suffix, so the next settlement
    /// finishes the paste. Returns whether the paste was waiting.
    pub fn stopAwaitingContinuation(self: *State) bool {
        if (self.boundary != .end_candidate or !self.awaitsContinuation()) return false;
        self.continuation_match_len = 0;
        return true;
    }

    /// Whether no bytes came for `quiet_ms` up to `now_ms`. A check that
    /// finds new bytes since the last one moves the clock to `now_ms`.
    fn quietFor(self: *State, now_ms: i64, quiet_ms: i64) bool {
        if (self.seen_bytes != self.seen_bytes_at_last) {
            self.noteStarted(now_ms);
            return false;
        }
        return now_ms - self.last_bytes_ms >= quiet_ms;
    }

    pub fn ingestDecodedSlice(
        self: *State,
        alloc: Allocator,
        bytes: []const u8,
    ) Allocator.Error!void {
        std.debug.assert(self.boundary == .capturing);
        if (self.owner == .none) return;
        self.seen_bytes +|= bytes.len;
        for (bytes, 0..) |byte, index| {
            self.captureByte(alloc, byte) catch |err| {
                // The bytes after the one that failed came with the paste
                // too, so a drop trace counts them.
                self.carried_bytes +|= bytes.len - index - 1;
                return err;
            };
        }
    }

    pub fn consumeByte(
        self: *State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        self.seen_bytes +|= 1;
        switch (self.boundary) {
            .capturing => {},
            .end_candidate => {
                if (self.advanceContinuationMatcher(byte)) self.continueAfterEndMarker();
                return;
            },
        }

        switch (self.owner) {
            .none => return,
            .decision_prompt, .compact_menu => {},
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                if (byte == 0x1b) {
                    self.end_candidate_buffer_len = self.buffer.items.len;
                    self.end_candidate_overflow_bytes = self.overflow_bytes;
                }
            },
        }
        try self.captureByte(alloc, byte);

        if (!self.advanceEndMatcher(byte)) return;

        switch (self.owner) {
            .none => {},
            .decision_prompt, .compact_menu => self.decision_bytes -|= paste_end_marker.len,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                self.buffer.items.len = @min(
                    self.buffer.items.len,
                    self.end_candidate_buffer_len,
                );
                self.overflow_bytes = self.end_candidate_overflow_bytes;
                self.carried_bytes -|= paste_end_marker.len;
            },
        }
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
        self.boundary = .end_candidate;
    }

    pub fn settleDeliveryEpoch(self: *const State) Settlement {
        if (!self.active()) return .none;
        return switch (self.boundary) {
            .capturing => .none,
            // A read can cut the next block's start marker, so the paste
            // waits for the rest of it.
            .end_candidate => if (self.awaitsContinuation())
                .none
            else
                .{ .finish = .{
                    .dropped_suffix_bytes = self.unsafe_suffix_bytes - self.reply_suffix_bytes,
                    .reply_bytes = self.reply_suffix_bytes,
                } },
        };
    }

    /// The last `len` suffix bytes were a whole reply that the terminal owed
    /// fx, such as the launch cursor answer that waited behind a paste
    /// (`owed_replies.zig`). They stay dropped and still keep a later start
    /// marker from continuing the paste, as every suffix byte does, but the
    /// settlement does not count them as input that was ignored.
    pub fn noteSuffixReply(self: *State, len: usize) void {
        std.debug.assert(self.boundary == .end_candidate);
        std.debug.assert(self.reply_suffix_bytes + len <= self.unsafe_suffix_bytes);
        self.reply_suffix_bytes += len;
    }

    /// What the bytes after the end marker were, by kind: whole terminal reports, or other bytes such as keys.
    pub fn suffixShape(self: *const State) suffix_shape.Shape {
        var shape = self.suffix;
        shape.finish();
        return shape;
    }

    /// Whether the open paste's end marker came, so each byte it takes now is
    /// part of its suffix, or the start of its next block.
    pub fn afterEndMarker(self: *const State) bool {
        return self.active() and self.boundary == .end_candidate;
    }

    /// Whether every byte after the end marker so far begins a start marker.
    fn awaitsContinuation(self: *const State) bool {
        return self.continuation_match_len > 0;
    }

    pub fn byteCount(self: *const State) usize {
        return switch (self.owner) {
            .none => 0,
            .decision_prompt, .compact_menu => self.decision_bytes,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => self.buffer.items.len,
        };
    }

    /// Every payload byte the open paste brought, whether its owner kept it:
    /// an owner that takes no text only counts them (`captureByte`).
    fn broughtBytes(self: *const State) usize {
        return switch (self.owner) {
            .decision_prompt, .compact_menu => self.decision_bytes,
            .none, .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => self.carried_bytes,
        };
    }

    pub fn attemptedBytes(self: *const State) usize {
        return self.buffer.items.len +| self.overflow_bytes;
    }

    /// Ends framing while retaining captured bytes and the suffix count for
    /// synchronous handling.
    pub fn beginHandling(self: *State) void {
        self.owner = .none;
        self.boundary = .capturing;
        self.continuation_match_len = 0;
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
    }

    /// Stops retaining payload bytes while preserving end-marker detection.
    fn continueDiscarding(self: *State) void {
        self.owner = .decision_prompt;
        self.decision_bytes = 0;
    }

    /// Clears a capture after its bytes have been handled successfully.
    pub fn finishHandled(self: *State) void {
        self.clearRetainingCapacity();
    }

    pub fn finishSecretHandled(self: *State) void {
        self.clearRetainingCapacity();
        if (self.buffer.capacity > 0) std.crypto.secureZero(u8, self.buffer.allocatedSlice());
    }

    pub fn resetSecretWithTrace(self: *State, reason: ResetReason) void {
        std.debug.assert(holdsSecret(self.owner));
        self.resetWithTrace(reason);
    }

    /// Logs any discarded capture before returning to the inactive state.
    /// A dropped paste's trace counts every byte it brought, before the
    /// owner's filter and its limit (`carried_bytes`), whatever the reason.
    pub fn resetWithTrace(self: *State, reason: ResetReason) void {
        const clear_secret = holdsSecret(self.owner);
        switch (reason) {
            .finalize_failed => |failure| {
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=finalize_failed error={s}",
                        .{ ownerLabel(failure.owner), self.carried_bytes, failure.error_name },
                    );
                }
            },
            .input_limit => |owner| {
                debug_trace.logf(
                    "input",
                    "{s} paste dropped bytes={d} reason=input_limit",
                    .{ ownerLabel(owner), self.carried_bytes },
                );
            },
            .invalid_utf8 => {
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=invalid_utf8",
                        .{ ownerLabel(self.owner), self.carried_bytes },
                    );
                }
            },
            .unsupported_bytes => |owner| debug_trace.logf(
                "input",
                "{s} paste dropped bytes={d} reason=unsupported_bytes",
                .{ ownerLabel(owner), self.carried_bytes },
            ),
            .stalled => debug_trace.logf(
                "input",
                "{s} paste dropped bytes={d} reason=stalled",
                .{ ownerLabel(self.owner), self.broughtBytes() },
            ),
            .new_paste_stale_state => {
                if (self.decision_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=new_paste_stale_state",
                        .{ ownerLabel(if (self.owner == .compact_menu) .compact_menu else .decision_prompt), self.decision_bytes },
                    );
                }
                if (self.carried_bytes > 0) {
                    debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason=new_paste_stale_state",
                        .{ ownerLabel(self.owner), self.carried_bytes },
                    );
                }
            },
            .decision_prompt_active, .session_reset, .shutdown => {
                switch (self.owner) {
                    .decision_prompt, .compact_menu => debug_trace.logf(
                        "input",
                        "{s} paste dropped bytes={d} reason={s}",
                        .{ ownerLabel(self.owner), self.decision_bytes, resetReasonName(reason) },
                    ),
                    .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                        if (self.carried_bytes > 0) {
                            debug_trace.logf(
                                "input",
                                "{s} paste dropped bytes={d} reason={s}",
                                .{ ownerLabel(self.owner), self.carried_bytes, resetReasonName(reason) },
                            );
                        }
                    },
                    .none => {},
                }
            },
        }

        self.clearRetainingCapacity();
        if (clear_secret and self.buffer.capacity > 0) {
            std.crypto.secureZero(u8, self.buffer.allocatedSlice());
        }
    }

    fn clearRetainingCapacity(self: *State) void {
        self.owner = .none;
        self.boundary = .capturing;
        self.unsafe_suffix_bytes = 0;
        self.reply_suffix_bytes = 0;
        self.suffix = .{};
        self.continuation_match_len = 0;
        self.end_match_len = 0;
        self.end_candidate_buffer_len = 0;
        self.end_candidate_overflow_bytes = 0;
        self.overflow_bytes = 0;
        self.buffer_limit = std.math.maxInt(usize);
        self.decision_bytes = 0;
        self.carried_bytes = 0;
        self.last_bytes_ms = 0;
        self.seen_bytes_at_last = 0;
        self.seen_bytes = 0;
        self.key_entries_opened = 0;
        self.key_entry_held = false;
        self.buffer.clearRetainingCapacity();
    }

    fn captureByte(
        self: *State,
        alloc: Allocator,
        byte: u8,
    ) Allocator.Error!void {
        switch (self.owner) {
            .none => return,
            .decision_prompt, .compact_menu => self.decision_bytes +|= 1,
            .composer, .question_freeform, .approval_amendment, .auth_code, .auth_picker => {
                self.carried_bytes +|= 1;
                if (self.key_entry_held) return;
                const captured_byte: u8 = if (self.owner == .question_freeform and byte == '\t')
                    ' '
                else
                    byte;
                if (acceptsPastedByte(self.owner, captured_byte)) try self.keepByte(alloc, captured_byte);
            },
        }
    }

    /// Keeps a byte the owner takes, or counts it past the buffer's limit.
    fn keepByte(self: *State, alloc: Allocator, byte: u8) Allocator.Error!void {
        if (self.buffer.items.len >= self.buffer_limit) {
            self.overflow_bytes +|= 1;
            return;
        }
        // A secret's buffer takes its whole limit up front, so growth never
        // gives back a block that held part of it.
        if (holdsSecret(self.owner) and self.buffer.capacity < self.buffer_limit) {
            try self.buffer.ensureTotalCapacityPrecise(alloc, self.buffer_limit);
        }
        try self.buffer.append(alloc, byte);
    }

    /// Counts `byte` as suffix, and says whether the suffix is now exactly a
    /// start marker. Only a start marker with nothing before it continues
    /// the paste; any other byte keeps the whole suffix dropped.
    fn advanceContinuationMatcher(self: *State, byte: u8) bool {
        const opens_suffix = self.unsafe_suffix_bytes == self.continuation_match_len;
        self.unsafe_suffix_bytes +|= 1;
        self.suffix.feed(byte);
        if (!opens_suffix or byte != paste_start_marker[self.continuation_match_len]) {
            self.continuation_match_len = 0;
            return false;
        }
        self.continuation_match_len += 1;
        return self.continuation_match_len == paste_start_marker.len;
    }

    /// Some terminals, such as iTerm2, VS Code's terminal and Neovim's
    /// `:terminal`, send one large paste as back-to-back bracketed blocks.
    /// The next block's bytes are paste text, never keys, so they join this
    /// paste.
    fn continueAfterEndMarker(self: *State) void {
        debug_trace.logf(
            "input",
            "paste continued owner={s} bytes={d} reason=start_marker_after_end_marker",
            .{ @tagName(self.owner), self.byteCount() },
        );
        self.boundary = .capturing;
        self.unsafe_suffix_bytes = 0;
        self.reply_suffix_bytes = 0;
        self.suffix = .{};
        self.continuation_match_len = 0;
    }

    fn advanceEndMatcher(self: *State, byte: u8) bool {
        if (byte == 0x1b) {
            self.end_match_len = 1;
            return false;
        }
        if (self.end_match_len == 0) return false;
        if (byte != paste_end_marker[self.end_match_len]) {
            self.end_match_len = 0;
            return false;
        }

        self.end_match_len += 1;
        return self.end_match_len == paste_end_marker.len;
    }
};

fn resetReasonName(reason: ResetReason) []const u8 {
    return switch (reason) {
        .decision_prompt_active => "decision_prompt_active",
        .session_reset => "session_reset",
        .shutdown => "shutdown",
        .finalize_failed => "finalize_failed",
        .input_limit => "input_limit",
        .invalid_utf8 => "invalid_utf8",
        .unsupported_bytes => "unsupported_bytes",
        .new_paste_stale_state => "new_paste_stale_state",
        .stalled => "stalled",
    };
}

fn ownerLabel(owner: Owner) []const u8 {
    return switch (owner) {
        .none, .composer => "composer",
        .decision_prompt => "decision prompt",
        .question_freeform => "question freeform",
        .approval_amendment => "approval amendment",
        .auth_code => "authorization code",
        .auth_picker => "sign-in",
        .compact_menu => "compact menu",
    };
}

test "a paste of any owner stalls only after a second with no bytes, however its bytes are read" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.auth_picker, 1 << 20);
    state.noteStarted(1_000);
    // A long paste streams for three seconds with no settle between its
    // reads; each check finds new bytes, so the paste never stalls.
    var now: i64 = 1_000;
    while (now < 4_000) : (now += 500) {
        try state.consumeByte(std.testing.allocator, 'k');
        try std.testing.expect(!state.stalled(now));
    }
    // The last bytes came at `now - 500`. Checks that find no new bytes
    // move nothing, so the paste stalls a second after them.
    try std.testing.expect(!state.stalled(now));
    try std.testing.expect(!state.stalled(now + 499));
    try std.testing.expect(state.stalled(now + 500));

    // Every other owner's paste stalls the same way.
    for (std.enums.values(Owner)) |owner| {
        if (owner == .none) continue;
        state.begin(owner, 64);
        state.noteStarted(0);
        try std.testing.expect(!state.stalled(999));
        try std.testing.expect(state.stalled(1_000));
    }
    // With no paste open, nothing stalls.
    state.begin(.none, 64);
    state.noteStarted(0);
    try std.testing.expect(!state.stalled(60_000));
}

test "a secret paste takes its whole buffer before its first byte, so growth frees no part of it" {
    for ([_]Owner{ .auth_code, .auth_picker }) |owner| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        state.begin(owner, 300);
        try state.consumeByte(std.testing.allocator, 'k');
        const first = state.buffer.allocatedSlice().ptr;
        try std.testing.expect(state.buffer.capacity >= 300);
        for (0..299) |_| try state.consumeByte(std.testing.allocator, 'k');
        try std.testing.expectEqual(first, state.buffer.allocatedSlice().ptr);
        state.beginHandling();
        state.finishSecretHandled();
    }
}

test "authorization code paste zeroes retained capacity after handling and reset" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);

    state.begin(.auth_code, 64);
    for ("temporary-code") |byte| try state.consumeByte(std.testing.allocator, byte);
    try std.testing.expect(state.buffer.capacity > 0);
    try std.testing.expectEqual(@as(u8, 't'), state.buffer.allocatedSlice()[0]);
    state.beginHandling();
    state.finishSecretHandled();
    for (state.buffer.allocatedSlice()) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    state.begin(.auth_code, 64);
    for ("second-code") |byte| try state.consumeByte(std.testing.allocator, byte);
    state.resetSecretWithTrace(.session_reset);
    for (state.buffer.allocatedSlice()) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "decision paste counts content bytes and exact end marker only" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.decision_prompt, std.math.maxInt(usize));

    for ("abc") |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    for (paste_end_marker[0 .. paste_end_marker.len - 1]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try state.consumeByte(std.testing.allocator, paste_end_marker[paste_end_marker.len - 1]);
    try std.testing.expectEqual(@as(usize, 3), state.decision_bytes);
    try std.testing.expectEqual(Owner.decision_prompt, state.owner);
    try std.testing.expectEqual(BoundaryState.end_candidate, state.boundary);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
}

test "decision paste treats incomplete and parameterized end candidates as content" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.decision_prompt, std.math.maxInt(usize));

    const payload = "\x1b[20\x1b[201;1~x";
    for (payload) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    for (paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqual(payload.len, state.decision_bytes);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
}

test "composer paste preserves safe bytes and tracks bounded overflow" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, 3);

    for ("abcd\x01") |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    for (paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqualStrings("abc", state.buffer.items);
    try std.testing.expectEqual(@as(usize, 1), state.overflow_bytes);
    try std.testing.expectEqual(@as(usize, 4), state.attemptedBytes());
}

test "composer overflow excludes a possible exact end marker" {
    var exact: State = .{};
    defer exact.deinit(std.testing.allocator);
    exact.begin(.composer, 1);

    try exact.consumeByte(std.testing.allocator, 'x');
    for (paste_end_marker) |byte| {
        try exact.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqual(@as(usize, 0), exact.overflow_bytes);

    var mismatch: State = .{};
    defer mismatch.deinit(std.testing.allocator);
    mismatch.begin(.composer, 1);

    try mismatch.consumeByte(std.testing.allocator, 'x');
    for ("\x1b[20x") |byte| {
        try mismatch.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expect(mismatch.overflow_bytes > 0);
}

test "composer overflow survives an ignored suffix" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, 1);

    for ("xy") |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    for (paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try state.consumeByte(std.testing.allocator, 'z');

    try std.testing.expectEqual(BoundaryState.end_candidate, state.boundary);
    try std.testing.expect(state.overflow_bytes > 0);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 1 } }, state.settleDeliveryEpoch());
}

test "discarding remainder preserves buffered bytes and end-marker progress" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));

    try state.consumeByte(std.testing.allocator, 'x');
    try state.consumeByte(std.testing.allocator, 0x1b);
    state.continueDiscarding();
    for (paste_end_marker[1..]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
    try std.testing.expectEqualStrings("x", state.buffer.items);
    try std.testing.expectEqual(@as(usize, 0), state.decision_bytes);
}

test "begin handling makes framing inactive and retains captured bytes" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    try state.buffer.appendSlice(std.testing.allocator, "captured");
    state.end_match_len = 2;

    state.beginHandling();

    try std.testing.expect(!state.active());
    try std.testing.expectEqualStrings("captured", state.buffer.items);
    try std.testing.expectEqual(@as(usize, 0), state.end_match_len);
}

test "question and approval paste keep their owner-specific safe bytes" {
    var question: State = .{};
    defer question.deinit(std.testing.allocator);
    question.begin(.question_freeform, std.math.maxInt(usize));
    for ("one\r\ttwo\x03" ++ paste_end_marker) |byte| {
        try question.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqualStrings("one\r two", question.buffer.items);

    var amendment: State = .{};
    defer amendment.deinit(std.testing.allocator);
    amendment.begin(.approval_amendment, std.math.maxInt(usize));
    const payload = "pasted amendment marker " ++
        "\\x1b[200~" ++
        "\x1b[200~" ++
        "\x1b[201;1~" ++
        "\t\r\x03";
    for (payload ++ paste_end_marker) |byte| {
        try amendment.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqualStrings(
        "pasted amendment marker \\x1b[200~[200~[201;1~\t\r",
        amendment.buffer.items,
    );
}

test "capturing remains active when a delivery epoch ends before the marker" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    try state.consumeByte(std.testing.allocator, 'x');

    try std.testing.expect(state.active());
    try std.testing.expectEqual(BoundaryState.capturing, state.boundary);
    try std.testing.expectEqual(Settlement.none, state.settleDeliveryEpoch());
}

test "carried bytes count bytes a filter drops and reset when a paste opens" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("\x01a\x02" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqualStrings("a", state.buffer.items);
    try std.testing.expectEqual(@as(usize, 3), state.carried_bytes);

    state.beginHandling();
    state.finishHandled();
    state.begin(.composer, std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), state.carried_bytes);
}

test "paste framing counts a lone escape as one dropped byte" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("\x1b" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expectEqualStrings("", state.buffer.items);
    try std.testing.expectEqual(@as(usize, 1), state.carried_bytes);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
}

test "paste framing begin clears a stale carried count without a finish" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("x\x01\x02") |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqual(@as(usize, 3), state.carried_bytes);

    state.begin(.composer, std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), state.carried_bytes);
    try std.testing.expectEqualStrings("", state.buffer.items);
}

test "paste framing forgets the key field count of a paste it finishes or resets" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    for (0..3) |finish| {
        state.begin(.composer, std.math.maxInt(usize));
        state.key_entries_opened = 7;
        state.key_entry_held = true;
        switch (finish) {
            0 => state.finishHandled(),
            1 => state.finishSecretHandled(),
            else => state.resetWithTrace(.session_reset),
        }
        try std.testing.expectEqual(@as(u32, 0), state.key_entries_opened);
        try std.testing.expect(!state.key_entry_held);
    }
}

test "paste framing keeps no byte of a composer paste that began while a key entry held the composer, and still finds its end" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    state.key_entry_held = true;
    for ("sk-held-key\x01" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expect(state.afterEndMarker());
    try std.testing.expectEqual(@as(usize, 12), state.carried_bytes);
    try std.testing.expectEqual(@as(usize, 0), state.buffer.capacity);
}

test "paste framing leaves carried bytes unchanged by a same-epoch suffix" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("x" ++ paste_end_marker ++ "\x01" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expectEqual(@as(usize, 1), state.carried_bytes);
    try std.testing.expectEqualStrings("x", state.buffer.items);
    try std.testing.expectEqual(
        Settlement{ .finish = .{ .dropped_suffix_bytes = 1 + paste_end_marker.len } },
        state.settleDeliveryEpoch(),
    );
}

test "end candidate stays paste owned until delivery epoch settlement" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("safe" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expect(state.active());
    try std.testing.expectEqualStrings("safe", state.buffer.items);
    try std.testing.expectEqual(BoundaryState.end_candidate, state.boundary);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
}

test "a same-epoch suffix is counted and never captured" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("safe" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try state.consumeByte(std.testing.allocator, '\r');
    for (paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expect(state.active());
    try std.testing.expectEqualStrings("safe", state.buffer.items);
    try std.testing.expectEqual(BoundaryState.end_candidate, state.boundary);
    try std.testing.expectEqual(
        Settlement{ .finish = .{ .dropped_suffix_bytes = 1 + paste_end_marker.len } },
        state.settleDeliveryEpoch(),
    );
}

test "an owed reply after the end marker stays dropped and keeps the next block out, but is not ignored input" {
    const reply = "\x1b[3;1R\x1b[3;2R";
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("safe" ++ paste_end_marker) |byte| try state.consumeByte(std.testing.allocator, byte);
    try std.testing.expect(state.afterEndMarker());
    for (reply) |byte| try state.consumeByte(std.testing.allocator, byte);
    state.noteSuffixReply(reply.len);
    try std.testing.expectEqual(
        Settlement{ .finish = .{ .dropped_suffix_bytes = 0, .reply_bytes = reply.len } },
        state.settleDeliveryEpoch(),
    );

    // A start marker after the reply is no next block, so what follows it stays dropped and counted.
    for (paste_start_marker ++ "EVIL\r" ++ paste_end_marker) |byte| try state.consumeByte(std.testing.allocator, byte);
    try std.testing.expectEqualStrings("safe", state.buffer.items);
    try std.testing.expectEqual(
        Settlement{ .finish = .{ .dropped_suffix_bytes = paste_start_marker.len + 5 + paste_end_marker.len, .reply_bytes = reply.len } },
        state.settleDeliveryEpoch(),
    );
}

test "a start marker right after the end marker continues the same paste" {
    // iTerm2, VS Code's terminal and Neovim's :terminal send one large paste
    // as back-to-back bracketed blocks.
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("one" ++ paste_end_marker ++ paste_start_marker ++ "two" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expectEqualStrings("onetwo", state.buffer.items);
    try std.testing.expectEqual(@as(usize, 6), state.carried_bytes);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
}

test "a start marker after other suffix bytes never continues the paste" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("one" ++ paste_end_marker ++ "\r" ++ paste_start_marker ++ "two" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }

    try std.testing.expectEqualStrings("one", state.buffer.items);
    try std.testing.expectEqual(
        Settlement{ .finish = .{ .dropped_suffix_bytes = 1 + paste_start_marker.len + 3 + paste_end_marker.len } },
        state.settleDeliveryEpoch(),
    );
}

test "a start marker that the delivery cuts off waits for the next delivery" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("one" ++ paste_end_marker ++ paste_start_marker[0..3]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqual(Settlement.none, state.settleDeliveryEpoch());

    for (paste_start_marker[3..] ++ "two" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqualStrings("onetwo", state.buffer.items);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
}

test "a cut-off start marker that the next delivery breaks is counted as suffix" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    for ("one" ++ paste_end_marker ++ paste_start_marker[0..3]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expectEqual(Settlement.none, state.settleDeliveryEpoch());

    try state.consumeByte(std.testing.allocator, 'x');
    try std.testing.expectEqualStrings("one", state.buffer.items);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 4 } }, state.settleDeliveryEpoch());
}

test "a cut-off start marker with nothing after it ends its wait and keeps the paste" {
    for ([_]Owner{ .composer, .question_freeform, .approval_amendment, .auth_code }) |owner| {
        var state: State = .{};
        defer state.deinit(std.testing.allocator);
        // A secret's buffer takes its whole limit up front.
        state.begin(owner, 64);
        state.noteStarted(0);
        for ("one" ++ paste_end_marker ++ paste_start_marker[0..2]) |byte| {
            try state.consumeByte(std.testing.allocator, byte);
        }
        try std.testing.expect(!state.continuationStalled(10));
        try std.testing.expect(!state.continuationStalled(10 + paste_stall_ms - 1));
        try std.testing.expect(state.continuationStalled(10 + paste_stall_ms));
        // A paste that ended is never dropped as stalled.
        try std.testing.expect(!state.stalled(10 + paste_stall_ms));

        // The paste itself ended, so it is kept, and the marker's bytes are
        // the suffix that the notice counts.
        try std.testing.expect(state.stopAwaitingContinuation());
        try std.testing.expectEqualStrings("one", state.buffer.items);
        try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 2 } }, state.settleDeliveryEpoch());
    }
}

test "a paste still capturing never ends a continuation wait" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    state.noteStarted(0);
    try state.consumeByte(std.testing.allocator, 'x');
    try std.testing.expect(!state.continuationStalled(10));
    try std.testing.expect(!state.continuationStalled(10 + paste_stall_ms));
}

test "a cut-off start marker keeps its wait while bytes come" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    state.noteStarted(0);
    for ("one" ++ paste_end_marker ++ paste_start_marker[0..2]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expect(!state.continuationStalled(10));
    try state.consumeByte(std.testing.allocator, paste_start_marker[2]);
    try std.testing.expect(!state.continuationStalled(10 + paste_stall_ms));
    try std.testing.expect(state.continuationStalled(10 + 2 * paste_stall_ms));
}

test "the stall check leaves a wait for a cut-off start marker alone" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    state.noteStarted(0);
    for ("one" ++ paste_end_marker ++ paste_start_marker[0..2]) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expect(!state.stalled(10));
    try std.testing.expect(!state.stalled(10 + paste_stall_ms));
    try std.testing.expect(state.stopAwaitingContinuation());
    try std.testing.expectEqualStrings("one", state.buffer.items);
    try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 2 } }, state.settleDeliveryEpoch());
}

test "a paste that awaits no start marker has no wait to stop" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    try state.consumeByte(std.testing.allocator, 'x');
    try std.testing.expect(!state.stopAwaitingContinuation());
    for (paste_end_marker ++ "\r") |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expect(!state.stopAwaitingContinuation());
}

test "a finished paste never stalls" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    state.begin(.composer, std.math.maxInt(usize));
    state.noteStarted(0);
    for ("one" ++ paste_end_marker) |byte| {
        try state.consumeByte(std.testing.allocator, byte);
    }
    try std.testing.expect(!state.stalled(10));
    try std.testing.expect(!state.stalled(10 + paste_stall_ms));
}

test "generated pastes split into back-to-back blocks keep every byte" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2468);
    const random = prng.random();
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    for (0..500) |_| {
        payload.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 256)) |_| {
            const byte: u8 = if (random.uintLessThan(u8, 20) == 0) '\n' else random.intRangeAtMost(u8, ' ', '~');
            try payload.append(alloc, byte);
        }

        var state: State = .{};
        defer state.deinit(alloc);
        state.begin(.composer, std.math.maxInt(usize));
        for (payload.items) |byte| {
            if (random.uintLessThan(u8, 16) == 0) {
                for (paste_end_marker ++ paste_start_marker) |marker_byte| try state.consumeByte(alloc, marker_byte);
            }
            try state.consumeByte(alloc, byte);
        }
        for (paste_end_marker) |byte| try state.consumeByte(alloc, byte);

        try std.testing.expectEqualStrings(payload.items, state.buffer.items);
        try std.testing.expectEqual(payload.items.len, state.carried_bytes);
        try std.testing.expectEqual(Settlement{ .finish = .{ .dropped_suffix_bytes = 0 } }, state.settleDeliveryEpoch());
    }
}

test "generated same-epoch suffixes never join the paste and are all counted" {
    // A crafted clipboard can follow an embedded end marker with anything,
    // including more end markers and paste starts. None of it may join the
    // paste, and every byte must be counted for the dropped-input notice.
    // A suffix that opens with a start marker is a terminal's next block and
    // continues the paste, so such a suffix gets a CR in front
    // (`expectSuffixDroppedWhole`).
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1379);
    const random = prng.random();
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(alloc);
    var suffix: std.ArrayList(u8) = .empty;
    defer suffix.deinit(alloc);
    for (0..2_000) |_| {
        payload.clearRetainingCapacity();
        suffix.clearRetainingCapacity();
        for (0..random.uintLessThan(usize, 64)) |_| {
            const byte: u8 = if (random.uintLessThan(u8, 20) == 0) '\n' else random.intRangeAtMost(u8, ' ', '~');
            try payload.append(alloc, byte);
        }
        for (0..random.uintLessThan(usize, 48)) |_| {
            switch (random.uintLessThan(u8, 10)) {
                0 => try suffix.appendSlice(alloc, paste_end_marker),
                1 => try suffix.appendSlice(alloc, paste_start_marker),
                2 => try suffix.append(alloc, '\r'),
                else => try suffix.append(alloc, random.int(u8)),
            }
        }
        try expectSuffixDroppedWhole(alloc, payload.items, &suffix);
    }

    // Each start of a start marker, alone, is a suffix the generator can
    // build too.
    for (1..paste_start_marker.len + 1) |len| {
        suffix.clearRetainingCapacity();
        try suffix.appendSlice(alloc, paste_start_marker[0..len]);
        try expectSuffixDroppedWhole(alloc, "payload", &suffix);
    }
}

/// Checks that `suffix`, after an end marker in the same delivery, never
/// joins `payload` and is counted whole. A suffix that a terminal's next
/// block could open, a start marker or the start of one, gets a CR in front.
fn expectSuffixDroppedWhole(alloc: Allocator, payload: []const u8, suffix: *std.ArrayList(u8)) !void {
    const opens_next_block = std.mem.startsWith(u8, suffix.items, paste_start_marker) or
        (suffix.items.len > 0 and std.mem.startsWith(u8, paste_start_marker, suffix.items));
    if (opens_next_block) try suffix.insert(alloc, 0, '\r');

    var state: State = .{};
    defer state.deinit(alloc);
    state.begin(.composer, std.math.maxInt(usize));
    for (payload) |byte| try state.consumeByte(alloc, byte);
    for (paste_end_marker) |byte| try state.consumeByte(alloc, byte);
    for (suffix.items) |byte| try state.consumeByte(alloc, byte);

    try std.testing.expectEqualStrings(payload, state.buffer.items);
    try std.testing.expectEqual(
        Settlement{ .finish = .{ .dropped_suffix_bytes = suffix.items.len } },
        state.settleDeliveryEpoch(),
    );
}

test "a continued paste's trace counts the bytes its owner holds" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "paste-continued.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    // A decision prompt discards a paste but still counts its bytes.
    var decision: State = .{};
    defer decision.deinit(alloc);
    decision.begin(.decision_prompt, std.math.maxInt(usize));
    for ("ab" ++ paste_end_marker ++ paste_start_marker) |byte| try decision.consumeByte(alloc, byte);

    var composer: State = .{};
    defer composer.deinit(alloc);
    composer.begin(.composer, std.math.maxInt(usize));
    for ("one" ++ paste_end_marker ++ paste_start_marker) |byte| try composer.consumeByte(alloc, byte);

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "paste continued owner=decision_prompt bytes=2 ") != null);
    try std.testing.expect(std.mem.find(u8, trace, "paste continued owner=composer bytes=3 ") != null);
}

test "traced reset reports dropped captures and clears only paste state" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "paste-reset.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    var decision: State = .{};
    defer decision.deinit(alloc);
    decision.begin(.decision_prompt, std.math.maxInt(usize));
    decision.resetWithTrace(.session_reset);

    var composer: State = .{};
    defer composer.deinit(alloc);
    composer.begin(.composer, std.math.maxInt(usize));
    try composer.ingestDecodedSlice(alloc, "buffered");
    composer.resetWithTrace(.shutdown);

    var stale: State = .{};
    defer stale.deinit(alloc);
    // A composer capture whose owner was cleared, left beside decision bytes.
    stale.begin(.composer, std.math.maxInt(usize));
    try stale.ingestDecodedSlice(alloc, "old");
    stale.owner = .none;
    stale.decision_bytes = 3;
    stale.resetWithTrace(.new_paste_stale_state);

    var failed: State = .{};
    defer failed.deinit(alloc);
    failed.begin(.composer, std.math.maxInt(usize));
    try failed.ingestDecodedSlice(alloc, "pending");
    failed.beginHandling();
    failed.resetWithTrace(.{ .finalize_failed = .{
        .owner = .composer,
        .error_name = "OutOfMemory",
    } });

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decision prompt paste dropped bytes=0 reason=session_reset") != null);
    try std.testing.expect(std.mem.find(u8, trace, "composer paste dropped bytes=8 reason=shutdown") != null);
    try std.testing.expect(std.mem.find(u8, trace, "decision prompt paste dropped bytes=3 reason=new_paste_stale_state") != null);
    try std.testing.expect(std.mem.find(u8, trace, "composer paste dropped bytes=3 reason=new_paste_stale_state") != null);
    try std.testing.expect(std.mem.find(u8, trace, "composer paste dropped bytes=7 reason=finalize_failed error=OutOfMemory") != null);
}

test "a stalled paste traces every byte it brought, also for an owner that only counts them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "stalled.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    for ([_]Owner{ .decision_prompt, .compact_menu, .composer }) |owner| {
        var state: State = .{};
        defer state.deinit(alloc);
        state.begin(owner, std.math.maxInt(usize));
        for ("TEXTWORD") |byte| try state.consumeByte(alloc, byte);
        state.resetWithTrace(.stalled);
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "decision prompt paste dropped bytes=8 reason=stalled") != null);
    try std.testing.expect(std.mem.find(u8, trace, "compact menu paste dropped bytes=8 reason=stalled") != null);
    try std.testing.expect(std.mem.find(u8, trace, "composer paste dropped bytes=8 reason=stalled") != null);
    try std.testing.expect(std.mem.find(u8, trace, "TEXTWORD") == null);
}

test "a stalled paste's late rest counts the bytes it drops, not a kept key or the end marker, and ends after a quiet stall" {
    var late: LateRest = .{};
    try std.testing.expect(!late.active());
    late.noteByte(5);
    try std.testing.expect(!late.quiet(60_000));

    late.begin(.composer, 1_000);
    // `part2` and an Enter are dropped.
    for (0..6) |_| late.noteByte(1_200);
    late.dropEvent();
    // A Kitty Esc is the person's key.
    for (0..6) |_| late.noteByte(1_300);
    late.keepEvent();
    try std.testing.expect(!late.quiet(1_300 + paste_stall_ms - 1));
    try std.testing.expect(late.quiet(1_300 + paste_stall_ms));
    // An earlier clock never moves the last byte back.
    late.noteByte(900);
    try std.testing.expect(late.quiet(1_300 + paste_stall_ms));
    // Its end marker is not counted.
    for (0..6) |_| late.noteByte(1_400);
    late.keepEvent();
    try std.testing.expectEqual(@as(usize, 6), late.end(.late_end_marker));
    try std.testing.expect(!late.active());

    // A quiet end counts the bytes no event took yet.
    late.begin(.composer, 0);
    late.noteByte(10);
    late.noteByte(11);
    try std.testing.expectEqual(@as(usize, 2), late.end(.stalled));
}

test "a decision's late rest is never quiet, and its end marker ends it only with the marker's delivery" {
    var late: LateRest = .{};
    late.begin(.decision_prompt, 0);
    late.noteByte(10);
    late.dropEvent();
    // However long the pause (vercel-labs/fx/163).
    try std.testing.expect(!late.quiet(10 + 24 * 3600 * 1000));
    try std.testing.expect(!late.endsAtDelivery());
    // The bytes after the end marker in its delivery came with the paste
    // (vercel-labs/fx/164).
    late.noteEndMarker();
    try std.testing.expect(late.endsAtDelivery());
    try std.testing.expectEqual(@as(usize, 1), late.end(.late_end_marker));
}

test "every late rest ends only with its end marker's delivery, and a start marker after the marker goes on dropping the next block" {
    var late: LateRest = .{};
    for (std.enums.values(Owner)) |owner| {
        if (owner == .none) continue;
        late.begin(owner, 0);
        // A start marker before any end marker is a new paste.
        try std.testing.expect(late.noteStartMarker());
        late.noteEndMarker();
        try std.testing.expect(late.endsAtDelivery());
        // In the end marker's delivery, it is the next block of the paste.
        try std.testing.expect(!late.noteStartMarker());
        try std.testing.expect(!late.endsAtDelivery());
        late.noteEndMarker();
        try std.testing.expect(late.endsAtDelivery());
        _ = late.end(.late_end_marker);
    }
}

test "a late rest's next block takes every key until its own end marker or a cancel after a quiet gap, and a quiet stall ends it but a decision's" {
    var late: LateRest = .{};
    for (std.enums.values(Owner)) |owner| {
        if (owner == .none) continue;
        late.begin(owner, 0);
        try std.testing.expect(!late.inNextBlock());
        try std.testing.expect(late.cancelActs());
        late.noteEndMarker();
        try std.testing.expect(!late.noteStartMarker());
        try std.testing.expect(late.inNextBlock());
        // A start marker inside the block is pasted text.
        try std.testing.expect(!late.noteStartMarker());
        try std.testing.expect(late.inNextBlock());
        // A byte of the block is no key, and one after a quiet gap is.
        late.noteByte(10);
        try std.testing.expect(!late.cancelActs());
        late.keepEvent();
        late.noteByte(10 + paste_stall_ms);
        try std.testing.expect(late.cancelActs());
        late.keepEvent();
        // A quiet gap never ends a decision's hold (vercel-labs/fx/204).
        const later = 10 + 2 * paste_stall_ms;
        try std.testing.expectEqual(!LateRest.isDecision(owner), late.quiet(later));
        // Its end marker ends the block, and the drop with its delivery.
        late.noteEndMarker();
        try std.testing.expect(!late.inNextBlock());
        try std.testing.expect(late.endsAtDelivery());
        _ = late.end(.late_end_marker);
        try std.testing.expect(!late.inNextBlock());
    }
}

test "in a late rest's next block, an event whose first byte came right behind other bytes is no cancel, after a quiet gap too" {
    var late: LateRest = .{};
    late.begin(.decision_prompt, 0);
    late.noteEndMarker();
    try std.testing.expect(!late.noteStartMarker());
    const gap = 10 + paste_stall_ms;
    // After a gap, an unfinished sequence that a new Esc restarted: the new
    // Esc came right behind it.
    late.noteByte(gap);
    late.noteByte(gap);
    late.dropBeforeLastByte();
    try std.testing.expect(!late.cancelActs());
    late.dropEvent();
    // After a gap, a bare Esc acts, and the byte it replays came right
    // behind it.
    late.noteByte(2 * gap);
    late.noteByte(2 * gap);
    try std.testing.expect(late.cancelActs());
    late.keepEventBeforeLastByte();
    try std.testing.expect(!late.cancelActs());
    late.dropEvent();
    // A restarting Esc that came after a gap of its own acts.
    late.noteByte(3 * gap);
    late.noteByte(4 * gap);
    late.dropBeforeLastByte();
    try std.testing.expect(late.cancelActs());
    late.keepEvent();
}

test "after a late end marker, in its delivery, the cut start of a next block waits a stall's time, and nothing else waits longer" {
    const escape_ms: i64 = 30;
    var late: LateRest = .{};
    try std.testing.expectEqual(escape_ms, late.sequenceTimeoutMs(true, escape_ms));
    late.begin(.composer, 0);
    // Before the end marker, a start marker starts a new paste.
    try std.testing.expectEqual(escape_ms, late.sequenceTimeoutMs(true, escape_ms));
    late.noteEndMarker();
    try std.testing.expectEqual(paste_stall_ms, late.sequenceTimeoutMs(true, escape_ms));
    try std.testing.expectEqual(escape_ms, late.sequenceTimeoutMs(false, escape_ms));
    // Inside the next block, a start marker is pasted text.
    try std.testing.expect(!late.noteStartMarker());
    try std.testing.expectEqual(escape_ms, late.sequenceTimeoutMs(true, escape_ms));
}

test "a late rest after its end marker is never quiet, so the decoder ends the sequence its delivery cut before the drop ends" {
    var late: LateRest = .{};
    late.begin(.composer, 0);
    late.noteByte(10);
    late.noteEndMarker();
    try std.testing.expect(!late.quiet(10 + 24 * 3600 * 1000));
    // In the next block, a quiet gap ends it again, as before the marker.
    try std.testing.expect(!late.noteStartMarker());
    try std.testing.expect(late.quiet(10 + paste_stall_ms));
}

test "a decision's hold ends only at its end marker's delivery or a new paste" {
    var late: LateRest = .{};
    for ([_]Owner{ .decision_prompt, .approval_amendment }) |owner| {
        late.begin(owner, 0);
        try std.testing.expect(late.holdsDecisionPaste());
        // No quiet gap, however long, ends it.
        try std.testing.expect(!late.quiet(24 * 3600 * 1000));
        try std.testing.expect(!late.endsAtDelivery());
        // A start marker before any end marker is a new paste, which ends it.
        try std.testing.expect(late.noteStartMarker());
        late.noteEndMarker();
        try std.testing.expect(late.endsAtDelivery());
        _ = late.end(.late_end_marker);
    }
}

test "a decision that would take a paste makes the next block of any other late rest a decision's hold, and leaves an unframed rest its owner's" {
    var late: LateRest = .{};
    try std.testing.expect(!late.holdNextBlockForDecision(.decision_prompt));
    for ([_]bool{ false, true }) |in_next_block| {
        for (std.enums.values(Owner)) |stalled| {
            if (stalled == .none) continue;
            for (std.enums.values(Owner)) |now| {
                late.begin(stalled, 0);
                if (in_next_block) {
                    late.noteEndMarker();
                    try std.testing.expect(!late.noteStartMarker());
                }
                const upgrades = in_next_block and !LateRest.isDecision(stalled) and LateRest.isDecision(now);
                try std.testing.expectEqual(upgrades, late.holdNextBlockForDecision(now));
                try std.testing.expectEqual(LateRest.isDecision(stalled) or upgrades, late.holdsDecisionPaste());
                try std.testing.expectEqual(!late.holdsDecisionPaste(), late.quiet(24 * 3600 * 1000));
                // Only its end marker's delivery ends it.
                late.noteEndMarker();
                try std.testing.expect(late.endsAtDelivery());
                _ = late.end(.late_end_marker);
            }
        }
    }
}

test "a late rest counts the bytes the decoder drops with no event, and the byte a bare Esc replays" {
    var late: LateRest = .{};
    late.begin(.composer, 0);
    // An Esc, then a second that restarts the sequence: the first is dropped.
    late.noteByte(1);
    late.noteByte(2);
    late.dropBeforeLastByte();
    // The second begins an end marker, which is not counted.
    for (0..5) |_| late.noteByte(3);
    late.keepEvent();
    try std.testing.expectEqual(@as(usize, 1), late.dropped_bytes);

    // A bare Esc is a key, and the Ctrl+D after it is replayed and dropped.
    late.noteByte(4);
    late.noteByte(5);
    late.keepEventBeforeLastByte();
    late.dropEvent();
    try std.testing.expectEqual(@as(usize, 2), late.dropped_bytes);

    // A sequence the escape timeout cut short is dropped whole.
    for (0..4) |_| late.noteByte(6);
    late.dropEvent();
    try std.testing.expectEqual(@as(usize, 6), late.end(.late_end_marker));

    // With nothing undecided, neither drops a byte.
    late.begin(.composer, 0);
    late.dropBeforeLastByte();
    late.keepEventBeforeLastByte();
    try std.testing.expectEqual(@as(usize, 0), late.end(.stalled));
}

test "a sign-in paste that kept no bytes still traces every byte it brought when it is dropped" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "kept-nothing.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    // A paste into a full key field keeps nothing: every byte is past its room.
    var full_field: State = .{};
    defer full_field.deinit(alloc);
    full_field.begin(.auth_picker, 0);
    try full_field.ingestDecodedSlice(alloc, "abc");
    try std.testing.expectEqual(@as(usize, 0), full_field.buffer.items.len);
    full_field.resetWithTrace(.shutdown);

    // A paste of control bytes alone keeps nothing either.
    var control_only: State = .{};
    defer control_only.deinit(alloc);
    control_only.begin(.auth_picker, 64);
    try control_only.ingestDecodedSlice(alloc, "\x03\x04");
    try std.testing.expectEqual(@as(usize, 0), control_only.buffer.items.len);
    control_only.resetWithTrace(.new_paste_stale_state);

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "sign-in paste dropped bytes=3 reason=shutdown"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "sign-in paste dropped bytes=2 reason=new_paste_stale_state"));
}

test "a decoded paste whose copy fails still counts every byte it brought" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var state: State = .{};
    defer state.deinit(failing.allocator());
    state.begin(.composer, std.math.maxInt(usize));
    try std.testing.expectError(error.OutOfMemory, state.ingestDecodedSlice(failing.allocator(), "hello"));
    try std.testing.expectEqual(@as(usize, 5), state.carried_bytes);
    state.resetWithTrace(.shutdown);
}

test "an invalid UTF-8 paste with filtered control bytes traces every byte it brought" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "invalid-utf8.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    // The filter drops the control bytes and keeps only the invalid byte.
    var composer: State = .{};
    defer composer.deinit(alloc);
    composer.begin(.composer, std.math.maxInt(usize));
    try composer.ingestDecodedSlice(alloc, "\x01\xff\x02");
    try std.testing.expectEqual(@as(usize, 1), composer.buffer.items.len);
    composer.resetWithTrace(.invalid_utf8);

    var sign_in: State = .{};
    defer sign_in.deinit(alloc);
    sign_in.begin(.auth_picker, 64);
    try sign_in.ingestDecodedSlice(alloc, "\x01\x02\xffab\x03");
    try std.testing.expectEqual(@as(usize, 3), sign_in.buffer.items.len);
    sign_in.resetSecretWithTrace(.invalid_utf8);

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=3 reason=invalid_utf8"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "sign-in paste dropped bytes=6 reason=invalid_utf8"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, trace, "paste dropped"));
}

test "a decoded paste whose copy fails after filtered bytes still counts every byte it brought" {
    // The filter drops the two control bytes, so the first allocation, and
    // the failure, come at the third byte.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var state: State = .{};
    defer state.deinit(failing.allocator());
    state.begin(.composer, std.math.maxInt(usize));
    try std.testing.expectError(error.OutOfMemory, state.ingestDecodedSlice(failing.allocator(), "\x01\x02hello"));
    try std.testing.expectEqual(@as(usize, 0), state.buffer.items.len);
    try std.testing.expectEqual(@as(usize, 7), state.carried_bytes);
}

test "a decoded paste whose buffer fails to grow partway still counts every byte it brought" {
    // The buffer's first block fills, and growing it fails partway through.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var state: State = .{};
    defer state.deinit(failing.allocator());
    state.begin(.composer, std.math.maxInt(usize));
    const text: [4096]u8 = @splat('a');
    try std.testing.expectError(error.OutOfMemory, state.ingestDecodedSlice(failing.allocator(), &text));
    try std.testing.expect(state.buffer.items.len > 0 and state.buffer.items.len < text.len);
    try std.testing.expectEqual(text.len, state.carried_bytes);
}

test "deinit traces an active capture once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "paste-deinit.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "input");

    {
        var decision: State = .{};
        decision.begin(.decision_prompt, std.math.maxInt(usize));
        decision.deinit(alloc);
    }

    {
        var composer: State = .{};
        composer.begin(.composer, std.math.maxInt(usize));
        try composer.ingestDecodedSlice(alloc, "pending");
        composer.deinit(alloc);
    }

    debug_trace.shutdown();
    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "decision prompt paste dropped bytes=0 reason=shutdown"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "composer paste dropped bytes=7 reason=shutdown"));
}

test "paste_framing ingest decoded slice keeps embedded end marker bytes except esc and shares owner rules" {
    const alloc = std.testing.allocator;

    var composer: State = .{};
    defer composer.deinit(alloc);
    composer.begin(.composer, 64);
    try composer.ingestDecodedSlice(alloc, "before\x1b[201~after\t\r\n\x01");
    try std.testing.expectEqualStrings("before[201~after\t\r\n", composer.buffer.items);
    try std.testing.expectEqual(BoundaryState.capturing, composer.boundary);
    try std.testing.expectEqual(@as(usize, 0), composer.overflow_bytes);

    var question: State = .{};
    defer question.deinit(alloc);
    question.begin(.question_freeform, 64);
    try question.ingestDecodedSlice(alloc, "one\t\x1b[201~two\r\x03");
    try std.testing.expectEqualStrings("one [201~two\r", question.buffer.items);

    var amendment: State = .{};
    defer amendment.deinit(alloc);
    amendment.begin(.approval_amendment, 64);
    try amendment.ingestDecodedSlice(alloc, "a\t\r\n\x1b[201~b\x03");
    try std.testing.expectEqualStrings("a\t\r\n[201~b", amendment.buffer.items);

    var decision: State = .{};
    defer decision.deinit(alloc);
    decision.begin(.decision_prompt, std.math.maxInt(usize));
    const decision_payload = "abc" ++ paste_end_marker ++ "xyz";
    try decision.ingestDecodedSlice(alloc, decision_payload);
    try std.testing.expectEqual(decision_payload.len, decision.decision_bytes);
    try std.testing.expectEqual(BoundaryState.capturing, decision.boundary);

    var limited: State = .{};
    defer limited.deinit(alloc);
    limited.begin(.composer, 3);
    try limited.ingestDecodedSlice(alloc, "abcd\x01");
    try std.testing.expectEqualStrings("abc", limited.buffer.items);
    try std.testing.expectEqual(@as(usize, 1), limited.overflow_bytes);
    try std.testing.expectEqual(@as(usize, 4), limited.attemptedBytes());

    var secret: State = .{};
    defer secret.deinit(alloc);
    secret.begin(.auth_code, 64);
    try secret.ingestDecodedSlice(alloc, "code\t\r\n-1\x1b[201~");
    try std.testing.expectEqualStrings("code-1[201~", secret.buffer.items);
    secret.beginHandling();
    secret.finishSecretHandled();
    for (secret.buffer.allocatedSlice()) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

const fuzz_input_bytes = 4096;
const fuzz_composer_limit_bytes = 8;
const fuzz_prompt_limit_bytes = 64;

fn expectKeptBytesAccepted(owner: Owner, state: *const State) !void {
    try std.testing.expect(state.buffer.items.len <= state.buffer_limit);
    try std.testing.expect(state.carried_bytes >= state.buffer.items.len);
    for (state.buffer.items) |byte| {
        try std.testing.expect(acceptsPastedByte(owner, byte));
    }
}

/// An empty paste, one that is only its end marker, carries no bytes.
fn expectEmptyPasteCarriesNothing(alloc: Allocator, owner: Owner, buffer_limit: usize) !void {
    var empty: State = .{};
    defer empty.deinit(alloc);
    empty.begin(owner, buffer_limit);
    for (paste_end_marker) |byte| {
        try empty.consumeByte(alloc, byte);
    }
    try std.testing.expectEqual(@as(usize, 0), empty.broughtBytes());
    try std.testing.expectEqual(@as(usize, 0), empty.buffer.items.len);
}

/// A paste still capturing when its bytes stop ends once it has had none for
/// `paste_stall_ms`, whatever its owner, so no paste keeps the person's keys.
fn expectOpenPasteStalls(state: *State) !void {
    if (!state.active() or state.boundary != .capturing) return;
    try std.testing.expect(!state.stalled(1));
    try std.testing.expect(state.stalled(1 + paste_stall_ms));
}

// Each path gets its own State: ingestDecodedSlice asserts that no byte of a
// paste is still waiting on an end marker.
fn expectOwnerLawsOnInput(owner: Owner, buffer_limit: usize, input: []const u8) !void {
    const alloc = std.testing.allocator;
    try expectEmptyPasteCarriesNothing(alloc, owner, buffer_limit);

    var consumed: State = .{};
    defer consumed.deinit(alloc);
    consumed.begin(owner, buffer_limit);
    consumed.noteStarted(0);
    for (input) |byte| {
        try consumed.consumeByte(alloc, byte);
        try expectKeptBytesAccepted(owner, &consumed);
    }
    try expectOpenPasteStalls(&consumed);

    var ingested: State = .{};
    defer ingested.deinit(alloc);
    ingested.begin(owner, buffer_limit);
    try ingested.ingestDecodedSlice(alloc, input);
    try expectKeptBytesAccepted(owner, &ingested);
}

fn beginComposerPaste(state: *State, key_entry_held: bool) void {
    state.begin(.composer, fuzz_composer_limit_bytes);
    state.key_entry_held = key_entry_held;
    state.noteStarted(0);
}

/// A held paste frames its bytes exactly as an open one, and no buffer ever
/// holds one of them.
fn expectHeldFramesAsOpen(held: *const State, open: *const State) !void {
    try std.testing.expectEqual(@as(usize, 0), held.buffer.capacity);
    try std.testing.expectEqual(open.boundary, held.boundary);
    try std.testing.expectEqual(open.seen_bytes, held.seen_bytes);
    try std.testing.expectEqual(open.carried_bytes, held.carried_bytes);
    try std.testing.expectEqual(open.end_match_len, held.end_match_len);
    try std.testing.expectEqual(open.continuation_match_len, held.continuation_match_len);
    try std.testing.expectEqual(open.unsafe_suffix_bytes, held.unsafe_suffix_bytes);
    try std.testing.expectEqual(open.settleDeliveryEpoch(), held.settleDeliveryEpoch());
}

/// A composer paste that began while a key entry held the composer
/// (`key_entry_held`) may be the key: it keeps no byte, yet finds its end
/// marker, settles, and stalls as any composer paste does.
fn expectHeldComposerLawsOnInput(input: []const u8) !void {
    const alloc = std.testing.allocator;

    var empty: State = .{};
    defer empty.deinit(alloc);
    beginComposerPaste(&empty, true);
    for (paste_end_marker) |byte| try empty.consumeByte(alloc, byte);
    try std.testing.expectEqual(@as(usize, 0), empty.broughtBytes());
    try std.testing.expectEqual(@as(usize, 0), empty.buffer.capacity);
    try std.testing.expectEqual(BoundaryState.end_candidate, empty.boundary);

    var held: State = .{};
    defer held.deinit(alloc);
    var open: State = .{};
    defer open.deinit(alloc);
    beginComposerPaste(&held, true);
    beginComposerPaste(&open, false);
    for (input) |byte| {
        try held.consumeByte(alloc, byte);
        try open.consumeByte(alloc, byte);
        try expectHeldFramesAsOpen(&held, &open);
    }
    try expectOpenPasteStalls(&held);

    var held_ingested: State = .{};
    defer held_ingested.deinit(alloc);
    var open_ingested: State = .{};
    defer open_ingested.deinit(alloc);
    beginComposerPaste(&held_ingested, true);
    beginComposerPaste(&open_ingested, false);
    try held_ingested.ingestDecodedSlice(alloc, input);
    try open_ingested.ingestDecodedSlice(alloc, input);
    try expectHeldFramesAsOpen(&held_ingested, &open_ingested);
}

fn fuzzPasteFraming(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buffer: [fuzz_input_bytes]u8 = undefined;
    const input = input_buffer[0..@intCast(smith.slice(&input_buffer))];
    // Every owner a paste can have, so a new one is checked too.
    for (std.enums.values(Owner)) |owner| {
        const limit: usize = if (owner == .composer) fuzz_composer_limit_bytes else fuzz_prompt_limit_bytes;
        try expectOwnerLawsOnInput(owner, limit, input);
    }
    // A full key field has no room left.
    try expectOwnerLawsOnInput(.auth_picker, 0, input);
    try expectHeldComposerLawsOnInput(input);
}

test "paste_framing keeps its laws on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzPasteFraming, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "plain text\n",
            "before\x1b[201~after",
            "one\r\ntwo\r\n",
            "first\x1b[201~\x1b[200~second\x1b[201~",
        }) ++ @import("fuzz_corpus").paste_framing.*),
    });
}

test "every saved input of the paste_framing fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").paste_framing, fuzz_input_bytes);
}

fn readTraceFileForTest(alloc: Allocator, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 8192);
}
