//! Pure copy-consent gate, person-only question capability (`Asker`), and
//! per-session turn decline tracker (`tests/tla/sandbox/copy-consent/ProviderRun.tla`).
//!
//! No I/O, no clock, and imports only `std` (R1.5). The caller resolves links,
//! runs `copy_scope.covers`, makes paths terminal-safe / model-encoded, and
//! persists a Yes via `copy_writer`.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// How the person answered the copy question, or why no answer arrived.
pub const Answer = enum {
    yes,
    no,
    unavailable,
    timed_out,
    cancelled,
    hung_up,
};

/// The prompt shown to the person when a remote run's worktree is not covered
/// by `copy` in `~/.fx/sandbox/config.json`.
pub const Question = struct {
    /// Worktree root formatted for display (`~` for home, terminal-safe).
    display_root: []const u8,
    /// Short question title.
    prompt: []const u8,
    /// Short explanation of what Yes does (bounded to fit approval UI).
    explanation: []const u8,
};

/// Separate person-only capability for the sandbox copy question.
///
/// Set ONLY by:
/// - the TUI main agent,
/// - an ACP person client,
/// - `fx ask` when stdin and stderr are terminals.
///
/// Never set by the auto reviewer, `parent_checks`, permission grants, or
/// `full-access` (`tests/tla/sandbox/copy-consent/ProviderRun.tla` `PersonOnlyYes`).
pub const Asker = struct {
    context: *anyopaque,
    ask_fn: *const fn (context: *anyopaque, question: Question) Answer,

    pub fn ask(self: Asker, question: Question) Answer {
        return self.ask_fn(self.context, question);
    }
};

/// Borrowed per-call consent context passed from the host into admission and
/// shell placement. Defaults fail closed (no asker, so uncovered runs refuse).
pub const Context = struct {
    asker: ?Asker = null,
    /// True for subagent children: always refuses with E10 even if an asker
    /// were ever passed.
    is_subagent: bool = false,
    /// Session key for scoping the per-turn decline mark. Null uses the
    /// process-wide default key.
    session_key: ?[]const u8 = null,
    /// Active user turn identifier; advances on the person's next message,
    /// clearing any decline mark from an earlier turn.
    turn_id: u64 = 0,
    /// Optional cancel flag passed to `copy_writer`'s lock wait.
    cancel_flag: ?*const std.atomic.Value(bool) = null,
};

/// Inputs to the pure consent gate (`ProviderRun.tla` `CheckConsent`).
pub const GateInput = struct {
    covered_by_config: bool,
    declined_this_turn: bool,
    is_subagent: bool,
    has_asker: bool,
};

/// What the host must do before running a remote placement that copies files.
pub const GateAction = enum {
    allow,
    ask,
    refuse_declined,
    refuse_subagent,
    refuse_no_channel,
};

/// Pure consent decision (`ProviderRun.tla` `CheckConsent`, `NoQuestionWhenCovered`,
/// `CoveredNeverRefused`, `NoQuestionWithoutChannel`, `PersonOnlyYes`).
pub fn decideGate(input: GateInput) GateAction {
    if (input.covered_by_config) return .allow;
    if (input.declined_this_turn) return .refuse_declined;
    if (input.is_subagent) return .refuse_subagent;
    if (!input.has_asker) return .refuse_no_channel;
    return .ask;
}

/// What the host must do with the person's answer from `Asker.ask`.
pub const AfterAsk = enum {
    write_and_allow,
    mark_declined_and_refuse_e8,
    mark_declined_and_refuse_e15,
    refuse_no_channel,
    cancelled,
    hung_up,
};

/// Pure mapping of an `Asker` answer to its consent effect.
pub fn decideAfterAsk(answer: Answer) AfterAsk {
    return switch (answer) {
        .yes => .write_and_allow,
        .no => .mark_declined_and_refuse_e8,
        .timed_out => .mark_declined_and_refuse_e15,
        .unavailable => .refuse_no_channel,
        .cancelled => .cancelled,
        .hung_up => .hung_up,
    };
}

pub const default_provider_name = "vercel";

pub const refusal_prefix = "fx did not run this command: ";
pub const refusal_timed_out =
    refusal_prefix ++ "the remote copy question was not answered in 15 minutes. Do not retry in this turn.";

fn effectiveProvider(provider_name: []const u8) []const u8 {
    return if (provider_name.len > 0) provider_name else default_provider_name;
}

/// Formats the copy-consent question title naming the active provider (already
/// terminal-safe when passed by the host). Returned slice lives in `arena`.
pub fn formatPrompt(arena: Allocator, provider_name: []const u8) Allocator.Error![]u8 {
    return arena.print("Copy this repository to a sandbox on {s}?", .{effectiveProvider(provider_name)});
}

/// Formats the copy-consent explanation naming the active provider.
pub fn formatExplanation(arena: Allocator, provider_name: []const u8) Allocator.Error![]u8 {
    return arena.print(
        "Copies tracked and unignored files to a sandbox on {s}. Yes adds this folder to \"copy\" in ~/.fx/sandbox/config.json.",
        .{effectiveProvider(provider_name)},
    );
}

/// Formats the person-declined refusal naming the active provider.
pub fn formatRefusalDeclined(arena: Allocator, provider_name: []const u8) Allocator.Error![]u8 {
    return arena.print(
        "{s}the person declined copying this repository to a sandbox on {s}. Do not retry in this turn.",
        .{ refusal_prefix, effectiveProvider(provider_name) },
    );
}

/// Formats `real_root` for display, replacing a leading `home` directory with `~`.
/// Returned slice lives in `arena`.
pub fn formatDisplayRoot(arena: Allocator, real_root: []const u8, home: []const u8) Allocator.Error![]const u8 {
    const trimmed_home = std.mem.trimEnd(u8, home, "/");
    if (trimmed_home.len > 0 and std.mem.startsWith(u8, real_root, trimmed_home)) {
        if (real_root.len == trimmed_home.len) return arena.dupe(u8, "~");
        if (real_root[trimmed_home.len] == '/') {
            const tail = real_root[trimmed_home.len..];
            const out = try arena.alloc(u8, 1 + tail.len);
            out[0] = '~';
            @memcpy(out[1..], tail);
            return out;
        }
    }
    return arena.dupe(u8, real_root);
}

/// Builds the copy question for `display_root` and `provider_name` (both already
/// made terminal-safe by caller). Allocated strings live in `arena`.
pub fn buildQuestion(arena: Allocator, display_root: []const u8, provider_name: []const u8) Allocator.Error!Question {
    return .{
        .display_root = display_root,
        .prompt = try formatPrompt(arena, provider_name),
        .explanation = try formatExplanation(arena, provider_name),
    };
}

/// Bounded per-session decline tracker. Records the last turn in which the
/// person declined (or timed out) the copy question. When the person sends
/// their next message, `turn_id` advances, so the old decline no longer matches.
pub const DeclineTracker = struct {
    pub const max_sessions: usize = 64;

    const Entry = struct {
        session_key: []u8,
        turn_id: u64,
    };

    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *DeclineTracker, alloc: Allocator) void {
        for (self.entries.items) |entry| alloc.free(entry.session_key);
        self.entries.deinit(alloc);
    }

    pub fn isDeclined(self: *const DeclineTracker, session_key: []const u8, turn_id: u64) bool {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.session_key, session_key)) {
                return entry.turn_id == turn_id;
            }
        }
        return false;
    }

    pub fn markDeclined(self: *DeclineTracker, alloc: Allocator, session_key: []const u8, turn_id: u64) Allocator.Error!void {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.session_key, session_key)) {
                entry.turn_id = turn_id;
                return;
            }
        }
        const owned_key = try alloc.dupe(u8, session_key);
        errdefer alloc.free(owned_key);
        if (self.entries.items.len >= max_sessions) {
            const oldest = self.entries.orderedRemove(0);
            alloc.free(oldest.session_key);
        }
        try self.entries.append(alloc, .{ .session_key = owned_key, .turn_id = turn_id });
    }

    pub fn forgetSession(self: *DeclineTracker, alloc: Allocator, session_key: []const u8) void {
        for (self.entries.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, entry.session_key, session_key)) {
                const removed = self.entries.orderedRemove(idx);
                alloc.free(removed.session_key);
                return;
            }
        }
    }
};

const testing = std.testing;

test "covered worktree is always allowed regardless of channel, subagent, or prior decline" {
    try testing.expectEqual(GateAction.allow, decideGate(.{
        .covered_by_config = true,
        .declined_this_turn = false,
        .is_subagent = false,
        .has_asker = false,
    }));
    try testing.expectEqual(GateAction.allow, decideGate(.{
        .covered_by_config = true,
        .declined_this_turn = true,
        .is_subagent = true,
        .has_asker = false,
    }));
    try testing.expectEqual(GateAction.allow, decideGate(.{
        .covered_by_config = true,
        .declined_this_turn = false,
        .is_subagent = false,
        .has_asker = true,
    }));
}

test "uncovered worktree enforces decline, subagent, and person-only asker in order" {
    try testing.expectEqual(GateAction.refuse_declined, decideGate(.{
        .covered_by_config = false,
        .declined_this_turn = true,
        .is_subagent = false,
        .has_asker = true,
    }));
    try testing.expectEqual(GateAction.refuse_subagent, decideGate(.{
        .covered_by_config = false,
        .declined_this_turn = false,
        .is_subagent = true,
        .has_asker = true,
    }));
    try testing.expectEqual(GateAction.refuse_no_channel, decideGate(.{
        .covered_by_config = false,
        .declined_this_turn = false,
        .is_subagent = false,
        .has_asker = false,
    }));
    try testing.expectEqual(GateAction.ask, decideGate(.{
        .covered_by_config = false,
        .declined_this_turn = false,
        .is_subagent = false,
        .has_asker = true,
    }));
}

test "asker answers map to write, turn decline, refusal, cancel, or hangup" {
    try testing.expectEqual(AfterAsk.write_and_allow, decideAfterAsk(.yes));
    try testing.expectEqual(AfterAsk.mark_declined_and_refuse_e8, decideAfterAsk(.no));
    try testing.expectEqual(AfterAsk.mark_declined_and_refuse_e15, decideAfterAsk(.timed_out));
    try testing.expectEqual(AfterAsk.refuse_no_channel, decideAfterAsk(.unavailable));
    try testing.expectEqual(AfterAsk.cancelled, decideAfterAsk(.cancelled));
    try testing.expectEqual(AfterAsk.hung_up, decideAfterAsk(.hung_up));
}

test "Asker invokes its callback with the copy question" {
    const Fake = struct {
        seen_root: []const u8 = "",
        calls: usize = 0,
        reply: Answer = .yes,

        fn ask(raw: *anyopaque, question: Question) Answer {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.seen_root = question.display_root;
            return self.reply;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{};
    const asker: Asker = .{ .context = @ptrCast(&fake), .ask_fn = Fake.ask };
    const question = try buildQuestion(arena, "~/code/app", "e2b");
    try testing.expectEqualStrings("Copy this repository to a sandbox on e2b?", question.prompt);
    try testing.expect(std.mem.find(u8, question.explanation, "a sandbox on e2b") != null);
    try testing.expectEqual(Answer.yes, asker.ask(question));
    try testing.expectEqual(@as(usize, 1), fake.calls);
    try testing.expectEqualStrings("~/code/app", fake.seen_root);
}

test "formatDisplayRoot shortens the home prefix on whole path segments only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("~/code/app", try formatDisplayRoot(arena, "/Users/example/code/app", "/Users/example"));
    try testing.expectEqualStrings("~", try formatDisplayRoot(arena, "/Users/example", "/Users/example"));
    try testing.expectEqualStrings("/tmp/example2/app", try formatDisplayRoot(arena, "/tmp/example2/app", "/tmp/example"));
    try testing.expectEqualStrings("/tmp/work", try formatDisplayRoot(arena, "/tmp/work", "/Users/example"));
    try testing.expectEqualStrings("/Users/example/app", try formatDisplayRoot(arena, "/Users/example/app", ""));
}

test "DeclineTracker holds a decline for one turn and clears on the next turn or forget" {
    var tracker: DeclineTracker = .{};
    defer tracker.deinit(testing.allocator);

    try testing.expect(!tracker.isDeclined("sess-1", 1));
    try tracker.markDeclined(testing.allocator, "sess-1", 1);
    try testing.expect(tracker.isDeclined("sess-1", 1));
    try testing.expect(!tracker.isDeclined("sess-1", 2));
    try testing.expect(!tracker.isDeclined("sess-2", 1));

    try tracker.markDeclined(testing.allocator, "sess-1", 3);
    try testing.expect(!tracker.isDeclined("sess-1", 1));
    try testing.expect(tracker.isDeclined("sess-1", 3));

    tracker.forgetSession(testing.allocator, "sess-1");
    try testing.expect(!tracker.isDeclined("sess-1", 3));
}

test "DeclineTracker stays bounded at max_sessions" {
    var tracker: DeclineTracker = .{};
    defer tracker.deinit(testing.allocator);

    var buf: [32]u8 = undefined;
    for (0..DeclineTracker.max_sessions + 5) |i| {
        const key = std.mem.print(&buf, "sess-{d}", .{i}) catch unreachable;
        try tracker.markDeclined(testing.allocator, key, 1);
    }
    try testing.expectEqual(DeclineTracker.max_sessions, tracker.entries.items.len);
    try testing.expect(!tracker.isDeclined("sess-0", 1));
    try testing.expect(tracker.isDeclined("sess-68", 1));
}
