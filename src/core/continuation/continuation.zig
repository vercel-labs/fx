//! How a turn that fx stopped goes on.
//!
//! fx reports how the process left a turn (`Stop`) and, for each tool call
//! the stop left running, whether its result was recorded. The module answers
//! each call, says whether a question the stop left open is asked again, and
//! says whether the model reads fx's resume notice. The CLI's
//! session replay and resume and the libfx journal carry out its answers, so
//! the same stop gives the model the same turn on every host.
//!
//! The module performs no I/O, reads no clock, starts no thread, keeps no
//! global state, and never allocates. Outside code imports only this file,
//! and this file imports only `std`.

const std = @import("std");

/// How the process that ran the turn left it.
pub const Stop = enum {
    /// The process ended before the turn finished: SIGKILL, a crash, a
    /// host's hard cut-off, or a closed window (SIGHUP, SIGTERM).
    interrupted,
    /// The host stopped the turn between steps to continue it later
    /// (`src/core/quiesce/`, libfx `yieldAt`, Ctrl+G).
    yielded,
};

/// What the model reads for a call the stop left running.
pub const Answer = enum {
    /// The result recorded as the call finished.
    recorded,
    /// `unfinished_call_output`: the call may have partly run, and how the
    /// model checks its effect before it calls it again.
    may_have_partly_run,
};

/// Whether a call's result was recorded as it finished.
pub const Recorded = enum { recorded, unrecorded };

/// A call keeps the result recorded as it finished. Any other may have
/// partly run, so the model decides whether to run it again (RULES.md R3.3).
pub fn answer(recorded: Recorded) Answer {
    return switch (recorded) {
        .recorded => .recorded,
        .unrecorded => .may_have_partly_run,
    };
}

/// Where an agent's questions go: to the person, or, for a subagent, to its
/// parent as a message.
pub const Asker = enum { person, parent };

/// What a turn that goes on does with a question the stop left open.
pub const OpenQuestion = enum {
    /// Ask it again before the turn's first request, and its answer is the
    /// call's result. Asking has no effect outside fx (D118).
    ask_again,
    /// Keep the answer that it may have partly run: a message to a parent
    /// may have gone out, and is not safe to send twice (RULES.md R3.3).
    keep_answer,
};

pub fn openQuestion(asker: Asker) OpenQuestion {
    return switch (asker) {
        .person => .ask_again,
        .parent => .keep_answer,
    };
}

pub const Notice = enum {
    /// The model reads nothing new.
    none,
    /// The model reads `resume_notice` after the turn's finished steps.
    resumed,
};

/// Whether a turn already holds fx's resume notice.
pub const Told = enum { told, untold };

/// The notice a turn that `stop` ended reads when it goes on. A yield is the
/// host's own pause, so the turn goes on as if it never stopped. A turn reads
/// the notice once: one that already holds it keeps that one where the model
/// first saw it, so each later request still extends the one before it
/// (`tests/tla/durable/Resumption.tla` AtMostOneNotice).
pub fn notice(stop: Stop, told: Told) Notice {
    if (told == .told) return .none;
    return switch (stop) {
        .interrupted => .resumed,
        .yielded => .none,
    };
}

/// What the model reads after the finished steps of a turn that goes on after
/// an interruption.
pub const resume_notice = "Resuming from unexpected session interruption.";

/// What the model reads for a call that was running when its turn stopped:
/// what happened, how to check the call's effect, and when a second call is
/// safe. A model told only to check its effects first checked, found the
/// effect, and ran the call again to confirm it, which made the change twice
/// (FXC-4218, RULES.md R3.3). The first sentence is the one fx sent before,
/// so the tool row that shows it reads the same.
pub const unfinished_call_output = "fx stopped while this tool was running, so it may have partly run. " ++
    "Its result is lost, and the call may have done all, part, or none of its work. " ++
    "Check its effect before you do anything else: read what it changes, such as the files it writes or git status. " ++
    "If the effect is there, the call already ran: do not call it again, not even to confirm it, because a second call makes the same change twice. " ++
    "If only part of the effect is there, finish or undo that part first. " ++
    "Call it again only when none of its effect is there, or when it only reads and changes nothing.";

/// The words fx gave such a call before. Saved data can hold them as a call's
/// result once its turn went on: a libfx checkpoint keeps the step that
/// answers the calls, and a turn that writes itself again in full (D118)
/// writes its answered calls.
const earlier_unfinished_call_outputs = [_][]const u8{
    "fx stopped while this tool was running, so it may have partly run. Check its effects before running it again.",
};

/// Whether `output` is fx's answer for a call a stop left running, in the
/// words fx gives today or in earlier ones, so a session an earlier fx saved
/// reads the same (RULES.md R3.5).
pub fn isUnfinishedCallOutput(output: []const u8) bool {
    if (std.mem.eql(u8, output, unfinished_call_output)) return true;
    for (earlier_unfinished_call_outputs) |earlier| {
        if (std.mem.eql(u8, output, earlier)) return true;
    }
    return false;
}

test "continuation: a recorded call keeps its result and any other may have partly run" {
    try std.testing.expectEqual(Answer.recorded, answer(.recorded));
    try std.testing.expectEqual(Answer.may_have_partly_run, answer(.unrecorded));
}

test "continuation: a question the stop left open is asked again only when it goes to the person" {
    try std.testing.expectEqual(OpenQuestion.ask_again, openQuestion(.person));
    try std.testing.expectEqual(OpenQuestion.keep_answer, openQuestion(.parent));
}

test "continuation: an interrupted turn reads the resume notice once" {
    try std.testing.expectEqual(Notice.resumed, notice(.interrupted, .untold));
    try std.testing.expectEqual(Notice.none, notice(.interrupted, .told));
}

test "continuation: a yielded turn reads no notice" {
    try std.testing.expectEqual(Notice.none, notice(.yielded, .untold));
    try std.testing.expectEqual(Notice.none, notice(.yielded, .told));
}

test "continuation: the texts the model reads are pinned byte for byte" {
    try std.testing.expectEqualStrings("Resuming from unexpected session interruption.", resume_notice);
    try std.testing.expectEqualStrings(
        "fx stopped while this tool was running, so it may have partly run. " ++
            "Its result is lost, and the call may have done all, part, or none of its work. " ++
            "Check its effect before you do anything else: read what it changes, such as the files it writes or git status. " ++
            "If the effect is there, the call already ran: do not call it again, not even to confirm it, because a second call makes the same change twice. " ++
            "If only part of the effect is there, finish or undo that part first. " ++
            "Call it again only when none of its effect is there, or when it only reads and changes nothing.",
        unfinished_call_output,
    );
}

test "continuation: a stopped call's answer says how to check it and when a second call is safe" {
    const contains = struct {
        fn f(needle: []const u8) bool {
            return std.mem.find(u8, unfinished_call_output, needle) != null;
        }
    }.f;
    try std.testing.expect(contains("Its result is lost"));
    try std.testing.expect(contains("Check its effect before you do anything else"));
    try std.testing.expect(contains("If the effect is there, the call already ran: do not call it again"));
    // A model that found the effect ran the call again to confirm it.
    try std.testing.expect(contains("not even to confirm it"));
    try std.testing.expect(contains("Call it again only when none of its effect is there"));
    // The tool row shows the start, so it keeps the words fx gave before.
    try std.testing.expect(std.mem.startsWith(u8, unfinished_call_output, "fx stopped while this tool was running, so it may have partly run. "));
}

test "continuation: a stopped call's answer is known in today's words and in earlier ones" {
    try std.testing.expect(isUnfinishedCallOutput(unfinished_call_output));
    try std.testing.expect(isUnfinishedCallOutput("fx stopped while this tool was running, so it may have partly run. Check its effects before running it again."));
    try std.testing.expect(!isUnfinishedCallOutput("fx stopped while this tool was running, so it may have partly run."));
    try std.testing.expect(!isUnfinishedCallOutput(""));
    try std.testing.expect(!isUnfinishedCallOutput("{\"error\":\"no terminal to ask in\"}"));
}
