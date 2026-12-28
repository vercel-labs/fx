const std = @import("std");

pub const Position = struct {
    row: u16,
    col: u16,
};

const ResponseParseError = error{
    CursorPositionUnavailable,
};

pub const Protocol = enum {
    private,
    ansi_tagged,
};

// A resize probe emits adjacent reports at columns 1 and 2. A single
// CPR-shaped input sequence is forwarded; only the matching pair is terminal
// protocol traffic.
const first_tag_column: u16 = 1;
pub const confirmation_tag_column: u16 = 2;
const max_response_bytes = 16;
const max_candidate_bytes = 64;
const max_deferred_bytes = max_response_bytes + max_candidate_bytes;
const max_forward_bytes = max_deferred_bytes + 1;
const max_outstanding_probes: u8 = 8;
pub const response_idle_timeout_ms: i64 = 100;
/// Non-blocking external-clear probes never hold input or frames (`RULES.md` H3),
/// so they wait 400 ms of silence to keep external-clear detection alive across
/// 120-300 ms SSH links and split CPR reads without leaking fragments.
pub const native_clear_idle_timeout_ms: i64 = 400;
const min_resumed_late_window_ms: i64 = 50;
/// Late-discard window used ONLY after a partial CSI introducer or col-1 half
/// was already observed before timeout, so slow links with 1000–2000 ms chunk
/// gaps still discard the late CPR tail cleanly without affecting silent
/// terminals (`RULES.md` A4, RULES D9).
const late_csi_discard_timeout_ms: i64 = 2_500;
/// Normal escape idle timeout used to flush a lone held `0x1b` during
/// `.discarding_late` without closing the late-reply window (matches
/// `input_action.escape_timeout_ms`, `RULES.md` H3, RULES D6).
const lone_escape_idle_timeout_ms: i64 = 30;

pub const ForwardBytes = struct {
    storage: [max_forward_bytes]u8 = undefined,
    len: u8 = 0,
    /// Leading bytes in `storage[0..len]` that were held as a partial CPR
    /// candidate or orphaned late CPR tail before release (`RULES.md` S1).
    held_prefix_len: u8 = 0,
    /// Leading bytes in `storage[0..len]` that were held across a read
    /// delivery boundary before a rejecting byte triggered forwarding
    /// (`RULES.md` D9, RULES S1).
    gap_prefix_len: u8 = 0,
    held_across_gap: bool = false,

    pub fn slice(self: *const ForwardBytes) []const u8 {
        return self.storage[0..self.len];
    }
};

pub const FeedResult = union(enum) {
    pending,
    forward: ForwardBytes,
    position: Position,
    late_response,
};

pub const PollResult = enum {
    none,
    probe_timed_out,
    late_window_expired,
};

const Mode = enum {
    idle,
    waiting,
    discarding_late,
    waiting_for_paste_end,
    discarding_late_for_paste_end,
};

const CandidateStatus = union(enum) {
    prefix,
    complete: Position,
    invalid,
};

pub const Parser = struct {
    mode: Mode = .idle,
    protocol: Protocol = .private,
    deadline_ms: i64 = 0,
    idle_timeout_ms: i64 = response_idle_timeout_ms,
    waiting_count: u8 = 0,
    discarding_count: u8 = 0,
    /// Set when a probe timed out while holding a partial candidate so trailing
    /// CPR-tail bytes arriving during `.discarding_late` carry replay provenance
    /// and can never authorize a decision or auth surface (`RULES.md` S1).
    /// Monotonic count of cursor probes started by this parser (`begin` or
    /// `beginOrQueueWithTimeout`) so the decision CPR drain fence knows
    /// whether any native-clear or resize cursor probe ran since the last
    /// completed fence (`RULES.md` S1).
    probes_started: u64 = 0,
    abandoned_tail: [max_candidate_bytes]u8 = undefined,
    abandoned_tail_len: u8 = 0,
    abandoned_tail_prefix_len: u8 = 0,
    abandoned_tail_held_across_gap: bool = false,
    abandoned_col1_row: ?u16 = null,
    late_activity_now_ms: i64 = 0,
    late_extensions_remaining: u8 = 0,
    lone_escape_deadline_ms: i64 = 0,
    late_candidate_saved_deadline_ms: ?i64 = null,
    late_candidate_saved_extensions: u8 = 0,
    /// Set whenever a CPR (or abandoned CPR tail) completes or mismatches across
    /// a read delivery boundary so focused decision surfaces latch their sticky
    /// dropped-input guard (`RULES.md` S1).
    completed_across_gap: bool = false,
    /// Set when `abandoned_tail` consumes a grammar-verified CPR completion whose
    /// ambiguous paste-start prefix had already been handed to
    /// `terminal_action_decoder`, so the decoder can clear that stale prefix.
    consumed_deferred_prefix: bool = false,
    /// Updated by the host before `feed` so focused decision/auth surfaces never
    /// pass interleaved bytes around an unfinished probe candidate (`RULES.md` S1).
    decision_surface_active: bool = false,
    /// True for interactive runtime probes (`beginOrQueueWithTimeout`) so
    /// user typing interleaved mid-split-CPR passes through cleanly without
    /// altering launch-cursor verbatim buffering (`begin`).
    preserve_interleaved_typing: bool = false,
    /// Remaining continuation bytes expected for an in-progress multi-byte
    /// UTF-8 character so UTF-8 bytes in `0x80..0x9F` (such as `0x9B` in
    /// `国` `E5 9B BD` or `ě` `C4 9B`) pass straight through instead of being
    /// treated as an 8-bit C1 CSI introducer (`RULES.md` D9).
    utf8_continuations_remaining: u8 = 0,
    candidate: [max_candidate_bytes]u8 = undefined,
    candidate_len: u8 = 0,
    candidate_held_across_gap: bool = false,
    pending_response: [max_response_bytes]u8 = undefined,
    pending_response_len: u8 = 0,
    pending_held_across_gap: bool = false,
    pending_position: ?Position = null,
    deferred: [max_deferred_bytes]u8 = undefined,
    deferred_start: u8 = 0,
    deferred_len: u8 = 0,
    deferred_input_in_flight: bool = false,

    pub fn begin(self: *Parser, protocol: Protocol, deadline_ms: i64) !void {
        if (!self.canBegin()) return error.CursorProbeBusy;
        self.mode = .waiting;
        self.protocol = protocol;
        self.deadline_ms = deadline_ms;
        self.idle_timeout_ms = response_idle_timeout_ms;
        self.waiting_count = 1;
        self.discarding_count = 0;
        self.clearAbandonedState();
        self.preserve_interleaved_typing = false;
        self.probes_started +|= 1;
        self.candidate_len = 0;
        self.candidate_held_across_gap = false;
        self.pending_response_len = 0;
        self.pending_held_across_gap = false;
        self.pending_position = null;
        self.completed_across_gap = false;
    }

    pub fn canBeginOrQueue(self: *const Parser, protocol: Protocol) bool {
        if (self.canBegin()) return true;
        return self.mode == .waiting and
            self.protocol == protocol and
            self.waiting_count < max_outstanding_probes and
            self.deferred_start == self.deferred_len and
            !self.deferred_input_in_flight;
    }

    /// Starts a probe with a caller-chosen idle timeout when idle, or increments
    /// the bounded FIFO count when a same-protocol probe is already waiting so
    /// pipelined replies stay matched in order without leaking into user input.
    pub fn beginOrQueueWithTimeout(
        self: *Parser,
        protocol: Protocol,
        now_ms: i64,
        idle_timeout_ms: i64,
    ) !void {
        if (self.mode == .idle) {
            try self.begin(protocol, addMillis(now_ms, idle_timeout_ms));
            self.idle_timeout_ms = idle_timeout_ms;
            self.preserve_interleaved_typing = protocol == .ansi_tagged;
            return;
        }
        if (!self.canBeginOrQueue(protocol)) return error.CursorProbeBusy;
        self.waiting_count += 1;
        self.probes_started +|= 1;
        if (protocol == .ansi_tagged) self.preserve_interleaved_typing = true;
    }

    pub fn cancel(self: *Parser) void {
        self.deferProbeBytes();
        self.mode = .idle;
        self.deadline_ms = 0;
        self.idle_timeout_ms = response_idle_timeout_ms;
        self.waiting_count = 0;
        self.discarding_count = 0;
        self.clearAbandonedState();
    }

    /// Moves any held candidate bytes into the deferred queue without leaving
    /// `.waiting` or `.discarding_late`, so a lone Escape key flushes on its
    /// idle timeout while the parser still accepts or discards a later answer.
    pub fn flushPendingCandidate(self: *Parser) void {
        if (self.mode != .waiting and self.mode != .discarding_late) return;
        self.deferProbeBytes();
        self.lone_escape_deadline_ms = 0;
    }

    pub fn canBegin(self: *const Parser) bool {
        return self.mode == .idle and
            self.deferred_start == self.deferred_len and
            !self.deferred_input_in_flight;
    }

    pub fn interceptsInput(self: *const Parser) bool {
        return self.mode != .idle;
    }

    pub fn isWaiting(self: *const Parser) bool {
        return self.mode == .waiting or self.mode == .waiting_for_paste_end;
    }

    /// Whether this parser is actively waiting for or discarding a late private
    /// DECXCPR (`CSI ? row ; col R`) reply (`RULES.md` S1).
    pub fn expectsPrivateResponse(self: *const Parser) bool {
        return self.protocol == .private and (self.mode == .waiting or self.mode == .discarding_late);
    }

    pub fn hasPendingInput(self: *const Parser) bool {
        return self.candidate_len > 0 or
            self.pending_response_len > 0 or
            self.deferred_start < self.deferred_len or
            self.deferred_input_in_flight;
    }

    pub fn noteDeliveryEnd(self: *Parser) void {
        if (self.candidate_len > 0) {
            self.candidate_held_across_gap = true;
        }
        if (self.abandoned_tail_len > 0) {
            self.abandoned_tail_held_across_gap = true;
        }
    }

    pub fn setDecisionSurfaceActive(self: *Parser, active: bool) void {
        self.decision_surface_active = active;
    }

    pub fn takeCompletedAcrossGap(self: *Parser) bool {
        const hit = self.completed_across_gap;
        self.completed_across_gap = false;
        return hit;
    }

    pub fn takeConsumedDeferredPrefix(self: *Parser) bool {
        const hit = self.consumed_deferred_prefix;
        self.consumed_deferred_prefix = false;
        return hit;
    }

    pub fn noteInputActivity(self: *Parser, now_ms: i64) void {
        switch (self.mode) {
            .waiting => {
                // Resize probes (`.private`) refresh on any input backlog so a
                // burst ahead of the reply does not expire them prematurely.
                // Non-blocking external-clear probes (`.ansi_tagged`) only
                // refresh while a multi-byte CPR prefix or col-1/col-2 pair is
                // actively arriving, so ordinary user typing on a silent
                // terminal cannot keep a probe alive indefinitely (`RULES.md` H3).
                if (self.protocol == .private or self.candidate_len > 1 or self.pending_response_len > 0) {
                    self.deadline_ms = addMillis(now_ms, self.idle_timeout_ms);
                }
            },
            .discarding_late => {
                self.late_activity_now_ms = now_ms;
                self.syncLoneEscapeDeadline();
                if (candidateHasObservedCprBody(self.candidate[0..self.candidate_len]) or self.pending_response_len > 0) {
                    const next = addMillis(now_ms, self.idle_timeout_ms);
                    if (next > self.deadline_ms) {
                        self.saveLateCandidateDeadlineIfNeeded();
                        self.deadline_ms = next;
                    }
                }
            },
            .idle, .waiting_for_paste_end, .discarding_late_for_paste_end => {},
        }
    }

    pub fn suspendForPaste(self: *Parser) bool {
        const interrupted_measurement = switch (self.mode) {
            .idle, .waiting_for_paste_end, .discarding_late_for_paste_end => return false,
            .waiting => blk: {
                self.mode = .waiting_for_paste_end;
                break :blk true;
            },
            .discarding_late => blk: {
                self.mode = .discarding_late_for_paste_end;
                break :blk false;
            },
        };

        self.deadline_ms = 0;
        self.lone_escape_deadline_ms = 0;
        return interrupted_measurement;
    }

    pub fn resumeAfterPaste(self: *Parser, now_ms: i64) bool {
        const resumed_measurement = switch (self.mode) {
            .waiting_for_paste_end => blk: {
                self.mode = .waiting;
                break :blk true;
            },
            .discarding_late_for_paste_end => blk: {
                self.mode = .discarding_late;
                break :blk false;
            },
            .idle, .waiting, .discarding_late => return false,
        };
        self.deadline_ms = addMillis(now_ms, self.idle_timeout_ms);
        if (self.mode == .discarding_late) {
            self.late_activity_now_ms = now_ms;
            self.syncLoneEscapeDeadline();
        }
        return resumed_measurement;
    }

    fn holdsLoneEscape(self: *const Parser) bool {
        return self.candidate_len == 1 and
            self.candidate[0] == 0x1b and
            self.pending_response_len == 0;
    }

    fn syncLoneEscapeDeadline(self: *Parser) void {
        if (self.mode == .discarding_late and self.holdsLoneEscape()) {
            self.lone_escape_deadline_ms = addMillis(self.late_activity_now_ms, lone_escape_idle_timeout_ms);
        } else {
            self.lone_escape_deadline_ms = 0;
        }
    }

    fn loneEscapeFlushDue(self: *const Parser, now_ms: i64) bool {
        return self.mode == .discarding_late and
            self.holdsLoneEscape() and
            self.lone_escape_deadline_ms != 0 and
            now_ms >= self.lone_escape_deadline_ms and
            self.deferred_start == self.deferred_len and
            !self.deferred_input_in_flight;
    }

    /// Whether `poll` acts at `now_ms`: a probe or its late window has
    /// reached its deadline, or a lone held Esc in `.discarding_late` is due
    /// to flush.
    pub fn due(self: *const Parser, now_ms: i64) bool {
        return switch (self.mode) {
            .idle, .waiting_for_paste_end, .discarding_late_for_paste_end => false,
            .waiting => now_ms >= self.deadline_ms,
            .discarding_late => now_ms >= self.deadline_ms or self.loneEscapeFlushDue(now_ms),
        };
    }

    pub fn poll(self: *Parser, now_ms: i64) PollResult {
        if (!self.due(now_ms)) return .none;

        return switch (self.mode) {
            .idle, .waiting_for_paste_end, .discarding_late_for_paste_end => unreachable,
            .waiting => blk: {
                self.captureAbandonedState(now_ms);
                self.deferProbeBytes();
                self.discarding_count = self.waiting_count;
                self.waiting_count = 0;
                self.mode = .discarding_late;
                const late_window_ms = if (self.abandoned_tail_len > 0 or self.abandoned_col1_row != null)
                    late_csi_discard_timeout_ms
                else
                    self.idle_timeout_ms;
                self.deadline_ms = addMillis(now_ms, late_window_ms);
                break :blk .probe_timed_out;
            },
            .discarding_late => blk: {
                if (now_ms < self.deadline_ms) {
                    if (self.loneEscapeFlushDue(now_ms)) {
                        self.flushPendingCandidate();
                    }
                    break :blk .none;
                }
                self.deferAbandonedTailBytes();
                self.deferProbeBytes();
                self.clearAbandonedState();
                self.discarding_count = 0;
                self.mode = .idle;
                self.deadline_ms = 0;
                self.idle_timeout_ms = response_idle_timeout_ms;
                break :blk .late_window_expired;
            },
        };
    }

    pub fn expire(self: *Parser, now_ms: i64) bool {
        if (self.mode != .waiting) return false;
        self.captureAbandonedState(now_ms);
        self.deferProbeBytes();
        self.discarding_count = self.waiting_count;
        self.waiting_count = 0;
        self.mode = .discarding_late;
        const late_window_ms = if (self.abandoned_tail_len > 0 or self.abandoned_col1_row != null)
            late_csi_discard_timeout_ms
        else
            self.idle_timeout_ms;
        self.deadline_ms = addMillis(now_ms, late_window_ms);
        return true;
    }

    /// Refreshes the late-response discard window after a job-control resume so
    /// an unread pre-suspend CPR reply waiting in the PTY buffer is discarded
    /// safely instead of leaking bytes into user input (`RULES.md` H3).
    /// A terminal with a known answer time keeps the window only that long, as
    /// an external clear stays unseen while it is open. A half-read reply keeps
    /// the full window, so its held bytes never take the next typed key.
    pub fn refreshLateWindow(self: *Parser, now_ms: i64, known_rtt_ms: ?i64) void {
        if (self.mode != .discarding_late) return;
        const window_ms = if (self.abandoned_tail_len > 0 or self.abandoned_col1_row != null)
            late_csi_discard_timeout_ms
        else if (known_rtt_ms) |rtt_ms|
            @min(self.idle_timeout_ms, @max(min_resumed_late_window_ms, rtt_ms *| 2))
        else
            self.idle_timeout_ms;
        self.deadline_ms = addMillis(now_ms, window_ms);
        self.late_activity_now_ms = now_ms;
        self.late_candidate_saved_deadline_ms = null;
    }

    fn clearAbandonedState(self: *Parser) void {
        self.abandoned_tail_len = 0;
        self.abandoned_tail_prefix_len = 0;
        self.abandoned_tail_held_across_gap = false;
        self.abandoned_col1_row = null;
        self.late_activity_now_ms = 0;
        self.late_extensions_remaining = 0;
        self.lone_escape_deadline_ms = 0;
        self.late_candidate_saved_deadline_ms = null;
        self.late_candidate_saved_extensions = 0;
    }

    /// Whether `bytes` is a prefix of the bracketed-paste start marker
    /// `ESC [ 200 ~` (`ESC [`, `ESC [ 2`, `ESC [ 20`, or `ESC [ 200`).
    /// Ambiguous paste-start prefixes must be handed to `terminal_action_decoder`
    /// at probe timeout so `holdsPasteStartMarkerDigits` and `LateMarker`
    /// preserve paste framing across arbitrary gaps (`RULES.md` A4, RULES D9, RULES S1).
    fn isPasteStartMarkerPrefix(bytes: []const u8) bool {
        const marker = "\x1b[200~";
        return bytes.len >= 2 and bytes.len < marker.len and std.mem.startsWith(u8, marker, bytes);
    }

    fn captureAbandonedState(self: *Parser, now_ms: i64) void {
        self.clearAbandonedState();
        self.late_activity_now_ms = now_ms;
        self.late_extensions_remaining = 8;
        const cand = self.candidate[0..self.candidate_len];
        if (candidateHasCsiIntroducer(cand)) {
            @memcpy(self.abandoned_tail[0..self.candidate_len], cand);
            self.abandoned_tail_len = self.candidate_len;
            self.abandoned_tail_prefix_len = self.candidate_len;
            // Any prefix retained across the 400 ms probe timeout was by
            // definition held across a timing gap (`RULES.md` S1).
            self.abandoned_tail_held_across_gap = true;
            // Ambiguous paste-start prefixes (`ESC[`, `ESC[2`, `ESC[20`,
            // `ESC[200`) ALWAYS defer to `terminal_action_decoder` so its
            // `LateMarker` framing owner stays intact (`RULES.md` S1),
            // while `abandoned_tail` keeps a read-only grammar shadow to consume
            // slow CPR tails (`k=2..5`, up to 2000 ms gaps). Non-paste CPR
            // prefixes stay solely in `abandoned_tail` until verified or
            // deferred at late-window expiry (`RULES.md` A4, RULES D9).
            if (self.protocol == .ansi_tagged and !isPasteStartMarkerPrefix(cand)) {
                self.abandoned_tail_prefix_len = 0;
                self.candidate_len = 0;
                self.candidate_held_across_gap = false;
            }
        }
        if (self.pending_position) |pending| {
            self.abandoned_col1_row = pending.row;
            if (self.pending_held_across_gap) self.abandoned_tail_held_across_gap = true;
            if (self.protocol == .ansi_tagged) {
                self.pending_response_len = 0;
                self.pending_position = null;
                self.pending_held_across_gap = false;
            }
        }
    }

    /// Hands any un-deferred abandoned prefix bytes to `deferred` when the late
    /// window expires without ever seeing a grammar-verified CPR completion, so
    /// non-CPR sequences are never silently discarded (`RULES.md` D9).
    fn deferAbandonedTailBytes(self: *Parser) void {
        if (self.abandoned_tail_len <= self.abandoned_tail_prefix_len) return;
        if (self.deferred_start != self.deferred_len or self.pending_response_len > 0 or self.candidate_len > 0) return;
        const extra = self.abandoned_tail[self.abandoned_tail_prefix_len..self.abandoned_tail_len];
        @memcpy(self.deferred[0..extra.len], extra);
        self.deferred_start = 0;
        self.deferred_len = @intCast(extra.len);
        self.abandoned_tail_len = 0;
        self.abandoned_tail_prefix_len = 0;
        self.abandoned_tail_held_across_gap = false;
    }

    fn saveLateCandidateDeadlineIfNeeded(self: *Parser) void {
        if (self.late_candidate_saved_deadline_ms != null) return;
        if (self.abandoned_tail_len > 0 or self.abandoned_col1_row != null or self.pending_position != null) return;
        self.late_candidate_saved_deadline_ms = self.deadline_ms;
        self.late_candidate_saved_extensions = self.late_extensions_remaining;
    }

    fn restoreLateCandidateDeadline(self: *Parser) void {
        const saved = self.late_candidate_saved_deadline_ms orelse return;
        self.late_candidate_saved_deadline_ms = null;
        if (self.mode == .discarding_late and self.pending_response_len == 0 and self.abandoned_col1_row == null) {
            self.deadline_ms = saved;
            self.late_extensions_remaining = self.late_candidate_saved_extensions;
        }
        self.late_candidate_saved_extensions = 0;
    }

    fn extendLateWindowForObservedCpr(self: *Parser) void {
        if (self.mode != .discarding_late or self.late_extensions_remaining == 0) return;
        const extended = addMillis(self.late_activity_now_ms, late_csi_discard_timeout_ms);
        if (extended > self.deadline_ms) {
            self.saveLateCandidateDeadlineIfNeeded();
            self.deadline_ms = extended;
            self.late_extensions_remaining -= 1;
        }
    }

    fn candidateHasCsiIntroducer(bytes: []const u8) bool {
        if (bytes.len == 0) return false;
        if (bytes[0] == 0x9b) return true;
        return bytes.len >= 2 and bytes[0] == 0x1b and bytes[1] == '[';
    }

    fn candidateHasObservedCprBody(bytes: []const u8) bool {
        const param_start = csiParameterStart(bytes) orelse return false;
        if (param_start == std.math.maxInt(usize)) return false;
        return bytes.len > param_start;
    }

    fn isInterleavedUserByteInCsi(candidate: []const u8, byte: u8) bool {
        if (!candidateHasCsiIntroducer(candidate)) return false;
        const param_start: usize = if (candidate[0] == 0x9b) 1 else 2;
        const params = candidate[param_start..];
        const semi_opt = std.mem.findScalar(u8, params, ';');
        // Once `;` has been seen, only a tagged col-1 or col-2 prefix (`;`, `;1`,
        // `;2`) can still be our CPR reply; other columns like `\x1b[3;9` must
        // fall through to normal invalidation so non-CPR sequences stay verbatim.
        if (semi_opt) |semi| {
            if (!isTaggedColumnPrefix(params[semi + 1 ..])) {
                return false;
            }
        }
        if (byte < 0x20 or byte == 0x7f or byte == 0x9b) return false;
        if (byte == '?') return false;
        if (byte == ';') {
            // `;` can continue CPR only after row digits and before any prior `;`.
            if (semi_opt != null or params.len == 0) return true;
            return false;
        }
        if (byte == 'R') {
            // `R` can finish CPR only after `;1` or `;2`.
            if (semi_opt) |semi| {
                const col_part = params[semi + 1 ..];
                if (std.mem.eql(u8, col_part, "1") or std.mem.eql(u8, col_part, "2")) return false;
            }
            return true;
        }
        if (byte >= '0' and byte <= '9') return false;
        if (byte >= 'A' and byte <= 'Z') return false;
        if (byte == '~' or byte == '<' or byte == '>' or byte == '=' or byte == ':' or byte == '$' or byte == '!') return false;
        if (byte == 'u' and candidate.len > param_start) return false;
        return true;
    }

    fn utf8ExpectedContinuations(byte: u8) u8 {
        return switch (byte) {
            0xC2...0xDF => 1,
            0xE0...0xEF => 2,
            0xF0...0xF4 => 3,
            else => 0,
        };
    }

    fn forwardUserByteTrackingUtf8(self: *Parser, byte: u8) FeedResult {
        if (self.utf8_continuations_remaining > 0 and byte >= 0x80 and byte <= 0xBF) {
            self.utf8_continuations_remaining -= 1;
        } else {
            self.utf8_continuations_remaining = utf8ExpectedContinuations(byte);
        }
        return forwardByte(byte);
    }

    fn feedAbandonedTail(self: *Parser, byte: u8) ?FeedResult {
        if (!self.decision_surface_active and self.preserve_interleaved_typing and isInterleavedUserByteInCsi(self.abandoned_tail[0..self.abandoned_tail_len], byte)) {
            return self.forwardUserByteTrackingUtf8(byte);
        }
        if (byte == 0x1b or byte == 0x9b) {
            // A fresh escape/CSI introducer starts a new candidate (e.g. col-2
            // after an unanswered partial col-1). Release any newly buffered tail
            // bytes untrusted and let the normal parser classify `byte`.
            const extra_start = self.abandoned_tail_prefix_len;
            const extra_len = self.abandoned_tail_len - extra_start;
            const across_gap = self.abandoned_tail_held_across_gap;
            if (across_gap) self.completed_across_gap = true;
            self.abandoned_tail_len = 0;
            self.abandoned_tail_prefix_len = 0;
            self.abandoned_tail_held_across_gap = false;
            if (extra_len == 0) return null;
            var forwarded = ForwardBytes{};
            @memcpy(forwarded.storage[0..extra_len], self.abandoned_tail[extra_start..][0..extra_len]);
            forwarded.len = extra_len;
            forwarded.held_prefix_len = extra_len;
            forwarded.held_across_gap = across_gap;
            forwarded.gap_prefix_len = if (across_gap) extra_len else 0;
            self.candidate[0] = byte;
            self.candidate_len = 1;
            return .{ .forward = forwarded };
        }
        if (self.abandoned_tail_len < self.abandoned_tail.len) {
            self.abandoned_tail[self.abandoned_tail_len] = byte;
            self.abandoned_tail_len += 1;
            const status = switch (self.protocol) {
                .private => classifyPrivateCandidate(self.abandoned_tail[0..self.abandoned_tail_len]),
                .ansi_tagged => classifyAnsiCandidate(self.abandoned_tail[0..self.abandoned_tail_len]),
            };
            switch (status) {
                .prefix => {
                    if (self.abandoned_tail_held_across_gap) self.completed_across_gap = true;
                    self.extendLateWindowForObservedCpr();
                    return .pending;
                },
                .complete => |position| {
                    const had_deferred_prefix = self.abandoned_tail_prefix_len > 0;
                    const across_gap = self.abandoned_tail_held_across_gap;
                    self.abandoned_tail_len = 0;
                    self.abandoned_tail_prefix_len = 0;
                    self.abandoned_tail_held_across_gap = false;
                    if (position.col == first_tag_column) {
                        if (had_deferred_prefix) self.consumed_deferred_prefix = true;
                        if (across_gap) self.completed_across_gap = true;
                        self.abandoned_col1_row = position.row;
                        self.extendLateWindowForObservedCpr();
                        return .pending;
                    }
                    if (position.col == confirmation_tag_column) {
                        if (had_deferred_prefix) self.consumed_deferred_prefix = true;
                        if (across_gap) self.completed_across_gap = true;
                        self.abandoned_col1_row = null;
                        return self.complete(position);
                    }
                    if (across_gap) self.completed_across_gap = true;
                    return .pending;
                },
                .invalid => {},
            }
        }
        // Byte disproved the abandoned CPR tail: release only the newly seen
        // bytes (never re-emit the already-deferred prefix). Preserve read-gap
        // evidence via `completed_across_gap` before clearing so decision
        // surfaces latch their sticky guard even when the replay decodes to
        // `.ignore` without `discarded.all` (`RULES.md` S1). Keep fresh
        // Ctrl+C (`0x03`) trusted (matching `main`'s immediate Deny/cancel)
        // and keep deferred paste-start completions (`~`) trusted so
        // `terminal_action_decoder` opens bracketed paste cleanly.
        const extra_start = self.abandoned_tail_prefix_len;
        const extra_len = self.abandoned_tail_len - extra_start;
        const had_deferred_prefix = self.abandoned_tail_prefix_len > 0;
        const across_gap = self.abandoned_tail_held_across_gap;
        const is_deferred_paste_start = had_deferred_prefix and byte == '~';
        if (across_gap and !is_deferred_paste_start) self.completed_across_gap = true;
        self.abandoned_tail_len = 0;
        self.abandoned_tail_prefix_len = 0;
        self.abandoned_tail_held_across_gap = false;
        var forwarded = ForwardBytes{};
        @memcpy(forwarded.storage[0..extra_len], self.abandoned_tail[extra_start..][0..extra_len]);
        forwarded.len = extra_len;
        forwarded.held_prefix_len = if (is_deferred_paste_start)
            0
        else if (byte == 0x03)
            extra_len - 1
        else
            extra_len;
        forwarded.held_across_gap = across_gap and !is_deferred_paste_start;
        forwarded.gap_prefix_len = if (forwarded.held_across_gap and extra_len > 1) extra_len - 1 else 0;
        return .{ .forward = forwarded };
    }

    pub fn feed(self: *Parser, byte: u8) FeedResult {
        if (!self.interceptsInput()) {
            return self.forwardUserByteTrackingUtf8(byte);
        }
        // Multi-byte UTF-8 continuations always pass straight through without
        // colliding with 8-bit C1 CSI (`0x9B`) or an in-progress CPR candidate.
        if (self.utf8_continuations_remaining > 0 and byte >= 0x80 and byte <= 0xBF) {
            self.utf8_continuations_remaining -= 1;
            return forwardByte(byte);
        }
        if (self.candidate_len == 0 and self.pending_response_len == 0) {
            if (self.utf8_continuations_remaining > 0) self.utf8_continuations_remaining = 0;
            const expected_cont = utf8ExpectedContinuations(byte);
            if (expected_cont > 0) {
                self.utf8_continuations_remaining = expected_cont;
                return forwardByte(byte);
            }
        }
        if (self.mode == .discarding_late and
            self.abandoned_tail_len > 0 and
            self.candidate_len == 0 and
            self.pending_response_len == 0)
        {
            if (self.feedAbandonedTail(byte)) |result| {
                self.syncLoneEscapeDeadline();
                return result;
            }
        }
        if (!self.decision_surface_active and self.preserve_interleaved_typing and (self.mode == .waiting or self.mode == .discarding_late)) {
            if (self.candidate_len > 0 and isInterleavedUserByteInCsi(self.candidate[0..self.candidate_len], byte)) {
                return self.forwardUserByteTrackingUtf8(byte);
            }
            if (self.candidate_len == 0 and self.pending_position != null and ((byte >= 0x20 and byte != 0x7f and byte != 0x9b) or byte == 0x1a or byte == 0x03 or byte == 0x04)) {
                return self.forwardUserByteTrackingUtf8(byte);
            }
        }
        const result = switch (self.protocol) {
            .private => self.feedPrivate(byte),
            .ansi_tagged => self.feedAnsiTagged(byte),
        };
        self.syncLoneEscapeDeadline();
        if (self.mode == .discarding_late and result == .pending and
            (candidateHasObservedCprBody(self.candidate[0..self.candidate_len]) or
                self.pending_position != null or
                (self.abandoned_col1_row != null and candidateHasCsiIntroducer(self.candidate[0..self.candidate_len]))))
        {
            self.extendLateWindowForObservedCpr();
        }
        return result;
    }

    pub fn takeDeferredByte(self: *Parser) ?u8 {
        std.debug.assert(!self.deferred_input_in_flight);
        if (self.deferred_start >= self.deferred_len) return null;
        const byte = self.deferred[self.deferred_start];
        self.deferred_start += 1;
        if (self.deferred_start == self.deferred_len) {
            self.deferred_start = 0;
            self.deferred_len = 0;
        }
        self.deferred_input_in_flight = true;
        return byte;
    }

    pub fn consumeDeferredInputDispatch(self: *Parser) bool {
        const in_flight = self.deferred_input_in_flight;
        self.deferred_input_in_flight = false;
        return in_flight;
    }

    fn feedPrivate(self: *Parser, byte: u8) FeedResult {
        if (self.candidate_len == self.candidate.len) {
            return self.forwardOverflow(byte);
        }
        const absorbed_after_gap = self.candidate_len > 0 and self.candidate_held_across_gap;
        self.candidate[self.candidate_len] = byte;
        self.candidate_len += 1;

        return switch (classifyPrivateCandidate(self.candidate[0..self.candidate_len])) {
            .prefix => blk: {
                if (absorbed_after_gap) self.completed_across_gap = true;
                break :blk .pending;
            },
            .complete => |position| self.handlePosition(position),
            .invalid => self.forwardInvalidCandidate(.private),
        };
    }

    fn feedAnsiTagged(self: *Parser, byte: u8) FeedResult {
        if (self.candidate_len == self.candidate.len) {
            return self.forwardOverflow(byte);
        }
        const absorbed_after_gap = self.candidate_len > 0 and self.candidate_held_across_gap;
        self.candidate[self.candidate_len] = byte;
        self.candidate_len += 1;

        return switch (classifyAnsiCandidate(self.candidate[0..self.candidate_len])) {
            .prefix => blk: {
                if (absorbed_after_gap) self.completed_across_gap = true;
                break :blk .pending;
            },
            .complete => |position| self.handlePosition(position),
            .invalid => self.forwardInvalidCandidate(.ansi_tagged),
        };
    }

    fn handlePosition(self: *Parser, position: Position) FeedResult {
        const pending = self.pending_position;
        if (pending) |first| {
            const across_gap = self.candidate_held_across_gap or self.pending_held_across_gap;
            if (position.row == first.row and position.col == confirmation_tag_column) {
                if (across_gap) self.completed_across_gap = true;
                self.candidate_len = 0;
                self.candidate_held_across_gap = false;
                self.pending_held_across_gap = false;
                return self.complete(first);
            }

            if (across_gap) self.completed_across_gap = true;
            var forwarded = ForwardBytes{};
            @memcpy(
                forwarded.storage[0..self.pending_response_len],
                self.pending_response[0..self.pending_response_len],
            );
            forwarded.len = self.pending_response_len;
            self.pending_response_len = 0;
            self.pending_position = null;
            self.pending_held_across_gap = false;

            if (position.col == first_tag_column) {
                self.storePendingPosition(position);
            } else {
                @memcpy(
                    forwarded.storage[forwarded.len..][0..self.candidate_len],
                    self.candidate[0..self.candidate_len],
                );
                forwarded.len += self.candidate_len;
                self.candidate_len = 0;
                self.candidate_held_across_gap = false;
            }
            forwarded.held_prefix_len = forwarded.len;
            if (across_gap) {
                forwarded.held_across_gap = true;
                forwarded.gap_prefix_len = forwarded.len;
            }
            return .{ .forward = forwarded };
        }

        if (position.col != first_tag_column) {
            if (self.mode == .discarding_late and position.col == confirmation_tag_column) {
                if (self.abandoned_col1_row) |abandoned_row| {
                    if (position.row == abandoned_row) {
                        if (self.candidate_held_across_gap) self.completed_across_gap = true;
                        self.abandoned_col1_row = null;
                        self.candidate_len = 0;
                        self.candidate_held_across_gap = false;
                        return self.complete(.{ .row = abandoned_row, .col = first_tag_column });
                    }
                }
            }
            // A complete CPR whose column did not match the expected col-1 tag
            // (for example, an orphaned col-2 report after a >400 ms gap on an
            // 8-bit C1 `0x9B` or 7-bit `ESC [` terminal) is terminal reply
            // output, never a user keystroke: release every byte untrusted
            // (`RULES.md` S1).
            const across_gap = self.candidate_held_across_gap;
            if (across_gap) self.completed_across_gap = true;
            var forwarded = ForwardBytes{};
            @memcpy(
                forwarded.storage[0..self.candidate_len],
                self.candidate[0..self.candidate_len],
            );
            forwarded.len = self.candidate_len;
            forwarded.held_prefix_len = forwarded.len;
            if (across_gap) {
                forwarded.held_across_gap = true;
                forwarded.gap_prefix_len = forwarded.len;
            }
            self.candidate_len = 0;
            self.candidate_held_across_gap = false;
            self.restoreLateCandidateDeadline();
            return .{ .forward = forwarded };
        }
        self.storePendingPosition(position);
        return .pending;
    }

    fn storePendingPosition(self: *Parser, position: Position) void {
        std.debug.assert(self.candidate_len <= self.pending_response.len);
        @memcpy(
            self.pending_response[0..self.candidate_len],
            self.candidate[0..self.candidate_len],
        );
        self.pending_response_len = self.candidate_len;
        self.pending_position = position;
        self.pending_held_across_gap = self.candidate_held_across_gap;
        if (self.candidate_held_across_gap) self.completed_across_gap = true;
        self.candidate_len = 0;
        self.candidate_held_across_gap = false;
        self.late_candidate_saved_deadline_ms = null;
        self.late_candidate_saved_extensions = 0;
    }

    fn complete(self: *Parser, position: Position) FeedResult {
        const prior_mode = self.mode;
        self.candidate_len = 0;
        self.candidate_held_across_gap = false;
        self.pending_response_len = 0;
        self.pending_held_across_gap = false;
        self.pending_position = null;
        self.lone_escape_deadline_ms = 0;
        self.late_candidate_saved_deadline_ms = null;
        self.late_candidate_saved_extensions = 0;
        if (prior_mode == .waiting or prior_mode == .waiting_for_paste_end) {
            if (self.waiting_count > 0) self.waiting_count -= 1;
            if (self.waiting_count == 0) {
                self.mode = .idle;
                self.deadline_ms = 0;
            }
            return .{ .position = position };
        }
        if (self.discarding_count > 0) self.discarding_count -= 1;
        if (self.discarding_count == 0) {
            self.mode = .idle;
            self.deadline_ms = 0;
        }
        return .late_response;
    }

    fn forwardInvalidCandidate(self: *Parser, protocol: Protocol) FeedResult {
        const bytes = self.candidate[0..self.candidate_len];
        const suffix_start = prefixSuffixStart(bytes, protocol);
        const forward_len = suffix_start orelse bytes.len;
        const prior_pending_len = self.pending_response_len;
        const lone_bare_esc = prior_pending_len == 0 and forward_len == 1 and bytes[0] == 0x1b;
        const across_gap = self.candidate_held_across_gap or self.pending_held_across_gap;
        if (across_gap and !lone_bare_esc) self.completed_across_gap = true;

        var forwarded = ForwardBytes{};
        if (self.pending_response_len > 0) {
            @memcpy(
                forwarded.storage[0..self.pending_response_len],
                self.pending_response[0..self.pending_response_len],
            );
            forwarded.len = self.pending_response_len;
            self.pending_response_len = 0;
            self.pending_position = null;
            self.pending_held_across_gap = false;
        }
        @memcpy(
            forwarded.storage[forwarded.len..][0..forward_len],
            bytes[0..forward_len],
        );
        forwarded.len += @intCast(forward_len);
        // Bytes released because a following byte DISPROVES the CPR grammar
        // stay trusted ONLY for non-C1 encodings (7-bit `ESC` sequences like
        // arrows `ESC [ B`, Home/End/PgDn, Kitty keys, `ESC [ 200 ~`, real
        // user `Esc` before CPR's `ESC`, or a fresh plain byte like `\r`).
        // Buffered 8-bit C1 (`0x9B`) candidates are never parsed as CSI by
        // `terminal_action_decoder` and are always released untrusted (RULES S1).
        const is_c1_csi_candidate = bytes.len > 0 and bytes[0] == 0x9b;
        forwarded.held_prefix_len = if (is_c1_csi_candidate)
            forwarded.len
        else
            prior_pending_len;
        forwarded.held_across_gap = self.candidate_held_across_gap;
        forwarded.gap_prefix_len = if (self.candidate_held_across_gap and forward_len > 1)
            @intCast(prior_pending_len + forward_len - 1)
        else
            0;

        if (suffix_start) |start| {
            const retained_len = bytes.len - start;
            @memmove(
                self.candidate[0..retained_len],
                bytes[start..],
            );
            self.candidate_len = @intCast(retained_len);
            self.candidate_held_across_gap = false;
            self.utf8_continuations_remaining = 0;
        } else {
            self.utf8_continuations_remaining = if (bytes.len > 0) utf8ExpectedContinuations(bytes[bytes.len - 1]) else 0;
            self.candidate_len = 0;
            self.candidate_held_across_gap = false;
        }
        if (prior_pending_len == 0) {
            self.restoreLateCandidateDeadline();
        }

        return .{ .forward = forwarded };
    }

    fn forwardOverflow(self: *Parser, byte: u8) FeedResult {
        var forwarded = ForwardBytes{};
        const prior_pending_len = self.pending_response_len;
        if (self.pending_response_len > 0) {
            @memcpy(
                forwarded.storage[0..self.pending_response_len],
                self.pending_response[0..self.pending_response_len],
            );
            forwarded.len = self.pending_response_len;
            self.pending_response_len = 0;
            self.pending_position = null;
            self.pending_held_across_gap = false;
        }
        @memcpy(
            forwarded.storage[forwarded.len..][0..self.candidate_len],
            self.candidate[0..self.candidate_len],
        );
        forwarded.len += self.candidate_len;
        forwarded.held_prefix_len = forwarded.len;
        forwarded.storage[forwarded.len] = byte;
        forwarded.len += 1;
        self.candidate_len = 0;
        self.candidate_held_across_gap = false;
        self.lone_escape_deadline_ms = 0;
        if (prior_pending_len == 0) {
            self.restoreLateCandidateDeadline();
        }
        return .{ .forward = forwarded };
    }

    fn deferProbeBytes(self: *Parser) void {
        if (self.pending_response_len == 0 and self.candidate_len == 0) return;
        const unread_len: usize = self.deferred_len - self.deferred_start;
        if (unread_len > 0 and self.deferred_start > 0) {
            @memmove(self.deferred[0..unread_len], self.deferred[self.deferred_start..self.deferred_len]);
        }
        self.deferred_start = 0;
        self.deferred_len = @intCast(unread_len);
        const add_len: usize = @as(usize, self.pending_response_len) + self.candidate_len;
        if (unread_len + add_len <= self.deferred.len) {
            if (self.pending_response_len > 0) {
                @memcpy(
                    self.deferred[self.deferred_len..][0..self.pending_response_len],
                    self.pending_response[0..self.pending_response_len],
                );
                self.deferred_len += self.pending_response_len;
            }
            if (self.candidate_len > 0) {
                @memcpy(
                    self.deferred[self.deferred_len..][0..self.candidate_len],
                    self.candidate[0..self.candidate_len],
                );
                self.deferred_len += self.candidate_len;
            }
        }
        self.pending_response_len = 0;
        self.pending_held_across_gap = false;
        self.pending_position = null;
        self.candidate_len = 0;
        self.candidate_held_across_gap = false;
        self.lone_escape_deadline_ms = 0;
    }
};

const synchronized_update_begin = "\x1b[?2026h";
const synchronized_update_end = "\x1b[?2026l";
const private_query = "\x1b7\x1b[1G\x1b[?6n\x1b[2G\x1b[?6n\x1b8";
const ansi_tagged_query = "\x1b7\x1b[1G\x1b[6n\x1b[2G\x1b[6n\x1b8";

/// The query's bytes. Its cursor moves go inside a synchronized update only
/// when `synchronized`, the same setting every frame follows
/// (`TranscriptRuntime.sync_updates_enabled`), so `FX_SYNC_UPDATES=0` keeps
/// mode 2026 off the wire.
pub fn queryBytes(protocol: Protocol, synchronized: bool) []const u8 {
    return switch (protocol) {
        .private => if (synchronized) synchronized_update_begin ++ private_query ++ synchronized_update_end else private_query,
        .ansi_tagged => if (synchronized) synchronized_update_begin ++ ansi_tagged_query ++ synchronized_update_end else ansi_tagged_query,
    };
}

pub fn findPositionResponse(bytes: []const u8) ?Position {
    var i: usize = 0;
    while (i + 3 <= bytes.len) : (i += 1) {
        if (bytes[i] != 0x1b) continue;
        if (i + 2 >= bytes.len or bytes[i + 1] != '[') continue;

        var row_end = i + 2;
        while (row_end < bytes.len and std.ascii.isDigit(bytes[row_end])) : (row_end += 1) {}
        if (row_end == i + 2 or row_end >= bytes.len or bytes[row_end] != ';') continue;

        var col_end = row_end + 1;
        while (col_end < bytes.len and std.ascii.isDigit(bytes[col_end])) : (col_end += 1) {}
        if (col_end == row_end + 1 or col_end >= bytes.len or bytes[col_end] != 'R') continue;

        const row = std.fmt.parseUnsigned(u16, bytes[i + 2 .. row_end], 10) catch continue;
        const col = std.fmt.parseUnsigned(u16, bytes[row_end + 1 .. col_end], 10) catch continue;
        if (row == 0 or col == 0) continue;

        return .{ .row = row, .col = col };
    }

    return null;
}

pub fn parsePositionResponse(bytes: []const u8) ResponseParseError!Position {
    return findPositionResponse(bytes) orelse error.CursorPositionUnavailable;
}

fn addMillis(now_ms: i64, duration_ms: i64) i64 {
    return std.math.add(i64, now_ms, duration_ms) catch std.math.maxInt(i64);
}

fn forwardByte(byte: u8) FeedResult {
    var forwarded = ForwardBytes{};
    forwarded.storage[0] = byte;
    forwarded.len = 1;
    return .{ .forward = forwarded };
}

fn prefixSuffixStart(bytes: []const u8, protocol: Protocol) ?usize {
    if (bytes.len < 2) return null;
    var start: usize = 1;
    while (start < bytes.len) : (start += 1) {
        const is_prefix = switch (protocol) {
            .private => classifyPrivateCandidate(bytes[start..]) == .prefix,
            .ansi_tagged => classifyAnsiCandidate(bytes[start..]) == .prefix,
        };
        if (is_prefix) return start;
    }
    return null;
}

fn csiParameterStart(bytes: []const u8) ?usize {
    if (bytes.len == 0) return 0;
    return switch (bytes[0]) {
        0x1b => blk: {
            if (bytes.len == 1) return null;
            if (bytes[1] != '[') return std.math.maxInt(usize);
            break :blk 2;
        },
        0x9b => 1,
        else => std.math.maxInt(usize),
    };
}

/// Whether `bytes` is a complete, tagged private DECXCPR reply (`col` 1 or 2)
/// emitted in response to `CSI ? 6 n` (`RULES.md` A4, RULES S1).
pub fn isTaggedPrivateResponse(bytes: []const u8) bool {
    return switch (classifyPrivateCandidate(bytes)) {
        .complete => |position| position.col == first_tag_column or
            position.col == confirmation_tag_column,
        .prefix, .invalid => false,
    };
}

fn isTaggedColumnPrefix(col_part: []const u8) bool {
    return col_part.len == 0 or std.mem.eql(u8, col_part, "1") or std.mem.eql(u8, col_part, "2");
}

/// Whether `bytes` is an incomplete prefix of a tagged private DECXCPR reply
/// (`ESC [ ? <digits> [; [1|2]]`), restricting post-`;` digits to tag columns 1
/// and 2 (`RULES.md` A4, RULES S1).
pub fn isTaggedPrivateResponsePrefix(bytes: []const u8) bool {
    if (bytes.len < 3 or bytes[0] != 0x1b or bytes[1] != '[' or bytes[2] != '?') return false;
    if (classifyPrivateCandidate(bytes) != .prefix) return false;
    const params = bytes[3..];
    if (std.mem.findScalar(u8, params, ';')) |semi| {
        return isTaggedColumnPrefix(params[semi + 1 ..]);
    }
    return true;
}

fn classifyPrivateCandidate(bytes: []const u8) CandidateStatus {
    if (bytes.len == 0) return .prefix;

    var index = csiParameterStart(bytes) orelse return .prefix;
    if (index == std.math.maxInt(usize)) return .invalid;

    if (index == bytes.len) return .prefix;
    if (bytes[index] != '?') return .invalid;
    index += 1;

    const row_start = index;
    while (index < bytes.len and std.ascii.isDigit(bytes[index])) : (index += 1) {}
    const row_len = index - row_start;
    if (row_len > 5) return .invalid;
    if (index == bytes.len) return .prefix;
    if (row_len == 0 or bytes[index] != ';') return .invalid;
    index += 1;

    const col_start = index;
    while (index < bytes.len and std.ascii.isDigit(bytes[index])) : (index += 1) {}
    const col_len = index - col_start;
    if (col_len > 5) return .invalid;
    if (index == bytes.len) return .prefix;
    if (col_len == 0 or bytes[index] != 'R' or index + 1 != bytes.len) return .invalid;

    const row = std.fmt.parseUnsigned(u16, bytes[row_start .. row_start + row_len], 10) catch
        return .invalid;
    const col = std.fmt.parseUnsigned(u16, bytes[col_start .. col_start + col_len], 10) catch
        return .invalid;
    if (row == 0 or col == 0) return .invalid;
    return .{ .complete = .{ .row = row, .col = col } };
}

fn classifyAnsiCandidate(bytes: []const u8) CandidateStatus {
    if (bytes.len == 0) return .prefix;

    var index = csiParameterStart(bytes) orelse return .prefix;
    if (index == std.math.maxInt(usize)) return .invalid;
    if (index == bytes.len) return .prefix;

    const row_start = index;
    while (index < bytes.len and std.ascii.isDigit(bytes[index])) : (index += 1) {}
    const row_len = index - row_start;
    if (row_len > 5) return .invalid;
    if (index == bytes.len) return .prefix;
    if (row_len == 0 or bytes[index] != ';') return .invalid;
    index += 1;

    const col_start = index;
    while (index < bytes.len and std.ascii.isDigit(bytes[index])) : (index += 1) {}
    const col_len = index - col_start;
    if (col_len > 5) return .invalid;
    if (index == bytes.len) return .prefix;
    if (col_len == 0 or bytes[index] != 'R' or index + 1 != bytes.len) return .invalid;

    const row = std.fmt.parseUnsigned(u16, bytes[row_start .. row_start + row_len], 10) catch
        return .invalid;
    const col = std.fmt.parseUnsigned(u16, bytes[col_start .. col_start + col_len], 10) catch
        return .invalid;
    if (row == 0 or col == 0) return .invalid;
    return .{ .complete = .{ .row = row, .col = col } };
}

fn appendForwarded(
    result: FeedResult,
    forwarded: *std.ArrayList(u8),
) !?Position {
    return switch (result) {
        .pending => null,
        .position => |position| position,
        .late_response => null,
        .forward => |bytes| blk: {
            try forwarded.appendSlice(std.testing.allocator, bytes.slice());
            break :blk null;
        },
    };
}

test "a cursor probe is due at its deadline and at its late window's end" {
    var probe = Parser{};
    try std.testing.expect(!probe.due(std.math.maxInt(i64)));
    try probe.begin(.ansi_tagged, 100);
    try std.testing.expect(!probe.due(99));
    try std.testing.expectEqual(PollResult.none, probe.poll(99));
    try std.testing.expect(probe.due(100));
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(100));
    try std.testing.expect(!probe.due(100));
    try std.testing.expect(probe.due(std.math.maxInt(i64)));
    try std.testing.expectEqual(PollResult.late_window_expired, probe.poll(std.math.maxInt(i64)));
    try std.testing.expect(!probe.due(std.math.maxInt(i64)));
}

test "private cursor probe preserves arbitrary backlog before the response" {
    const backlog_sizes = [_]usize{ 255, 256, 257, 5_000_000 };

    for (backlog_sizes) |backlog_size| {
        var probe = Parser{};
        try probe.begin(.private, 100);

        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(std.testing.allocator);

        var i: usize = 0;
        while (i < backlog_size) : (i += 1) {
            try std.testing.expectEqual(
                @as(?Position, null),
                try appendForwarded(probe.feed('x'), &forwarded),
            );
        }
        for ("\x1b[?12;1R\x1b[?12;2R") |byte| {
            if (try appendForwarded(probe.feed(byte), &forwarded)) |position| {
                try std.testing.expectEqual(Position{ .row = 12, .col = 1 }, position);
            }
        }

        try std.testing.expectEqual(backlog_size, forwarded.items.len);
        for (forwarded.items) |byte| try std.testing.expectEqual(@as(u8, 'x'), byte);
        try std.testing.expect(probe.canBegin());
    }
}

test "private cursor probe survives a response split across reads" {
    var probe = Parser{};
    try probe.begin(.private, 100);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);

    for ("\x1b[?7;") |byte| {
        try std.testing.expectEqual(
            @as(?Position, null),
            try appendForwarded(probe.feed(byte), &forwarded),
        );
    }
    try std.testing.expectEqual(@as(usize, 0), forwarded.items.len);

    var position: ?Position = null;
    for ("1R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expect(probe.hasPendingInput());
    for ("\x1b[?7;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expectEqual(@as(?Position, .{ .row = 7, .col = 1 }), position);
    try std.testing.expectEqual(@as(usize, 0), forwarded.items.len);
    try std.testing.expect(!probe.hasPendingInput());
}

test "private cursor probe forwards modified F3 and consumes only the private report" {
    var probe = Parser{};
    try probe.begin(.private, 100);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);

    for ("\x1b[1;2R") |byte| {
        _ = try appendForwarded(probe.feed(byte), &forwarded);
    }
    try std.testing.expectEqualStrings("\x1b[1;2R", forwarded.items);

    var position: ?Position = null;
    for ("\x1b[?5;1R\x1b[?5;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expectEqual(@as(?Position, .{ .row = 5, .col = 1 }), position);
}

test "private cursor probe timeout replays a partial candidate and discards a late response" {
    var probe = Parser{};
    try probe.begin(.private, 100);

    for ("\x1b[?12") |byte| {
        try std.testing.expectEqual(FeedResult.pending, probe.feed(byte));
    }
    try std.testing.expect(probe.hasPendingInput());

    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(100));

    var replay: [128]u8 = undefined;
    var replay_len: usize = 0;
    while (probe.takeDeferredByte()) |byte| {
        try std.testing.expect(probe.hasPendingInput());
        try std.testing.expect(probe.consumeDeferredInputDispatch());
        try std.testing.expect(!probe.consumeDeferredInputDispatch());
        replay[replay_len] = byte;
        replay_len += 1;
    }
    try std.testing.expectEqualStrings("\x1b[?12", replay[0..replay_len]);
    try std.testing.expect(!probe.canBegin());
    try std.testing.expect(!probe.hasPendingInput());

    var saw_late_response = false;
    for ("\x1b[?8;1R\x1b[?8;2R") |byte| {
        switch (probe.feed(byte)) {
            .late_response => saw_late_response = true,
            .pending => {},
            .forward, .position => return error.UnexpectedProbeResult,
        }
    }
    try std.testing.expect(saw_late_response);
    try std.testing.expect(probe.canBegin());
}

test "private cursor probe supports consecutive measurements" {
    var probe = Parser{};

    try probe.begin(.private, 100);
    for ("\x1b[?2;1R\x1b[?2;2R") |byte| {
        const result = probe.feed(byte);
        if (result == .position) {
            try std.testing.expectEqual(FeedResult{ .position = .{ .row = 2, .col = 1 } }, result);
        }
    }

    try probe.begin(.private, 200);
    for ("\x9b?4;1R\x9b?4;2R") |byte| {
        const result = probe.feed(byte);
        if (result == .position) {
            try std.testing.expectEqual(FeedResult{ .position = .{ .row = 4, .col = 1 } }, result);
        }
    }
}

test "tagged ANSI cursor probe forwards modified F3 before the response" {
    var probe = Parser{};
    try probe.begin(.ansi_tagged, 100);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);

    for ("\x1b[1;2R") |byte| {
        _ = try appendForwarded(probe.feed(byte), &forwarded);
    }
    try std.testing.expectEqualStrings("\x1b[1;2R", forwarded.items);

    var position: ?Position = null;
    for ("\x1b[12;1R\x1b[12;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expectEqual(@as(?Position, .{ .row = 12, .col = 1 }), position);
    try std.testing.expectEqualStrings("\x1b[1;2R", forwarded.items);
}

test "tagged ANSI cursor probe forwards every legacy F3 modifier parameter" {
    var modifier: u8 = 2;
    while (modifier <= 64) : (modifier += 1) {
        var probe = Parser{};
        try probe.begin(.ansi_tagged, 100);

        var sequence_buf: [16]u8 = undefined;
        const sequence = try std.mem.print(&sequence_buf, "\x1b[1;{d}R", .{modifier});
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(std.testing.allocator);

        for (sequence) |byte| {
            _ = try appendForwarded(probe.feed(byte), &forwarded);
        }
        try std.testing.expectEqualStrings(sequence, forwarded.items);
    }
}

test "tagged ANSI cursor probe forwards the modified F3 three and four pair" {
    var probe = Parser{};
    try probe.begin(.ansi_tagged, 100);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);
    for ("\x1b[1;3R\x1b[1;4R") |byte| {
        _ = try appendForwarded(probe.feed(byte), &forwarded);
    }

    try std.testing.expectEqualStrings("\x1b[1;3R\x1b[1;4R", forwarded.items);
    var position: ?Position = null;
    for ("\x1b[12;1R\x1b[12;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expectEqual(@as(?Position, .{ .row = 12, .col = 1 }), position);
}

test "tagged ANSI cursor probe preserves CPR-shaped input after the terminal response" {
    var probe = Parser{};
    try probe.begin(.ansi_tagged, 100);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);

    var position: ?Position = null;
    for ("\x1b[12;1R\x1b[12;2R\x1b[1;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }

    try std.testing.expectEqual(@as(?Position, .{ .row = 12, .col = 1 }), position);
    try std.testing.expectEqualStrings("\x1b[1;2R", forwarded.items);
}

test "tagged ANSI cursor probe forwards untagged cursor reports in order" {
    var probe = Parser{};
    try probe.begin(.ansi_tagged, 100);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);

    for ("\x1b[1;2Rx") |byte| {
        _ = try appendForwarded(probe.feed(byte), &forwarded);
    }
    try std.testing.expectEqualStrings("\x1b[1;2Rx", forwarded.items);

    var position: ?Position = null;
    for ("\x1b[7;1R\x1b[7;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expectEqual(@as(?Position, .{ .row = 7, .col = 1 }), position);
    try std.testing.expectEqualStrings("\x1b[1;2Rx", forwarded.items);
}

test "tagged ANSI cursor probe preserves CPR-shaped paste before the terminal response pair" {
    var probe = Parser{};
    try probe.begin(.ansi_tagged, 100);

    try std.testing.expect(probe.suspendForPaste());
    try std.testing.expect(probe.interceptsInput());
    try std.testing.expectEqual(PollResult.none, probe.poll(1_000));

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(std.testing.allocator);
    for ("\x1b[1;1R") |byte| {
        _ = try appendForwarded(probe.feed(byte), &forwarded);
    }
    try std.testing.expectEqual(@as(usize, 0), forwarded.items.len);

    var position: ?Position = null;
    for ("x\x1b[12;1R\x1b[12;2R") |byte| {
        position = try appendForwarded(probe.feed(byte), &forwarded) orelse position;
    }
    try std.testing.expectEqual(@as(?Position, .{ .row = 12, .col = 1 }), position);
    try std.testing.expectEqualStrings("\x1b[1;1Rx", forwarded.items);
    try std.testing.expect(probe.canBegin());
}

test "tagged ANSI late-response window suspends for paste and still discards the reply" {
    var probe = Parser{};
    try probe.begin(.ansi_tagged, 100);
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(100));

    try std.testing.expect(!probe.suspendForPaste());
    try std.testing.expect(probe.interceptsInput());
    try std.testing.expectEqual(PollResult.none, probe.poll(1_000));

    var saw_late_response = false;
    for ("\x1b[12;1R\x1b[12;2R") |byte| {
        switch (probe.feed(byte)) {
            .late_response => saw_late_response = true,
            .pending => {},
            .forward, .position => return error.UnexpectedProbeResult,
        }
    }
    try std.testing.expect(saw_late_response);
    try std.testing.expect(probe.canBegin());
}

test "tagged ANSI query synchronizes transient cursor moves" {
    try std.testing.expectEqualStrings(
        "\x1b[?2026h\x1b7\x1b[1G\x1b[6n\x1b[2G\x1b[6n\x1b8\x1b[?2026l",
        queryBytes(.ansi_tagged, true),
    );
}

test "private query synchronizes transient cursor moves" {
    try std.testing.expectEqualStrings(
        "\x1b[?2026h\x1b7\x1b[1G\x1b[?6n\x1b[2G\x1b[?6n\x1b8\x1b[?2026l",
        queryBytes(.private, true),
    );
}

test "a query with synchronized updates off sends no mode 2026" {
    for ([_]Protocol{ .ansi_tagged, .private }) |protocol| {
        const bytes = queryBytes(protocol, false);
        try std.testing.expect(std.mem.find(u8, bytes, "2026") == null);
        // The same cursor moves and questions, without the bracket.
        try std.testing.expectEqualStrings(queryBytes(protocol, true)["\x1b[?2026h".len .. queryBytes(protocol, true).len - "\x1b[?2026l".len], bytes);
    }
}

test "one-shot cursor response parser finds a response with leading and trailing bytes" {
    const position = try parsePositionResponse("noise\x1b[42;7Rtail");

    try std.testing.expectEqual(Position{ .row = 42, .col = 7 }, position);
}

test "one-shot cursor response parser rejects invalid rows and columns" {
    const invalid = [_][]const u8{
        "",
        "\x1b[0;1R",
        "\x1b[1;0R",
        "\x1b[;1R",
        "\x1b[1;R",
        "\x1b[1;1",
        "\x1b[999999;1R",
        "\x1b[1;999999R",
        "\x9b1;1R",
    };

    for (invalid) |sample| {
        try std.testing.expect(findPositionResponse(sample) == null);
        try std.testing.expectError(error.CursorPositionUnavailable, parsePositionResponse(sample));
    }
}

test "cursor probe timeout measures input silence rather than total backlog time" {
    var probe = Parser{};
    try probe.begin(.private, 100);

    probe.noteInputActivity(90);
    try std.testing.expectEqual(PollResult.none, probe.poll(189));
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(190));
}

test "pipelined cursor probes match replies in FIFO order and discard all late replies after timeout" {
    var probe = Parser{};
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 0, response_idle_timeout_ms);
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 50, response_idle_timeout_ms);
    try std.testing.expect(probe.interceptsInput());

    // First reply resolves probe 1 and keeps intercepting for probe 2.
    var pos1: ?Position = null;
    for ("\x1b[10;1R\x1b[10;2R") |byte| {
        switch (probe.feed(byte)) {
            .pending => {},
            .position => |pos| pos1 = pos,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expectEqual(Position{ .row = 10, .col = 1 }, pos1.?);
    try std.testing.expect(probe.interceptsInput());

    // Second reply resolves probe 2 and returns to idle.
    var pos2: ?Position = null;
    for ("\x1b[1;1R\x1b[1;2R") |byte| {
        switch (probe.feed(byte)) {
            .pending => {},
            .position => |pos| pos2 = pos,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expectEqual(Position{ .row = 1, .col = 1 }, pos2.?);
    try std.testing.expect(!probe.interceptsInput());

    // Queue two probes, let them time out, and verify both late replies are discarded.
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 0, response_idle_timeout_ms);
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 20, response_idle_timeout_ms);
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(100));
    var late_count: usize = 0;
    for ("\x1b[10;1R\x1b[10;2R\x1b[10;1R\x1b[10;2R") |byte| {
        switch (probe.feed(byte)) {
            .pending => {},
            .late_response => late_count += 1,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 2), late_count);
    try std.testing.expect(!probe.interceptsInput());
}

test "native clear probe holds lone Esc and split CPR fragments for full 400 ms window and marks released fragments" {
    var probe = Parser{};
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);

    // 1. A lone 0x1b stays owned by the probe across 60/120/300 ms gaps so a
    //    split `ESC | [1;1R` reply can never be split into a raw digit.
    probe.noteInputActivity(1_010);
    try std.testing.expect(probe.feed(0x1b) == .pending);
    for ([_]i64{ 60, 120, 300 }) |gap_ms| {
        try std.testing.expectEqual(PollResult.none, probe.poll(1_010 + gap_ms));
        try std.testing.expectEqual(@as(?u8, null), probe.takeDeferredByte());
    }
    var pos: ?Position = null;
    probe.noteInputActivity(1_310);
    for ("[14;1R\x1b[14;2R") |byte| {
        switch (probe.feed(byte)) {
            .pending => {},
            .position => |p| pos = p,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expectEqual(Position{ .row = 14, .col = 1 }, pos.?);
    try std.testing.expect(!probe.interceptsInput());

    // 2. A real Esc pressed while a probe is waiting is released as trusted
    //    (held_prefix_len == 0) as soon as the CPR reply's own leading ESC
    //    arrives, while `ESC \` (late ST) stays marked as held replay.
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 2_000, native_clear_idle_timeout_ms);
    try std.testing.expect(probe.feed(0x1b) == .pending);
    const esc_fwd = switch (probe.feed(0x1b)) {
        .forward => |fwd| fwd,
        else => return error.TestUnexpectedFeedResult,
    };
    try std.testing.expectEqualStrings("\x1b", esc_fwd.slice());
    try std.testing.expectEqual(@as(u8, 0), esc_fwd.held_prefix_len);
    var pos2: ?Position = null;
    for ("[14;1R\x1b[14;2R") |byte| {
        switch (probe.feed(byte)) {
            .pending => {},
            .position => |p| pos2 = p,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expectEqual(Position{ .row = 14, .col = 1 }, pos2.?);

    // Real arrow key (`ESC [ B`) while a probe is waiting disproves CPR and
    // stays trusted (`held_prefix_len == 0`) so navigation never drops on approvals.
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 2_500, native_clear_idle_timeout_ms);
    try std.testing.expect(probe.feed(0x1b) == .pending);
    try std.testing.expect(probe.feed('[') == .pending);
    const arrow_fwd = switch (probe.feed('B')) {
        .forward => |fwd| fwd,
        else => return error.TestUnexpectedFeedResult,
    };
    try std.testing.expectEqualStrings("\x1b[B", arrow_fwd.slice());
    try std.testing.expectEqual(@as(u8, 0), arrow_fwd.held_prefix_len);
    // Pending col-1 CPR followed by an interleaved UTF-8 character (`\xc4\x9b` = `ě`)
    // passes both UTF-8 bytes through untouched (never misreading `0x9B` as C1 CSI)
    // while keeping col-1 ready to pair with col-2 (`\x1b[3;2R`).
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 2_700, native_clear_idle_timeout_ms);
    for ("\x1b[3;1R") |b| try std.testing.expect(probe.feed(b) == .pending);
    const utf8_lead_fwd = switch (probe.feed(0xc4)) {
        .forward => |fwd| fwd,
        else => return error.TestUnexpectedFeedResult,
    };
    try std.testing.expectEqualStrings("\xc4", utf8_lead_fwd.slice());
    try std.testing.expectEqual(@as(u8, 0), utf8_lead_fwd.held_prefix_len);
    const utf8_cont_fwd = switch (probe.feed(0x9b)) {
        .forward => |fwd| fwd,
        else => return error.TestUnexpectedFeedResult,
    };
    try std.testing.expectEqualStrings("\x9b", utf8_cont_fwd.slice());
    try std.testing.expectEqual(@as(u8, 0), utf8_cont_fwd.held_prefix_len);
    var pos3: ?Position = null;
    for ("\x1b[3;2R") |b| {
        switch (probe.feed(b)) {
            .pending => {},
            .position => |p| pos3 = p,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expectEqual(Position{ .row = 3, .col = 1 }, pos3.?);
    probe = .{};

    // 3. An unanswered probe with a held ANSI CSI fragment keeps it solely in
    //    `abandoned_tail` at 400 ms (never leaking a dangling half-CSI into
    //    `terminal_action_decoder`) and consumes the grammar-verified orphaned
    //    CPR tail (`1R`) plus late col-2 without leaking bytes (`RULES.md` A4).
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 3_000, native_clear_idle_timeout_ms);
    for ("\x1b[14;") |byte| try std.testing.expect(probe.feed(byte) == .pending);
    probe.noteInputActivity(3_010);
    try std.testing.expectEqual(PollResult.none, probe.poll(3_409));
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(3_410));
    try std.testing.expectEqual(@as(?u8, null), probe.takeDeferredByte());
    for ("1R") |tail_byte| {
        try std.testing.expectEqual(FeedResult.pending, probe.feed(tail_byte));
    }
    var saw_late_col2 = false;
    for ("\x1b[14;2R") |b| {
        switch (probe.feed(b)) {
            .pending => {},
            .late_response => saw_late_col2 = true,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expect(saw_late_col2);
    try std.testing.expect(!probe.interceptsInput());

    // 4. Ordinary typing and lone Esc during `.discarding_late` never extend
    //    the late-reply deadline, so a second Esc after the window expires is
    //    not intercepted on a silent terminal.
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 4_000, native_clear_idle_timeout_ms);
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(4_400));
    probe.noteInputActivity(4_600);
    _ = probe.feed(0x15);
    probe.noteInputActivity(4_750);
    _ = probe.feed('/');
    try std.testing.expectEqual(PollResult.none, probe.poll(4_799));
    try std.testing.expectEqual(PollResult.late_window_expired, probe.poll(4_800));
    try std.testing.expect(!probe.interceptsInput());
}

test "split CPR: interleaved typing during byte-split CPR (k=2..5) preserves all typed keys and consumes CPR" {
    const alloc = std.testing.allocator;
    const reply = "\x1b[3;1R\x1b[3;2R";
    const typed = "ello world";

    for ([_]usize{ 2, 3, 4, 5 }) |chunk_size| {
        var probe = Parser{};
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);

        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(alloc);
        var pos: ?Position = null;

        var reply_idx: usize = 0;
        var typed_idx: usize = 0;
        while (reply_idx < reply.len or typed_idx < typed.len) {
            if (reply_idx < reply.len) {
                const end = @min(reply_idx + chunk_size, reply.len);
                for (reply[reply_idx..end]) |b| {
                    pos = try appendForwarded(probe.feed(b), &forwarded) orelse pos;
                }
                reply_idx = end;
            }
            // Interleave 2 user keystrokes between every split CPR chunk.
            var k: usize = 0;
            while (k < 2 and typed_idx < typed.len) : ({
                k += 1;
                typed_idx += 1;
            }) {
                pos = try appendForwarded(probe.feed(typed[typed_idx]), &forwarded) orelse pos;
            }
        }

        try std.testing.expectEqual(@as(?Position, .{ .row = 3, .col = 1 }), pos);
        try std.testing.expect(!probe.interceptsInput());
        try std.testing.expectEqualStrings(typed, forwarded.items);
    }
}

test "split CPR: slow chunked CPR across 400 ms timeout discards entire reply with zero leaked bytes" {
    const alloc = std.testing.allocator;
    var probe = Parser{};
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);

    var forwarded: std.ArrayList(u8) = .empty;
    defer forwarded.deinit(alloc);

    // Chunk 1 at t=1000: `\x1b[3`
    probe.noteInputActivity(1_000);
    for ("\x1b[3") |b| _ = try appendForwarded(probe.feed(b), &forwarded);
    try std.testing.expectEqual(@as(usize, 0), forwarded.items.len);

    // Timeout at t=1400 (450 ms stall before chunk 2).
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(1_400));
    while (probe.takeDeferredByte()) |_| {
        _ = probe.consumeDeferredInputDispatch();
    }

    // Chunk 2 at t=1450: `;1R` — must be discarded, never leaked into composer.
    try std.testing.expectEqual(PollResult.none, probe.poll(1_450));
    probe.noteInputActivity(1_450);
    for (";1R") |b| _ = try appendForwarded(probe.feed(b), &forwarded);
    try std.testing.expectEqualStrings("", forwarded.items);

    // Chunk 3 at t=1900 (450 ms later): `\x1b[3` (call noteInputActivity per byte, matching main.zig)
    try std.testing.expectEqual(PollResult.none, probe.poll(1_900));
    for ("\x1b[3") |b| {
        probe.noteInputActivity(1_900);
        _ = try appendForwarded(probe.feed(b), &forwarded);
    }
    try std.testing.expectEqualStrings("", forwarded.items);

    // Chunk 4 at t=2350 (450 ms later): `;2R` — finishes discarding the late pair.
    try std.testing.expectEqual(PollResult.none, probe.poll(2_350));
    var saw_late = false;
    for (";2R") |b| {
        probe.noteInputActivity(2_350);
        switch (probe.feed(b)) {
            .pending => {},
            .late_response => saw_late = true,
            .forward => |batch| try forwarded.appendSlice(alloc, batch.slice()),
            .position => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expect(saw_late);
    try std.testing.expect(!probe.interceptsInput());
    try std.testing.expectEqualStrings("", forwarded.items);
}

test "split CPR: very slow chunked CPR with 2000 ms gaps (k=2..5) discards entire reply with zero leaked bytes" {
    const alloc = std.testing.allocator;
    const reply = "\x1b[3;1R\x1b[3;2R";

    for ([_]usize{ 2, 3, 4, 5 }) |chunk_size| {
        var probe = Parser{};
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);

        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(alloc);

        var now_ms: i64 = 1_000;
        var timed_out = false;
        var saw_late = false;
        var idx: usize = 0;
        while (idx < reply.len) {
            const end = @min(idx + chunk_size, reply.len);
            for (reply[idx..end]) |b| {
                probe.noteInputActivity(now_ms);
                switch (probe.feed(b)) {
                    .pending => {},
                    .late_response => saw_late = true,
                    .forward => |batch| try forwarded.appendSlice(alloc, batch.slice()),
                    .position => return error.TestUnexpectedFeedResult,
                }
            }
            idx = end;
            if (idx < reply.len) {
                if (!timed_out) {
                    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(now_ms + 400));
                    timed_out = true;
                    while (probe.takeDeferredByte()) |_| {
                        _ = probe.consumeDeferredInputDispatch();
                    }
                }
                now_ms += 2_000;
                try std.testing.expectEqual(PollResult.none, probe.poll(now_ms));
            }
        }
        try std.testing.expect(saw_late);
        try std.testing.expect(!probe.interceptsInput());
        try std.testing.expectEqualStrings("", forwarded.items);
    }
}

test "split CPR: real CSI keys (arrows, paste start, Kitty u) still forward whole during active probe" {
    const alloc = std.testing.allocator;
    const sequences = [_][]const u8{
        "\x1b[A",
        "\x1b[B",
        "\x1b[1;5D",
        "\x1b[200~",
        "\x1b[13u",
        "\x1b[<64;10;5M",
    };

    for (sequences) |seq| {
        var probe = Parser{};
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(alloc);
        for (seq) |b| {
            _ = try appendForwarded(probe.feed(b), &forwarded);
        }
        try std.testing.expectEqualStrings(seq, forwarded.items);
    }
}

test "abandoned tail invalidation propagates held_across_gap and keeps fresh Ctrl+C trusted" {
    // 1. Non-paste CSI prefix held across a read gap, timed out into
    //    `abandoned_tail`, then invalidated by a non-reply final byte (`'c'` / `'n'`).
    for ([_]u8{ 'c', 'n' }) |reject_byte| {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);
        for ("\x1b[3") |b| try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
        probe.noteDeliveryEnd();
        try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(1_000 + native_clear_idle_timeout_ms));
        try std.testing.expectEqual(@as(?u8, null), probe.takeDeferredByte());

        const res = probe.feed(reject_byte);
        try std.testing.expect(res == .forward);
        try std.testing.expect(probe.takeCompletedAcrossGap());
        try std.testing.expect(res.forward.held_across_gap);
        try std.testing.expectEqual(@as(u8, 4), res.forward.len);
        try std.testing.expectEqual(@as(u8, 4), res.forward.held_prefix_len);
    }

    // 2. Same non-paste CSI prefix invalidated by fresh Ctrl+C (`0x03`):
    //    `completed_across_gap` is still latched, while `0x03` itself stays
    //    trusted (`held_prefix_len == len - 1`) so Ctrl+C cancels like main.
    {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 2_000, native_clear_idle_timeout_ms);
        for ("\x1b[3") |b| try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
        probe.noteDeliveryEnd();
        try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(2_000 + native_clear_idle_timeout_ms));

        const res = probe.feed(0x03);
        try std.testing.expect(res == .forward);
        try std.testing.expect(probe.takeCompletedAcrossGap());
        try std.testing.expect(res.forward.held_across_gap);
        try std.testing.expectEqualStrings("\x1b[3\x03", res.forward.slice());
        try std.testing.expectEqual(@as(u8, 3), res.forward.held_prefix_len);
    }

    // 3. Same non-paste CSI prefix interrupted by fresh `0x1b` still latches
    //    `completed_across_gap` and clears `abandoned_tail_held_across_gap`.
    {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 3_000, native_clear_idle_timeout_ms);
        for ("\x1b[3") |b| try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
        probe.noteDeliveryEnd();
        try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(3_000 + native_clear_idle_timeout_ms));

        const res = probe.feed(0x1b);
        try std.testing.expect(res == .forward);
        try std.testing.expect(probe.takeCompletedAcrossGap());
        try std.testing.expect(!probe.abandoned_tail_held_across_gap);
        try std.testing.expect(res.forward.held_across_gap);
        try std.testing.expectEqualStrings("\x1b[3", res.forward.slice());
    }

    // 4. Deferred paste-start prefix (`ESC[200`) completed by `'~'` does NOT
    //    falsely latch `completed_across_gap` and keeps `'~'` trusted.
    {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 4_000, native_clear_idle_timeout_ms);
        for ("\x1b[200") |b| try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
        probe.noteDeliveryEnd();
        try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(4_000 + native_clear_idle_timeout_ms));
        while (probe.takeDeferredByte()) |_| _ = probe.consumeDeferredInputDispatch();

        const res = probe.feed('~');
        try std.testing.expect(res == .forward);
        try std.testing.expect(!probe.takeCompletedAcrossGap());
        try std.testing.expectEqualStrings("~", res.forward.slice());
        try std.testing.expectEqual(@as(u8, 0), res.forward.held_prefix_len);
    }
}

test "decxcpr private response helpers gate on waiting mode and tag columns" {
    var probe = Parser{};
    try std.testing.expect(!probe.expectsPrivateResponse());

    try probe.begin(.ansi_tagged, 100);
    try std.testing.expect(!probe.expectsPrivateResponse());
    probe.cancel();

    try probe.begin(.private, 100);
    try std.testing.expect(probe.expectsPrivateResponse());
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(100));
    try std.testing.expect(probe.expectsPrivateResponse());
    probe.cancel();
    try std.testing.expect(!probe.expectsPrivateResponse());

    try std.testing.expect(isTaggedPrivateResponse("\x1b[?3;1R"));
    try std.testing.expect(isTaggedPrivateResponse("\x1b[?55;2R"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[?3;0R"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[?3;3R"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[?3;21R"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[?3;1;1R"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[3;1R"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[?997;1n"));
    try std.testing.expect(!isTaggedPrivateResponse("\x1b[?3;1"));

    try std.testing.expect(isTaggedPrivateResponsePrefix("\x1b[?"));
    try std.testing.expect(isTaggedPrivateResponsePrefix("\x1b[?3"));
    try std.testing.expect(isTaggedPrivateResponsePrefix("\x1b[?3;"));
    try std.testing.expect(isTaggedPrivateResponsePrefix("\x1b[?3;1"));
    try std.testing.expect(isTaggedPrivateResponsePrefix("\x1b[?3;2"));
    try std.testing.expect(!isTaggedPrivateResponsePrefix("\x1b["));
    try std.testing.expect(!isTaggedPrivateResponsePrefix("\x1b[?3;3"));
    try std.testing.expect(!isTaggedPrivateResponsePrefix("\x1b[?3;12"));
    try std.testing.expect(!isTaggedPrivateResponsePrefix("\x1b[?3;1R"));
}

test "lone user Esc split off before CPR across read gap does not latch completed_across_gap" {
    // 1. Both `.waiting` (e.g. 150 ms SSH CPR) and `.discarding_late` (late CPR
    //    after slow Turn 1) keep a lone bare user Esc separated from the CPR
    //    without latching `completed_across_gap`.
    for ([_]bool{ false, true }) |enter_late| {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);
        if (enter_late) {
            try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(1_000 + native_clear_idle_timeout_ms));
            probe.noteInputActivity(1_450);
        }

        try std.testing.expectEqual(FeedResult.pending, probe.feed(0x1b));
        probe.noteDeliveryEnd();

        // CPR reply arrives in the next delivery; its leading 0x1b splits off
        // the user's lone Esc cleanly without triggering the dropped-input guard.
        if (enter_late) probe.noteInputActivity(1_460);
        const esc_res = probe.feed(0x1b);
        try std.testing.expect(esc_res == .forward);
        try std.testing.expectEqualStrings("\x1b", esc_res.forward.slice());
        try std.testing.expectEqual(@as(u8, 0), esc_res.forward.held_prefix_len);
        try std.testing.expect(!probe.takeCompletedAcrossGap());

        var finished = false;
        for ("[6;1R\x1b[6;2R") |b| {
            if (enter_late) probe.noteInputActivity(1_460);
            switch (probe.feed(b)) {
                .pending => {},
                .position => |pos| {
                    try std.testing.expect(!enter_late);
                    try std.testing.expectEqual(Position{ .row = 6, .col = 1 }, pos);
                    finished = true;
                },
                .late_response => {
                    try std.testing.expect(enter_late);
                    finished = true;
                },
                .forward => return error.TestUnexpectedFeedResult,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expect(!probe.takeCompletedAcrossGap());
    }

    // 2. Multi-byte CSI candidates, pending col-1 responses, and 8-bit C1 CSI
    //    candidates held across a gap still latch `completed_across_gap`.
    {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 2_000, native_clear_idle_timeout_ms);
        for ("\x1b[3") |b| try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
        probe.noteDeliveryEnd();
        const res = probe.feed('c');
        try std.testing.expect(res == .forward);
        try std.testing.expect(probe.takeCompletedAcrossGap());
    }
    {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 3_000, native_clear_idle_timeout_ms);
        for ("\x1b[6;1R\x1b") |b| try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
        probe.noteDeliveryEnd();
        const res = probe.feed(0x1b);
        try std.testing.expect(res == .forward);
        try std.testing.expect(probe.takeCompletedAcrossGap());
    }
    {
        var probe = Parser{};
        probe.setDecisionSurfaceActive(true);
        try probe.beginOrQueueWithTimeout(.ansi_tagged, 4_000, native_clear_idle_timeout_ms);
        try std.testing.expectEqual(FeedResult.pending, probe.feed(0x9b));
        probe.noteDeliveryEnd();
        const res = probe.feed(0x1b);
        try std.testing.expect(res == .forward);
        try std.testing.expect(probe.takeCompletedAcrossGap());
    }
}

test "arrow key during discarding_late does not extend late window and following lone Esc flushes on escape timeout" {
    const alloc = std.testing.allocator;
    const esc_timeout_ms: i64 = lone_escape_idle_timeout_ms;
    var probe = Parser{};
    probe.setDecisionSurfaceActive(true);
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(1_000 + native_clear_idle_timeout_ms));
    const initial_deadline = probe.deadline_ms;
    try std.testing.expectEqual(@as(i64, 1_800), initial_deadline);

    // Down arrow (`ESC [ B`), modified arrow (`ESC [ 1 ; 5 D`), and modified F3
    // (`ESC [ 1 ; 2 R`) all disprove CPR and must leave `deadline_ms` unchanged.
    for ([_]struct { seq: []const u8, at_ms: i64 }{
        .{ .seq = "\x1b[B", .at_ms = 1_450 },
        .{ .seq = "\x1b[1;5D", .at_ms = 1_460 },
        .{ .seq = "\x1b[1;2R", .at_ms = 1_470 },
    }) |sample| {
        var forwarded: std.ArrayList(u8) = .empty;
        defer forwarded.deinit(alloc);
        for (sample.seq) |b| {
            probe.noteInputActivity(sample.at_ms);
            _ = try appendForwarded(probe.feed(b), &forwarded);
        }
        try std.testing.expectEqualStrings(sample.seq, forwarded.items);
        try std.testing.expectEqual(initial_deadline, probe.deadline_ms);
    }

    // Pressing lone Esc right after Down arrow flushes at the normal escape
    // idle timeout without closing `.discarding_late`.
    probe.noteInputActivity(1_500);
    try std.testing.expectEqual(FeedResult.pending, probe.feed(0x1b));
    probe.noteDeliveryEnd();
    try std.testing.expect(!probe.due(1_500 + esc_timeout_ms - 1));
    try std.testing.expectEqual(PollResult.none, probe.poll(1_500 + esc_timeout_ms - 1));
    try std.testing.expectEqual(@as(?u8, null), probe.takeDeferredByte());

    try std.testing.expect(probe.due(1_500 + esc_timeout_ms));
    try std.testing.expectEqual(PollResult.none, probe.poll(1_500 + esc_timeout_ms));
    try std.testing.expectEqual(@as(?u8, 0x1b), probe.takeDeferredByte());
    try std.testing.expect(probe.consumeDeferredInputDispatch());
    try std.testing.expectEqual(@as(?u8, null), probe.takeDeferredByte());
    try std.testing.expect(probe.interceptsInput());

    // A late CPR arriving afterwards is still discarded cleanly with no gap latch.
    var saw_late = false;
    for ("\x1b[6;1R\x1b[6;2R") |b| {
        probe.noteInputActivity(1_650);
        switch (probe.feed(b)) {
            .pending => {},
            .late_response => saw_late = true,
            else => return error.TestUnexpectedFeedResult,
        }
    }
    try std.testing.expect(saw_late);
    try std.testing.expect(!probe.interceptsInput());
    try std.testing.expect(!probe.takeCompletedAcrossGap());
}

test "extendLateWindowForObservedCpr anchors to late_activity_now_ms without self-ratcheting" {
    var probe = Parser{};
    try probe.beginOrQueueWithTimeout(.ansi_tagged, 1_000, native_clear_idle_timeout_ms);
    try std.testing.expectEqual(PollResult.probe_timed_out, probe.poll(1_000 + native_clear_idle_timeout_ms));

    // Feeding multiple CPR digits/semicolon in a single 0 ms burst must extend
    // only once from `late_activity_now_ms` (+2,500 ms), never ratcheting by
    // +2,100 ms per extra byte.
    for ("\x1b[12345;1") |b| {
        probe.noteInputActivity(1_450);
        try std.testing.expectEqual(FeedResult.pending, probe.feed(b));
    }
    try std.testing.expectEqual(@as(i64, 1_450 + late_csi_discard_timeout_ms), probe.deadline_ms);
}
