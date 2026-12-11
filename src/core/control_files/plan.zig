//! What fx does with one control file that it found changed: the one rule of the guard. It reads nothing but its
//! arguments (`tests/tla/control_files/ControlGuard.tla` NoAgentGrantHonored, HeadlessNeverAsks,
//! NarrowingTakesEffect).

const std = @import("std");

/// How the file differs from the state the person last accepted.
pub const Change = enum {
    none,
    /// Only takes access away: fewer trusted folders or approved servers, a stricter mode, a flag turned off.
    narrows,
    /// Anything else, including a change fx cannot read.
    widens,
};

/// When fx found the change, which decides who may have made it.
pub const Window = enum {
    /// An agent action ran, or an agent-owned process lived, since the last check.
    agent_active,
    /// No agent action and no agent-owned process since the last check: it may be the person's.
    between_turns,
    /// Found at start, after the last fx run ended cleanly with no agent-owned process alive.
    after_clean_exit,
    /// Found at start, after a run that did not end cleanly: an agent-owned process may have outlived it.
    after_unclean_exit,
};

/// Who can answer a question: a person in the terminal or the editor, or no one (`fx ask`).
pub const Surface = enum {
    tui,
    acp,
    ask,

    pub fn personAnswers(self: Surface) bool {
        return self != .ask;
    }
};

pub const Facts = struct {
    change: Change,
    window: Window,
    surface: Surface,
    /// fx holds the accepted bytes and can write them back. A mod tree cannot be restored.
    restorable: bool = true,
    /// A narrowing that takes away a guard the person relies on, such as disabling a hook or untrusting a folder.
    narrowing_removes_guard: bool = false,
};

pub const Action = enum {
    unchanged,
    /// The new state becomes the accepted one.
    accept,
    /// fx writes the accepted state back, keeps a copy of the changed one, and says so.
    put_back,
    /// fx loads nothing from the changed state for the rest of the run, and says so.
    hold,
    /// fx asks the person to keep the change or put it back, and holds it until they answer.
    ask,
};

/// No fact says who made a change while the agent was active: a second fx window's step looks the same as a nested fx
/// in the agent's terminal, so both are put back, and the person makes the change again between turns
/// (`tests/tla/control_files/ControlGuard.tla` mutant-hint-grants).
pub fn plan(facts: Facts) Action {
    if (facts.change == .none) return .unchanged;
    if (facts.window == .after_clean_exit) return .accept;
    // After an unclean exit an agent process may have outlived fx, so its removal of a guard is not taken unasked.
    const agent_may_have_made_it = facts.window == .agent_active or facts.window == .after_unclean_exit;
    if (facts.change == .narrows and !(agent_may_have_made_it and facts.narrowing_removes_guard)) return .accept;
    if (facts.window == .agent_active) return if (facts.restorable) .put_back else .hold;
    return if (facts.surface.personAnswers()) .ask else .hold;
}

const testing = std.testing;

fn randomFacts(random: std.Random) Facts {
    return .{
        .change = random.enumValue(Change),
        .window = random.enumValue(Window),
        .surface = random.enumValue(Surface),
        .restorable = random.boolean(),
        .narrowing_removes_guard = random.boolean(),
    };
}

test "plan laws hold for random facts" {
    var prng = std.Random.DefaultPrng.init(0x5eed_c0de);
    const random = prng.random();
    var count: usize = 0;
    while (count < 20_000) : (count += 1) {
        const facts = randomFacts(random);
        const action = plan(facts);
        // No change, nothing to do.
        try testing.expectEqual(facts.change == .none, action == .unchanged);
        // Nobody is asked where no one can answer.
        if (facts.surface == .ask) try testing.expect(action != .ask);
        // Only what fx can restore is put back.
        if (!facts.restorable) try testing.expect(action != .put_back);
        // Only a change made while the agent was active is put back without asking.
        if (facts.window != .agent_active) try testing.expect(action != .put_back);
        // A widening change is never accepted without the person, but after a clean exit.
        if (facts.change == .widens and facts.window != .after_clean_exit) try testing.expect(action != .accept);
        // Every change made while the agent was active is put back or held: no one is asked about it.
        if (facts.window == .agent_active and facts.change != .none) try testing.expect(action == .put_back or action == .hold or action == .accept);
        if (facts.window == .agent_active and facts.change == .widens) try testing.expect(action != .ask);
        // A guard's removal is taken unasked only where no agent process can have made it.
        if (facts.change == .narrows and facts.narrowing_removes_guard and action == .accept)
            try testing.expect(facts.window == .between_turns or facts.window == .after_clean_exit);
    }
}

test "the person's narrowing between turns takes effect at once, and the agent's removal of a guard does not" {
    try testing.expectEqual(Action.accept, plan(.{ .change = .narrows, .window = .between_turns, .surface = .ask, .narrowing_removes_guard = true }));
    try testing.expectEqual(Action.put_back, plan(.{ .change = .narrows, .window = .agent_active, .surface = .tui, .narrowing_removes_guard = true }));
    try testing.expectEqual(Action.accept, plan(.{ .change = .narrows, .window = .agent_active, .surface = .tui }));
}

test "a widening change is put back after an agent action, asked between turns, and held headless" {
    try testing.expectEqual(Action.put_back, plan(.{ .change = .widens, .window = .agent_active, .surface = .ask }));
    try testing.expectEqual(Action.hold, plan(.{ .change = .widens, .window = .agent_active, .surface = .tui, .restorable = false }));
    try testing.expectEqual(Action.ask, plan(.{ .change = .widens, .window = .between_turns, .surface = .tui }));
    try testing.expectEqual(Action.ask, plan(.{ .change = .widens, .window = .between_turns, .surface = .acp }));
    try testing.expectEqual(Action.hold, plan(.{ .change = .widens, .window = .between_turns, .surface = .ask }));
    try testing.expectEqual(Action.put_back, plan(.{ .change = .widens, .window = .agent_active, .surface = .tui }));
    try testing.expectEqual(Action.ask, plan(.{ .change = .narrows, .window = .after_unclean_exit, .surface = .tui, .narrowing_removes_guard = true }));
    try testing.expectEqual(Action.hold, plan(.{ .change = .narrows, .window = .after_unclean_exit, .surface = .ask, .narrowing_removes_guard = true }));
    try testing.expectEqual(Action.accept, plan(.{ .change = .widens, .window = .after_clean_exit, .surface = .ask }));
    try testing.expectEqual(Action.hold, plan(.{ .change = .widens, .window = .after_unclean_exit, .surface = .ask }));
    try testing.expectEqual(Action.ask, plan(.{ .change = .widens, .window = .after_unclean_exit, .surface = .tui }));
}
