//! The rule every handler that fx installs to close, cancel, or suspend
//! keeps: a signal that fx's parent started it with ignored stays ignored.
//! `nohup` ignores SIGHUP, a shell starts a background job with SIGINT
//! ignored, and `trap '' <signal>` ignores any signal; that parent expects fx
//! not to take the signal. The kernel discards an ignored signal when it is
//! sent, so the signal never ends fx, and the terminal is given back by the
//! end that does come.
//!
//! The ignore is for fx alone. An exec keeps an ignored signal, so every
//! child fx starts gets `child_default_signals` at their default instead, as
//! it would from fx's own handlers: Ctrl+C still stops a command in fx's
//! terminal session (`process_group.zig`, `darwin_process_spawn.zig`).

const std = @import("std");

/// The signals that close, cancel, or suspend a program, which every child
/// fx starts gets at their default.
pub const child_default_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT, .TSTP };

/// Puts each of `child_default_signals` at its default. A forked child runs
/// it before its exec, so it calls only sigaction(2), which is
/// async-signal-safe.
pub fn defaultChildSignals() callconv(.c) void {
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (child_default_signals) |sig| std.posix.sigaction(sig, &default, null);
}

/// `child_default_signals` as a set, for `posix_spawnattr_setsigdefault`.
pub fn childDefaultSignalSet() std.posix.sigset_t {
    var set = std.posix.sigemptyset();
    for (child_default_signals) |sig| std.posix.sigaddset(&set, sig);
    return set;
}

/// Installs `action` for `sig` unless `sig` is ignored, and returns the
/// action it replaced, for the caller to put back. Null means `sig` stays
/// ignored and there is nothing to put back.
pub fn installUnlessIgnored(sig: std.posix.SIG, action: *const std.posix.Sigaction) ?std.posix.Sigaction {
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(sig, null, &current);
    if (current.handler.handler == std.posix.SIG.IGN) return null;
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(sig, action, &previous);
    return previous;
}

fn testHandler(_: std.posix.SIG) callconv(.c) void {}

fn testAction(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
}

test "installUnlessIgnored leaves each close signal that starts ignored, and returns nothing to put back" {
    const ignored = testAction(std.posix.SIG.IGN);
    const handled = testAction(testHandler);
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP, .TSTP }) |sig| {
        var saved: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &ignored, &saved);
        defer std.posix.sigaction(sig, &saved, null);

        try std.testing.expect(installUnlessIgnored(sig, &handled) == null);
        var now: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &now);
        // `handler` is an untagged C union, so compare the handler pointer, the field the install sets.
        try std.testing.expect(now.handler.handler == std.posix.SIG.IGN);
    }
}

test "installUnlessIgnored takes a signal at its default or with another handler, and returns what it replaced" {
    const handled = testAction(testHandler);
    for ([_]?std.posix.Sigaction.handler_fn{ std.posix.SIG.DFL, testHandlerOther }) |start| {
        const starting = testAction(start);
        var saved: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.HUP, &starting, &saved);
        defer std.posix.sigaction(std.posix.SIG.HUP, &saved, null);

        const replaced = installUnlessIgnored(std.posix.SIG.HUP, &handled) orelse return error.TestUnexpectedResult;
        var now: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.HUP, null, &now);
        try std.testing.expect(now.handler.handler == @as(?std.posix.Sigaction.handler_fn, testHandler));
        try std.testing.expect(replaced.handler.handler == start);
    }
}

var other_handler_calls = std.atomic.Value(u32).init(0);

fn testHandlerOther(_: std.posix.SIG) callconv(.c) void {
    _ = other_handler_calls.fetchAdd(1, .seq_cst);
}
