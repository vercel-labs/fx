const std = @import("std");
const builtin = @import("builtin");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const diff_mod = @import("../core/output/diff.zig");
const types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const display_width = @import("../core/shared/display_width.zig");
const link_rows = @import("../core/shared/link_rows.zig");
const render_engine = @import("render_engine.zig");
const render_request = @import("render_request.zig");
const shared_theme = @import("../core/shared/theme.zig");
const themes = @import("../core/themes/themes.zig");
const shell_runtime = @import("shell_runtime.zig");
const test_pty = @import("../core/shared/test_pty.zig");
const shimmer_runtime = @import("transcript/shimmer_runtime.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const transcript_painter = @import("transcript/painter.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const transcript_io = @import("transcript/io.zig");
const vt_emulator = @import("../core/terminal/engine.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const tooling_presentation = @import("../core/tooling/tool_presentation.zig");
const ui_render = @import("render.zig");
const ui_terminal = @import("terminal/terminal.zig");
const late_answers = @import("terminal/late_answers.zig");
pub const paste_marks = @import("terminal/paste_marks.zig");
const terminal_hangup = @import("../core/shared/terminal_hangup.zig");
const ready_read = @import("terminal/ready_read.zig");
const signal_disposition = @import("../core/shared/signal_disposition.zig");
const job_stop = @import("../core/shared/job_stop.zig");
const activity_status = @import("../core/output/activity_status.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

const restore_terminal_sequence = "\x1b[0m\x1b]8;;\x1b\\\x1b[?25h\x1b[?7h\n";
const prepare_terminal_sequence = "\x1b[0m\x1b]8;;\x1b\\\x1b[?7l";
/// CAN, which ends a sequence the terminal is inside of.
const cancel_sequence: u8 = 0x18;
/// The transient row under the answer: hidden, or the turn's word while its
/// model works or thinks, as the TUI says it (RULES A1).
const ActivityRow = union(enum) {
    hidden,
    working,
    thinking,
    held_block: types.HeldBlockProgress,
};

/// Where a resize finds the split relative to the hidden cursor (`Runtime.splitAtNewSize`).
const CursorRest = enum {
    /// No frame went out in this live area yet.
    nothing_drawn,
    /// On the first row that can still change, after its text for a single open row.
    first_unfinished_row,
    /// Just after the last cell of the last row, which is finished. A
    /// terminal that moves that row to a narrower width can put the cursor
    /// on the row after it, so the split leaves one blank row there.
    last_finished_row,
};

/// What a resize keeps of the live area: the rows from `rest` on are drawn
/// again at the new size, with the transcript from `kept` on.
const Split = struct {
    rest: CursorRest = .nothing_drawn,
    kept: transcript_runtime.KeptTranscript = .{},
};

const Cell = struct { row: u16, col: u16 };

/// Where the cursor rests after a frame, what a resize then keeps, and where
/// the cursor goes for a prompt, the end, or a signal's give-back: the end
/// of the transcript the frame shows.
const Resting = struct {
    at: Cell,
    split: Split,
    end: Cell,
};
/// Autowrap is on only while an outside prompt prints; see `beginOutsidePrompt`.
const outside_prompt_terminal_sequence = "\x1b[?7h";
/// Frames keep the cursor hidden where it rests (`CursorRest`); a prompt shows it.
const show_cursor_sequence = "\x1b[?25h";

/// What fx ask gives the terminal back when a signal ends or stops it, as
/// its normal end does: read in signal context, so atomic. The presentation
/// publishes it after each write, from what the shadow says the terminal
/// holds, and widens it to the theme's colors while a frame goes out
/// (`tests/tla/theme/TerminalColors.tla` GivesBack).
const giveback = struct {
    var prepared = std.atomic.Value(bool).init(false);
    var colors = std.atomic.Value(u8).init(0);
    /// A SIGCONT ended a suspend; the next push starts a new live area.
    var resumed = std.atomic.Value(bool).init(false);
    /// Set from the suspend handler's start until it set `resumed`: other
    /// threads wake at the SIGCONT too and may take the lock before the
    /// handler marks the resume, and a frame they drew then would land on
    /// rows the shell wrote over (`waitOutSuspend`).
    var suspending = std.atomic.Value(bool).init(false);
    /// A Ctrl+C asked fx ask to stop: a wait for a busy terminal ends at
    /// once, and what the terminal is still owed stays unsent (RULES P2).
    var stop_waiting = std.atomic.Value(bool).init(false);
    /// The write end of the presentation's wake pipe, which ends a wait for
    /// a busy terminal; -1 while no presentation owns stdout.
    var wake_fd = std.atomic.Value(std.posix.fd_t).init(-1);
    /// While the probe's late answers are owed (`late_answers.zig`), fx ask
    /// holds the quiet mode, and a resume takes it again. Once a probe left
    /// answers owed, `own_mode_saved` stays set: a close signal and a suspend
    /// then always put the terminal's own mode back, which is right at any
    /// close, whichever thread the signal lands on. Both modes are written
    /// once, before `own_mode_saved` is set, and never again, so a handler
    /// never reads one half written.
    var quiet_held = std.atomic.Value(bool).init(false);
    var own_mode_saved = std.atomic.Value(bool).init(false);
    var own_mode: std.posix.termios = undefined;
    var quiet_mode: std.posix.termios = undefined;
    /// The terminal on which the approval prompt turned bracketed paste mode
    /// on while it waits for its line (`beginPasteMode`), or -1. A close
    /// signal and a suspend turn it off, and a resume on again.
    var paste_mode_fd = std.atomic.Value(std.posix.fd_t).init(-1);
    /// Where the cursor goes before the give-back, `row << 16 | col`, while
    /// it rests above what the last frame shows; 0 while it is there
    /// already, such as during a prompt (`Runtime.moveCursorToEnd`).
    var end_cell = std.atomic.Value(u32).init(0);
    /// While `suspendHandler` is installed: the action it replaced, and the
    /// forecast for the stop it raises. The forecast is read at the install,
    /// before any raise; the handler cannot trace, so `restartAfterResume`
    /// traces it after the resume. Install and uninstall set and clear it
    /// whole.
    const SuspendInstall = struct {
        old_action: std.posix.Sigaction,
        stop_forecast: ?job_stop.StopDiscard,
    };
    var suspend_install: ?SuspendInstall = null;

    const foreground_bit: u8 = 1;
    const background_bit: u8 = 2;
    const handles_suspend = shell_runtime.supports_resize_signal;
    fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
        return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    }

    fn bits(foreground: bool, background: bool) u8 {
        return (if (foreground) foreground_bit else 0) | (if (background) background_bit else 0);
    }

    fn sequence(held: u8) []const u8 {
        return switch (@as(u2, @truncate(held))) {
            inline else => |b| comptime ui_terminal.themeColorsResetSequence(b & foreground_bit != 0, b & background_bit != 0) ++ restore_terminal_sequence,
        };
    }

    fn installSuspend() void {
        if (comptime !handles_suspend) return;
        if (suspend_install != null) return;
        // A parent that starts fx with SIGTSTP ignored, as `trap '' TSTP`
        // does, expects fx not to stop.
        const action = actionOf(suspendHandler);
        const old_action = signal_disposition.installUnlessIgnored(std.posix.SIG.TSTP, &action) orelse return;
        suspend_install = .{ .old_action = old_action, .stop_forecast = job_stop.forecastAtDefaultStop() };
    }

    fn uninstallSuspend() void {
        if (comptime !handles_suspend) return;
        const install = suspend_install orelse return;
        std.posix.sigaction(std.posix.SIG.TSTP, &install.old_action, null);
        suspend_install = null;
    }

    /// The forecast for the stop the installed handler raises; null when it
    /// is not installed.
    fn stopForecast() ?job_stop.StopDiscard {
        const install = suspend_install orelse return null;
        return install.stop_forecast;
    }

    /// Gives the terminal back, stops fx as SIGTSTP does, and after SIGCONT
    /// takes the next suspend again, and the quiet mode while late probe
    /// answers are still owed. Async-signal-safe: atomics, write(2),
    /// tcsetattr(3), sigaction(2), sigprocmask(2), and raise(3).
    fn suspendHandler(_: std.posix.SIG) callconv(.c) void {
        suspending.store(true, .release);
        giveBackTerminal();
        const default_action = actionOf(std.posix.SIG.DFL);
        std.posix.sigaction(std.posix.SIG.TSTP, &default_action, null);
        var unblock = std.posix.sigemptyset();
        std.posix.sigaddset(&unblock, std.posix.SIG.TSTP);
        std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
        _ = std.c.raise(std.posix.SIG.TSTP);
        // Signal context cannot recover from a failed tcsetattr; without the
        // quiet mode a late answer is echoed, as before this hold existed.
        if (quiet_held.load(.acquire)) io_mod.tcsetattr(std.posix.STDIN_FILENO, .NOW, quiet_mode) catch {};
        // The approval prompt still waits for its line: pastes are marked again.
        const paste_fd = paste_mode_fd.load(.acquire);
        if (paste_fd >= 0) _ = std.c.write(paste_fd, paste_mode_on.ptr, paste_mode_on.len);
        const action = actionOf(suspendHandler);
        std.posix.sigaction(std.posix.SIG.TSTP, &action, null);
        resumed.store(true, .release);
        suspending.store(false, .release);
    }
};

/// Waits until a suspend handler that runs on another thread marked the
/// resume (`giveback.suspending`), so a check of `resumed` after it sees
/// every SIGCONT that woke the caller. The handler clears it right after the
/// SIGCONT, and a handler on the caller's own thread runs to its end first.
/// A signal handler can wake no condition, so the wait polls; while fx is
/// stopped no thread runs, so it polls only the moments after the SIGCONT.
fn waitOutSuspend() void {
    while (giveback.suspending.load(.acquire)) io_mod.sleep(suspend_poll_ns);
}

const suspend_poll_ns = std.time.ns_per_ms;

/// Ends a wait of fx ask's presentation for a busy terminal at once, and
/// every later one: a Ctrl+C must end fx ask, also while the terminal does
/// not read (RULES P2). What the terminal is still owed stays unsent. The cancel
/// handler calls it. Async-signal-safe: atomics and one write(2).
pub fn stopWaitingForTerminal() void {
    giveback.stop_waiting.store(true, .release);
    const fd = giveback.wake_fd.load(.acquire);
    if (fd < 0) return;
    const byte = [1]u8{0};
    _ = std.c.write(fd, &byte, 1);
}

/// Gives the terminal back what fx ask's presentation set: its text color
/// and background, autowrap, and the cursor, and the terminal's own mode
/// while late probe answers held the quiet one. A close signal's last step
/// and the suspend call it. Async-signal-safe: atomic loads, tcsetattr(3),
/// and one write(2).
pub fn giveBackTerminal() void {
    // Signal context cannot recover from a failed tcsetattr either; a
    // terminal that takes no mode has hung up or gone.
    if (giveback.own_mode_saved.load(.acquire)) io_mod.tcsetattr(std.posix.STDIN_FILENO, .NOW, giveback.own_mode) catch {};
    // The approval prompt's bracketed paste mode goes off with fx, or while
    // it is stopped. Signal context cannot recover from a failed write.
    const paste_fd = giveback.paste_mode_fd.load(.acquire);
    if (paste_fd >= 0) _ = std.c.write(paste_fd, paste_mode_off.ptr, paste_mode_off.len);
    if (!giveback.prepared.load(.acquire)) return;
    const end = giveback.end_cell.load(.acquire);
    if (end != 0) {
        var buf: [cursor_move_max_bytes]u8 = undefined;
        const move = cursorMove(&buf, .{ .row = @truncate(end >> 16), .col = @truncate(end) });
        // Signal context cannot recover from a failed write.
        _ = std.c.write(std.posix.STDOUT_FILENO, move.ptr, move.len);
    }
    const bytes = giveback.sequence(giveback.colors.load(.acquire));
    // Signal context cannot recover from a failed write.
    _ = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr, bytes.len);
}

const cursor_move_max_bytes = "\x1b[65535;65535H".len;

/// The bytes that move the cursor to `cell`, written into `buf`. Allocates
/// nothing and takes no lock, so a signal handler may call it.
fn cursorMove(buf: *[cursor_move_max_bytes]u8, cell: Cell) []const u8 {
    var writer = std.Io.Writer.fixed(buf);
    // The buffer holds the longest move, so the print cannot fail.
    writer.print("\x1b[{d};{d}H", .{ cell.row, cell.col }) catch unreachable;
    return writer.buffered();
}

test "a cursor move names its row and column, up to the largest" {
    var buf: [cursor_move_max_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[3;14H", cursorMove(&buf, .{ .row = 3, .col = 14 }));
    try std.testing.expectEqualStrings("\x1b[65535;65535H", cursorMove(&buf, .{ .row = 65535, .col = 65535 }));
}

/// fx ask's terminal goes back to the shell at exit only once no paste
/// that fx read part of is open: the shell would run the lines of its rest.
/// At `finish` and a normal teardown, it reads and
/// drops the input through the paste tracker, with no bound and no timer,
/// until the read that carries the paste's end marker ended and nothing
/// waits. The terminal says so once, when the wait for the rest begins. A Ctrl+C,
/// a hang-up, or the end of the input ends it at once; after a Ctrl+C, what
/// is queued is dropped. Never its bytes in the trace: they may be a secret.
pub fn settleOpenPasteAtExit() void {
    settleOpenPasteAtExitOn(std.posix.STDIN_FILENO);
}

/// `settleOpenPasteAtExit` for fx ask's input `fd`.
pub fn settleOpenPasteAtExitOn(fd: std.posix.fd_t) void {
    if (comptime builtin.target.os.tag == .wasi) return;
    if (!paste_marks.holdsTerminalAtExit()) return;
    if (giveback.stop_waiting.load(.acquire)) return dropQueuedInputTraced(fd, "cancel");
    if (terminal_hangup.terminalHungUp(fd)) return;
    const wake = std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch |err| {
        debug_trace.logf("ask", "open paste at exit not read err={s}: queued input is dropped", .{@errorName(err)});
        return dropQueuedInputTraced(fd, "no wake pipe");
    };
    defer {
        _ = std.c.close(wake[0]);
        _ = std.c.close(wake[1]);
    }
    // A Ctrl+C on any thread wakes this wait (`stopWaitingForTerminal`).
    const old_wake = giveback.wake_fd.swap(wake[1], .acq_rel);
    defer giveback.wake_fd.store(old_wake, .release);
    // The notice goes to the terminal, where paste mode went: stderr when it
    // is one, else stdout (`beginRunPasteMode`).
    const paste_fd = giveback.paste_mode_fd.load(.acquire);
    const notice_fd = if (paste_fd >= 0) paste_fd else std.posix.STDERR_FILENO;
    const outcome = readOpenPasteToEnd(fd, &paste_marks.fx_ask_stdin, paste_marks.fx_ask_line_open.load(.acquire), wake[0], &giveback.stop_waiting, notice_fd);
    debug_trace.logf("ask", "open paste at exit read bytes={d} ended={s} waited={}", .{ outcome.dropped, @tagName(outcome.end), outcome.waited });
    if (outcome.end == .stopped) return dropQueuedInputTraced(fd, "cancel");
    paste_marks.fx_ask_line_open.store(false, .release);
}

/// How a `[y/N]` prompt's read of an open paste ended.
const PromptPasteEnd = enum { ended, input_gone };

/// A `[y/N]` prompt outside fx ask read part of a paste or, with
/// `line_open`, of a line: reads and drops the input through `marks` until
/// the paste's end marker and the line's end came and nothing waits, with no
/// timer and the exit notice. The
/// prompt's close signals end it: their handler puts back the terminal mode
/// saved here (`giveBackTerminal`) and ends fx. Never its bytes in the trace.
pub fn readPromptPasteToEnd(fd: std.posix.fd_t, marks: *paste_marks.Tracker, line_open: bool) PromptPasteEnd {
    if (comptime builtin.target.os.tag == .wasi) return .ended;
    const saved = io_mod.tcgetattr(fd) catch null;
    const takes_mode = saved != null and !giveback.own_mode_saved.load(.acquire);
    if (takes_mode) {
        giveback.own_mode = saved.?;
        giveback.own_mode_saved.store(true, .release);
    }
    defer if (takes_mode) giveback.own_mode_saved.store(false, .release);
    const paste_fd = giveback.paste_mode_fd.load(.acquire);
    const notice_fd = if (paste_fd >= 0) paste_fd else std.posix.STDERR_FILENO;
    // Nothing sets it: a close signal ends fx through its handler instead,
    // and poll(2) skips the wake fd -1.
    const never_stops: std.atomic.Value(bool) = .init(false);
    const outcome = readOpenPasteToEnd(fd, marks, line_open, -1, &never_stops, notice_fd);
    debug_trace.logf("decision", "open paste at a [y/N] prompt read bytes={d} ended={s} waited={}", .{ outcome.dropped, @tagName(outcome.end), outcome.waited });
    return if (outcome.end == .input_gone) .input_gone else .ended;
}

/// A close signal's step before the give-back: a paste that fx read part of
/// is not waited for (RULES P2), its queued rest is dropped, so the shell runs
/// none of it. With `may_trace`, on a plain thread, the
/// trace says how many bytes it dropped. Without it, async-signal-safe:
/// atomic loads and one tcflush(3).
pub fn dropOpenPasteAtClose(may_trace: bool) void {
    if (comptime builtin.target.os.tag == .wasi) return;
    if (!paste_marks.holdsTerminalAtExit()) return;
    if (may_trace) return dropQueuedInputTraced(std.posix.STDIN_FILENO, "close signal");
    // A terminal that takes no drop has hung up or gone; signal context
    // cannot trace it.
    _ = io_mod.dropQueuedInput(std.posix.STDIN_FILENO);
}

fn dropQueuedInputTraced(fd: std.posix.fd_t, reason: []const u8) void {
    const queued = shell_runtime.queuedInputBytes(fd) catch 0;
    const dropped = io_mod.dropQueuedInput(fd);
    debug_trace.logf("ask", "open paste at exit dropped queued bytes={d} reason={s} taken={}", .{ queued, reason, dropped });
}

const open_paste_notice = "Waiting for the end of a paste before fx exits. Press Ctrl+C to drop it.\n";

/// `open_paste_notice` when no paste is open but a line is.
const open_line_notice = "Waiting for the end of a line before fx exits. Press Enter to go on.\n";

const OpenPasteRead = struct {
    end: enum { ended, input_gone, stopped },
    dropped: usize = 0,
    /// Whether it waited for more input, and so said it on `notice_fd`.
    waited: bool = false,
};

/// Reads `fd` through the paste tracker `marks` until no paste, no line and
/// no marker is left unfinished and nothing waits, waiting with no timer
/// while one is (`paste_marks.leftUnfinished`). `line_open` says whether the
/// bytes read before left a line open. Ends at a stop request, which
/// `wake_fd` wakes, or when the input ends.
fn readOpenPasteToEnd(
    fd: std.posix.fd_t,
    marks: *paste_marks.Tracker,
    line_open_before: bool,
    wake_fd: std.posix.fd_t,
    stop: *const std.atomic.Value(bool),
    notice_fd: std.posix.fd_t,
) OpenPasteRead {
    var result: OpenPasteRead = .{ .end = .ended };
    var line_open = line_open_before;
    if (terminal_hangup.terminalHungUp(fd)) return .{ .end = .input_gone };
    const own = io_mod.tcgetattr(fd) catch null;
    if (own) |mode| {
        var reading = mode;
        reading.lflag.ICANON = false;
        reading.lflag.ECHO = false;
        reading.cc[@backingInt(std.posix.V.MIN)] = 0;
        reading.cc[@backingInt(std.posix.V.TIME)] = 0;
        // A terminal that takes no mode is read as it is: the wait still
        // ends at the end marker, a stop, or the end of the input.
        io_mod.tcsetattr(fd, .NOW, reading) catch |err| {
            debug_trace.logf("ask", "terminal mode for the open paste read not set err={s}", .{@errorName(err)});
        };
    }
    defer if (own) |mode| io_mod.tcsetattr(fd, .NOW, mode) catch |err| {
        debug_trace.logf("ask", "terminal mode not put back after an open paste at exit err={s}", .{@errorName(err)});
    };
    // It says once what it waits for: a paste, then a line that the paste's
    // text left open.
    var said: enum { nothing, paste, line } = .nothing;
    while (true) {
        if (stop.load(.acquire)) {
            result.end = .stopped;
            break;
        }
        var fds = [_]std.posix.pollfd{
            .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const waiting = paste_marks.leftUnfinished(marks, line_open);
        const waits_for: @TypeOf(said) = if (marks.inside) .paste else .line;
        if (waiting and said != waits_for and !inputWaits(fd)) {
            result.waited = true;
            said = waits_for;
            const notice = if (waits_for == .paste) open_paste_notice else open_line_notice;
            _ = std.c.write(notice_fd, notice.ptr, notice.len);
        }
        const ready = std.c.poll(&fds, fds.len, if (waiting) -1 else 0);
        if (ready < 0) {
            if (std.posix.errno(ready) == .INTR) continue;
            result.end = .input_gone;
            break;
        }
        if (fds[1].revents != 0) {
            var wake_bytes: [16]u8 = undefined;
            _ = std.c.read(wake_fd, &wake_bytes, wake_bytes.len);
            continue;
        }
        if (ready == 0) break;
        if (fds[0].revents & std.posix.POLL.IN == 0) {
            result.end = .input_gone;
            break;
        }
        var bytes: [4096]u8 = undefined;
        const n = switch (ready_read.afterReady(std.posix.read(fd, &bytes))) {
            .bytes => |count| count,
            .again => continue,
            .ended, .failed => {
                result.end = .input_gone;
                break;
            },
        };
        line_open = paste_marks.feedLine(marks, bytes[0..n], line_open);
        result.dropped += n;
    }
    if (result.end != .stopped) paste_marks.fx_ask_read_cut.store(false, .release);
    return result;
}

fn inputWaits(fd: std.posix.fd_t) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return false;
    return ready > 0 and fds[0].revents & std.posix.POLL.IN != 0;
}

const paste_mode_on = "\x1b[?2004h";
const paste_mode_off = "\x1b[?2004l";

/// Turns bracketed paste mode on on terminal `fd` while the approval prompt
/// waits for its line, so a paste comes between `ESC [ 200 ~` and
/// `ESC [ 201 ~` and never answers it by itself. `endPasteMode` turns it
/// off; until then a close signal or a suspend does (`giveBackTerminal`).
pub fn beginPasteMode(fd: std.posix.fd_t) void {
    // Published before the write, so a signal between them still turns the
    // mode off.
    giveback.paste_mode_fd.store(fd, .release);
    // A Ctrl+Z turns the mode off and the resume on again, also with no
    // presentation.
    giveback.installSuspend();
    _ = std.c.write(fd, paste_mode_on.ptr, paste_mode_on.len);
}

/// Whether a prompt already turned bracketed paste mode on.
pub fn pasteModeHeld() bool {
    return giveback.paste_mode_fd.load(.acquire) >= 0;
}

pub fn endPasteMode() void {
    const fd = giveback.paste_mode_fd.swap(-1, .acq_rel);
    if (fd >= 0) _ = std.c.write(fd, paste_mode_off.ptr, paste_mode_off.len);
    if (!giveback.prepared.load(.acquire)) giveback.uninstallSuspend();
}

/// The tools and workspace a started command's row is read against
/// (`TranscriptRuntime.nameStartedCommand`). Borrowed from `fx ask`'s run.
pub const CommandRows = struct {
    registry: tool_dispatch.Registry,
    workspace_root: []const u8,
    /// The run's terminal sessions, for the row of a call that acts on one.
    sessions: tooling_presentation.LiveSessions,
};

/// The theme colors a terminal holds, as OSC 10 and 11 gave them.
const HeldColors = struct {
    foreground: ?u24 = null,
    background: ?u24 = null,
};

/// Tests only: how many callers are inside `Runtime.stopRoomWait` at once,
/// and the most there were, so a test can show that one caller at a time
/// joins and clears the task.
var test_room_stops_inside: std.atomic.Value(u32) = .init(0);
var test_room_stops_most: std.atomic.Value(u32) = .init(0);
/// Tests only: runs inside `Runtime.stopRoomWait`, before it stops the task.
var test_in_room_stop: ?*const fn () void = null;
/// Tests only: runs on the room task after it decided to end and let go of
/// the lock, before it returns, on every way out.
var test_at_room_exit: ?*const fn (*Runtime) void = null;
/// Tests only: runs on the room task where a wake ended its wait for room.
var test_at_room_woken: ?*const fn (*Runtime) void = null;
/// Tests only: runs in `Runtime.waitForTerminal` where a wake ended its wait.
var test_at_wait_woken: ?*const fn (*Runtime) void = null;

/// Tests only: brackets each taker's await of the room task, so a test can
/// count the takers inside one at once and run a hook there.
fn enterRoomStopForTest() void {
    if (!builtin.is_test) return;
    const inside = test_room_stops_inside.fetchAdd(1, .acq_rel) + 1;
    _ = test_room_stops_most.fetchMax(inside, .acq_rel);
    if (test_in_room_stop) |hook| hook();
}

fn leaveRoomStopForTest() void {
    if (!builtin.is_test) return;
    _ = test_room_stops_inside.fetchSub(1, .acq_rel);
}

fn runTestHook(hook: ?*const fn (*Runtime) void, runtime: *Runtime) void {
    if (!builtin.is_test) return;
    if (hook) |run| run(runtime);
}

/// Tests only: whether a Ctrl+C asked fx ask to stop waiting.
pub fn stopWaitingRequestedForTest() bool {
    return giveback.stop_waiting.load(.acquire);
}

/// Forgets an earlier Ctrl+C. The Ctrl+C handler's install calls it, before
/// any probe or presentation, so a Ctrl+C from then on stays for the run
/// (RULES P2); tests call it so one test's stop does not reach the next.
pub fn clearStopWaiting() void {
    giveback.stop_waiting.store(false, .release);
}

/// Where the live area's next frame goes (`Runtime.live_place`).
const LivePlace = enum {
    /// Where the shadow says.
    known,
    /// Below a command's request prompt, which owns the screen
    /// (`beginRequestPrompt`): the run's pushes go on into the live area,
    /// which is drawn once the prompt's end finds the cursor.
    below_request_prompt,
    /// Below a prompt that ended after a Ctrl+C. Only the terminal knows
    /// where, and fx ask asks it nothing more (RULES P2), so what is pushed stays
    /// pending until `finish` drops it.
    unknown_after_cancel,
};

/// The room task's life (`Runtime.room`).
const RoomLife = enum {
    /// No task, or one awaited.
    stopped,
    /// A task runs; it sees new bytes on its next step.
    running,
    /// The task decided to end, under the lock, and never takes it again.
    exiting,
    /// A taker asked it to end and awaits it with the lock released; only
    /// that taker awaits it.
    stopping,
};

pub const Runtime = struct {
    alloc: Allocator,
    shell: TranscriptRuntime,
    metrics: Metrics = .{},
    no_color: bool,
    activity_row: ActivityRow = .working,
    /// The turn's phase as the activity row shows it, which keeps Running
    /// through the steps of a burst of calls (`activity_status.shownTurnPhase`).
    shown_phase: types.TurnPhase = .working,
    terminal_prepared: bool = false,
    finished: bool = false,
    /// True once `deinit` has run. The value stays in its owner's frame, so the owner's teardown can still read it.
    freed: bool = false,
    /// True once an outside prompt has restarted this presentation. Tool events
    /// for calls that started before the prompt have no row here; see `pushToolLifecycle`.
    restarted_below_prompt: bool = false,
    pending_error: ?anyerror = null,
    /// Why the startup probe showed fx's own colors in place of the
    /// configured theme, for the caller's first notice.
    theme_notice: ThemeNotice = .{},
    /// What names a started command's row as the TUI does (RULES A1); `fx ask`
    /// sets it once its tools are known. Null leaves core's status line.
    command_rows: ?CommandRows = null,
    /// Where the live area's next frame goes. Only at a known place does a
    /// frame go out; elsewhere pushes stay pending.
    live_place: LivePlace = .known,
    /// What a resize keeps of the live area, as the last frame left it.
    split: Split = .{},
    /// Where the last frame's end is, while the cursor rests above it
    /// (`Resting.end`); null once the cursor went there.
    end: ?Cell = null,
    // Who owns the terminal's output, all under `mutex`: the takers, which
    // wait for the terminal themselves, and the room task's life
    // (`tests/tla/ask_presentation/RoomOwner.tla`). Only one record says it,
    // so a start is never lost and each task is awaited exactly once.

    /// The callers that wait for the terminal themselves: `finish`, an
    /// outside prompt, teardown, and init while `self` may still move. No
    /// room task starts while one is counted, and each stops the running
    /// task before it writes (`takeOverTerminal`).
    takers: u32 = 0,
    /// The life of the one task that sends what fx ask owes a busy terminal
    /// once it takes bytes again, and the frame that waited for it, while
    /// no push comes (`roomWait`).
    room: RoomLife = .stopped,
    /// The task while `room` is running, exiting or stopping.
    room_task: ?std.Io.Future(void) = null,
    /// A task that decided to end, which a start replaced before anyone
    /// awaited it. It never takes the lock again, so whoever comes next, a
    /// start, a taker or teardown, awaits it under the lock. At most one.
    room_retired: ?std.Io.Future(void) = null,
    /// Signalled when a stopping task is stopped, for a taker that found it
    /// stopping and waits behind the taker that awaits it.
    room_stopped: std.Io.Condition = .init,
    /// Wakes the task or a wait for room: its read end is polled with the
    /// terminal, and a Ctrl+C writes to it (`stopWaitingForTerminal`).
    wake_pipe: [2]std.posix.fd_t = .{ -1, -1 },
    /// Taken by every push, so only one thread writes the live area at a time.
    /// `beginOutsidePrompt` takes it too and keeps it until `endOutsidePrompt`,
    /// so pushes from other threads wait while a prompt owns the screen.
    mutex: std.Io.Mutex = .init,

    pub fn init(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
    ) !Runtime {
        const raw_layout = try ui_terminal.queryLayout(std.posix.STDOUT_FILENO, 0);
        const layout = zeroFooterLayout(raw_layout);
        var terminal = shell_runtime.TerminalState{};
        var theme_notice: ThemeNotice = .{};
        const cursor = probeTerminal(&terminal, layout, no_color, .startup, &theme_notice);
        var runtime = try initConfigured(
            alloc,
            header,
            no_color,
            std.Io.File.stdout(),
            layout,
            cursor,
            shell_runtime.detectSyncUpdatesEnabled(alloc),
        );
        runtime.theme_notice = theme_notice;
        return runtime;
    }

    pub fn setCollapseToolCalls(self: *Runtime, enabled: bool) void {
        self.shell.collapse_tool_calls = enabled;
    }

    /// Why `fx ask` shows fx's own colors in place of the configured theme,
    /// or null when the theme shows.
    pub fn themeNotice(self: *const Runtime) ?[]const u8 {
        return self.theme_notice.text();
    }

    /// For tests in other modules: a presentation on `stdout_file` with a fixed layout, with no terminal probe.
    pub fn initConfiguredForTest(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        return initConfigured(alloc, header, no_color, stdout_file, layout, cursor, sync_updates_enabled);
    }

    fn initConfigured(
        alloc: Allocator,
        header: ui_render.AskHeader,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
    ) !Runtime {
        var self = try initBare(alloc, no_color, stdout_file, layout, cursor, sync_updates_enabled, false, .{}, null);
        errdefer self.deinit();
        self.activity_row = .working;
        // `self` moves when it returns, so no task may hold its address yet:
        // init counts as a taker. A first frame the terminal did not take
        // waits for the first push, or for `finish`.
        self.takers = 1;
        self.wake_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch |err| blk: {
            debug_trace.logf("ask", "wake pipe not made err={s}: a wait for the terminal cannot be woken", .{@errorName(err)});
            break :blk .{ -1, -1 };
        };
        // A Ctrl+C that came before, during the probe, stays: the Ctrl+C
        // handler's install clears the stop, not this (`clearStopWaiting`).
        if (stdout_file.handle == std.posix.STDOUT_FILENO) giveback.wake_fd.store(self.wake_pipe[1], .release);

        const banner = try ui_render.askHeaderMessage(alloc, header);
        defer alloc.free(banner);
        try self.shell.writeTranscriptClassified(
            alloc,
            &self.metrics,
            banner,
            true,
            .welcome,
        );
        try self.render();
        self.takers = 0;
        return self;
    }

    /// A presentation whose live area starts at `cursor`, with no transcript
    /// yet, on a terminal that holds `held`. With `owed`, the new area takes
    /// what the terminal is still owed, so its own first bytes go after it.
    fn initBare(
        alloc: Allocator,
        no_color: bool,
        stdout_file: std.Io.File,
        layout: types.Layout,
        cursor: shell_runtime.CursorPosition,
        sync_updates_enabled: bool,
        collapse_tool_calls: bool,
        held: HeldColors,
        owed: ?*transcript_io.OwedBytes,
    ) !Runtime {
        var self = Runtime{
            .alloc = alloc,
            .shell = .{
                .stdout_file = stdout_file,
                .sync_updates_enabled = sync_updates_enabled,
                .collapse_tool_calls = collapse_tool_calls,
                .history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(alloc),
                .frame_presentation = if (no_color) .neutral else .styled,
                .layout = layout,
                .notebook = .{ .transcript_release = .{ .policy = .append_only } },
                .tail_last_line = .open,
                .keeps_held_screen = true,
                // fx ask is append-only with no interactive composer or Ctrl+O
                // during streaming; never paint the tail ahead of earlier rows.
                .inline_burst_defer_bytes = std.math.maxInt(usize),
            },
            .no_color = no_color,
            .activity_row = .hidden,
        };
        errdefer self.deinit();

        try self.shell.initBacking(alloc);
        try self.shell.enableShadowVt(alloc);
        // Before the first write, which publishes the shadow's colors to the
        // signal paths (`tests/tla/theme/TerminalColors.tla` GivesBack).
        self.shell.shadow_vt.?.default_foreground = held.foreground;
        self.shell.shadow_vt.?.default_background = held.background;
        self.shell.setCommandOutputRenderPolicy(.{
            .code_highlight_theme = if (ui_render.is_light) .light else .dark,
        });
        const start = shell_runtime.normalizeStartCursor(layout, cursor);
        self.shell.shadow_vt.?.cursor_row = start.row;
        self.shell.shadow_vt.?.cursor_col = start.col;
        self.shell.cursor_row = start.row;
        self.shell.cursor_col = start.col;

        if (owed) |queue| std.mem.swap(transcript_io.OwedBytes, &self.shell.terminal_owed, queue);
        self.terminal_prepared = true;
        try self.writeTerminalBytes(prepare_terminal_sequence);
        if (self.shell.stdout_file.handle == std.posix.STDOUT_FILENO) {
            giveback.prepared.store(true, .release);
            giveback.installSuspend();
        }
        try self.shell.initViewport(&self.metrics, start.row);
        return self;
    }

    pub fn deinit(self: *Runtime) void {
        // The task uses the shell, so it ends first, on every way out: an
        // error, a hang-up and a Ctrl+C alike. Teardown waits for no
        // terminal (RULES P2). Teardown is a taker: a prompt that still owns the
        // terminal holds the lock, so this waits for it, and no task starts
        // again, since teardown stays counted.
        self.mutex.lockUncancelable(io_mod.getIo());
        self.takers += 1;
        self.stopRoomTask();
        // Only the probe of fx ask's own terminal leaves answers owed.
        abandonLateAnswers("teardown");
        self.mutex.unlock(io_mod.getIo());
        if (!self.finished) {
            if (self.activity_row != .hidden and self.pending_error == null) {
                self.activity_row = .hidden;
                // Best-effort clear on teardown; stdout may already be closed.
                self.render() catch {};
            }
            // Best-effort restore on teardown; stdout may already be closed.
            self.restoreTerminal() catch {};
        }
        self.shell.deinit(self.alloc);
        if (self.wake_pipe[1] >= 0) {
            if (giveback.wake_fd.load(.acquire) == self.wake_pipe[1]) giveback.wake_fd.store(-1, .release);
            _ = std.c.close(self.wake_pipe[0]);
            _ = std.c.close(self.wake_pipe[1]);
            self.wake_pipe = .{ -1, -1 };
        }
        self.finished = true;
        self.freed = true;
    }

    pub fn semanticSink(self: *Runtime) @import("../core/agent/agent_runtime.zig").SemanticPresentationSink {
        return .{
            .ctx = self,
            .table = pushTable,
            .code_block = pushCodeBlock,
            .thematic_rule = pushThematicRule,
            .assistant_tail = pushAssistantTail,
            .text_and_tail = pushTextAndAssistantTail,
            .open_line_preview = .decided,
        };
    }

    /// Shows the turn's word while its model works or thinks. Text and tool
    /// rows show themselves, so the row hides for them, and stays hidden
    /// while the next step after a call has done nothing yet, as the TUI's
    /// does (RULES A1).
    pub fn showTurnPhase(self: *Runtime, next: types.TurnPhase) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished) return;
        self.shown_phase = activity_status.shownTurnPhase(self.shown_phase, next);
        const display_phase = activity_status.displayTurnPhase(
            self.shown_phase,
            self.shell.collapse_tool_calls,
            self.shell.activeToolActivityCount(),
        );
        const row: ActivityRow = switch (display_phase) {
            .working => .working,
            .thinking => .thinking,
            .generating => if (self.activity_row == .held_block) self.activity_row else .hidden,
            .running, .waiting_for_subagent => .hidden,
        };
        if (std.meta.eql(self.activity_row, row)) return;
        self.activity_row = row;
        self.render() catch |err| return self.failWith(err);
    }

    pub fn showHeldBlock(self: *Runtime, held: ?types.HeldBlockProgress) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (self.finished) return;
        const display_phase = activity_status.displayTurnPhase(
            self.shown_phase,
            self.shell.collapse_tool_calls,
            self.shell.activeToolActivityCount(),
        );
        const row: ActivityRow = if (held) |progress|
            .{ .held_block = progress }
        else switch (display_phase) {
            .working => .working,
            .thinking => .thinking,
            .generating, .running, .waiting_for_subagent => .hidden,
        };
        if (std.meta.eql(self.activity_row, row)) return;
        self.activity_row = row;
        self.render() catch |err| return self.failWith(err);
    }

    /// The open tail is applied at once: `fx ask` writes committed text without a pacer.
    fn pushAssistantTail(raw: *anyopaque, alloc: std.mem.Allocator, update: assistant_presentation.AssistantTailUpdate) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        // On an error `update` stays the caller's, as `SemanticPresentationSink.assistant_tail` says.
        try self.checkPendingError();
        const id = self.shell.stageAssistantTailUpdate(alloc, update.mode, update.prefix_delta, update.events);
        self.shell.applyStagedAssistantTail(self.alloc, id);
        self.render() catch |err| self.rememberFailure(err);
    }

    /// Applies committed text and its replacement open tail under one lock and
    /// one render, so `fx ask` never paints a blanked-tail frame between them.
    fn pushTextAndAssistantTail(
        raw: *anyopaque,
        alloc: std.mem.Allocator,
        text: []const u8,
        update: assistant_presentation.AssistantTailUpdate,
    ) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        // On an error `update` stays the caller's, as `SemanticPresentationSink.text_and_tail` says.
        try self.checkPendingError();
        if (text.len > 0) {
            self.activity_row = .hidden;
            _ = self.shell.streamAssistantChunk(self.alloc, &self.metrics, text) catch |err| return self.failWith(err);
        }
        const id = self.shell.stageAssistantTailUpdate(alloc, update.mode, update.prefix_delta, update.events);
        self.shell.applyStagedAssistantTail(self.alloc, id);
        self.render() catch |err| self.rememberFailure(err);
    }

    pub fn pushText(self: *Runtime, text: []const u8) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (text.len > 0) self.activity_row = .hidden;
        _ = self.shell.streamAssistantChunk(self.alloc, &self.metrics, text) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushRestartNotice(self: *Runtime, text: []const u8) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (text.len > 0) self.activity_row = .hidden;
        _ = self.shell.appendAssistantRestartNotice(self.alloc, text) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushToolLifecycle(self: *Runtime, event: types.ToolLifecycleEvent) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.applyToolLifecycle(self.alloc, event) catch |err| {
            if (err != error.UnknownToolLifecycleIdentity or !self.restarted_below_prompt) return self.failWith(err);
            debug_trace.logf("ask", "tool event for a call that started above the prompt has no row here", .{});
            return;
        };
        if (self.command_rows) |rows| switch (event) {
            .authoritative_started => |started| self.shell.nameStartedCommand(self.alloc, rows.registry, rows.workspace_root, rows.sessions, started),
            else => {},
        };
        self.render() catch |err| return self.failWith(err);
        switch (event) {
            .turn_finished => self.shell.finishLifecycleBatch(self.alloc) catch |err| return self.failWith(err),
            else => {},
        }
    }

    /// Marks where the turn ended, as the TUI's turn summary line does, so
    /// the row of a failure the turn ended on says why (RULES A1). `fx ask`
    /// shows no turn summary, so the mark paints nothing.
    fn markTurnEnd(self: *Runtime) !void {
        const bytes = try self.alloc.dupe(u8, "\n");
        errdefer self.alloc.free(bytes);
        const entry_id = try self.shell.appendRawBytesEntryClassifiedAt(self.alloc, bytes, .turn_summary, io_mod.milliTimestamp());
        _ = self.shell.hideEntryInline(entry_id);
    }

    pub fn pushDiffBlock(self: *Runtime, payload: diff_mod.DiffEntryPayload) !void {
        defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendRawTranscriptEntryClassified(
            self.alloc,
            payload.preview,
            .diff_block,
        ) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    pub fn pushNotice(self: *Runtime, notice: types.SemanticNotice) !void {
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        if (notice.visibility != .full_only) self.activity_row = .hidden;
        _ = self.shell.appendSemanticNotice(self.alloc, notice) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    /// Draws the end of the reply, waits until a busy terminal took it, and
    /// gives the terminal back. A slow terminal makes it wait; a Ctrl+C or a
    /// hang-up ends the wait at once (`waitForTerminal`).
    pub fn finish(self: *Runtime) !void {
        self.takeOverTerminal();
        defer self.releaseTerminalKeepingTasksOff();
        try self.checkPendingError();
        if (self.finished) return;
        // `fx ask` ends its commands' requests, and so their prompts, before
        // it finishes; a prompt still open here loses the rows pushed since.
        if (self.live_place == .below_request_prompt) debug_trace.logf("ask", "the presentation finished while a request prompt was open; the rows pushed since it began are dropped", .{});
        if (giveback.stop_waiting.load(.acquire)) return self.finishAfterCancel();
        self.activity_row = .hidden;
        self.markTurnEnd() catch |err| return self.failWith(err);
        try self.render();
        try self.waitForTerminal();
        if (giveback.stop_waiting.load(.acquire)) try self.dropReplyAfterCancel();
        try self.restoreTerminal();
        try self.waitForTerminal();
        // The terminal took the output, which came after the probe's
        // questions, so their answers have come.
        settleLateAnswers("finish");
        self.finished = true;
    }

    /// The end after a Ctrl+C: no last frame and no wait, so nothing more of
    /// the reply goes out, even when the terminal has room again; the
    /// terminal only gets its modes and colors back, best effort (RULES P2).
    fn finishAfterCancel(self: *Runtime) !void {
        debug_trace.logf("ask", "finish after a cancel: no last frame owed={d}", .{self.shell.terminal_owed.totalOwed()});
        try self.dropReplyAfterCancel();
        try self.restoreTerminal();
        // A Ctrl+C skips the read; the terminal's own mode still goes back.
        settleLateAnswers("finish");
        self.finished = true;
    }

    /// Drops the rest of the reply that the terminal is still owed, so the
    /// restore bytes do not wait behind it. CAN first ends a sequence the
    /// dropped bytes would have ended, so the terminal reads the restore
    /// bytes whole.
    fn dropReplyAfterCancel(self: *Runtime) !void {
        if (self.shell.terminal_owed.dropAll("cancel")) try self.writeTerminalBytes(&.{cancel_sequence});
    }

    fn pushTable(raw: *anyopaque, table: assistant_presentation.TablePayload) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendAssistantTableOwned(self.alloc, table) catch |err| return self.failWith(err);
        self.render() catch |err| {
            self.rememberFailure(err);
        };
    }

    fn pushCodeBlock(raw: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendAssistantCodeBlockOwned(self.alloc, block) catch |err| return self.failWith(err);
        self.render() catch |err| {
            self.rememberFailure(err);
        };
    }

    fn pushThematicRule(raw: *anyopaque) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        self.lock();
        defer self.unlock();
        try self.checkPendingError();
        self.activity_row = .hidden;
        _ = self.shell.appendAssistantThematicRule(self.alloc) catch |err| return self.failWith(err);
        self.render() catch |err| return self.failWith(err);
    }

    fn lock(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        waitOutSuspend();
        if (giveback.resumed.swap(false, .acq_rel)) self.restartAfterResume();
    }

    /// After a suspend the shell wrote below fx's rows and the terminal has
    /// its own colors, so fx starts a new live area at the screen's top, as
    /// after an outside prompt, whose next frame sets the theme's colors
    /// again (`tests/tla/theme/TerminalColors.tla` Shows). The new area
    /// starts with the rows the terminal never got whole, so each row of the
    /// reply shows once.
    fn restartAfterResume(self: *Runtime) void {
        if (self.finished or !self.terminal_prepared) return;
        if (giveback.stopForecast()) |reason| job_stop.trace("ask", reason);
        // The suspend gave the terminal its own colors back, wherever the
        // live area is (`tests/tla/theme/TerminalColors.tla` ForgetOnSuspend).
        if (self.shell.shadow_vt) |shadow| {
            shadow.default_foreground = null;
            shadow.default_background = null;
        }
        self.publishColors(false);
        // A request prompt's end finds the cursor and starts the area anyway;
        // after a Ctrl+C nothing asks the terminal.
        if (self.live_place != .known) return;
        const layout = self.shell.layout;
        // Read before the owed bytes go: they say which rows the terminal lacks.
        const lacked = self.shell.lackedRows(self.alloc, &self.metrics) catch |err| blk: {
            debug_trace.logf("ask", "rows the terminal lacks not found err={s}: the new area starts empty", .{@errorName(err)});
            break :blk transcript_runtime.TranscriptRuntime.LackedRows{ .bytes = &.{}, .first_row = 0 };
        };
        var seed = lacked.bytes;
        defer if (seed.len > 0) self.alloc.free(seed);
        // The rest of what the old area owed points at rows the shell has
        // written over since; the new area writes those rows again.
        const cut_open = self.shell.terminal_owed.dropAll("resume");
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        debug_trace.logf("ask", "presentation restarts at the screen's top after a suspend cursor={d},{d} first_row_lacked={d} bytes={d}", .{ cursor.row, cursor.col, lacked.first_row, seed.len });
        self.restartAtTop(layout, cursor, .{}, cut_open) catch |err| return self.rememberFailure(err);
        if (seed.len == 0) return;
        _ = self.shell.appendRawBytesEntryClassifiedAt(self.alloc, seed, .unknown_raw, io_mod.milliTimestamp()) catch |err| return self.rememberFailure(err);
        seed = &.{};
        self.shell.render_requests.request(.transcript);
    }

    /// The default text color and background the shadow says the terminal
    /// holds.
    fn heldColors(self: *const Runtime) HeldColors {
        const shadow = self.shell.shadow_vt orelse return .{};
        return .{ .foreground = shadow.default_foreground, .background = shadow.default_background };
    }

    /// Records for the signal paths what the terminal may hold: what the
    /// shadow says, and with `writing` the theme's colors too, since a frame
    /// that goes out now can set them before the shadow knows.
    fn publishColors(self: *const Runtime, writing: bool) void {
        if (self.shell.stdout_file.handle != std.posix.STDOUT_FILENO) return;
        const shadow = self.shell.shadow_vt orelse return;
        var held = giveback.bits(shadow.default_foreground != null, shadow.default_background != null);
        if (writing) held |= giveback.bits(
            render_engine.terminal_diff.themeForeground() != null,
            render_engine.terminal_diff.themeBackground() != null,
        );
        giveback.colors.store(held, .release);
    }

    fn unlock(self: *Runtime) void {
        self.mutex.unlock(io_mod.getIo());
    }

    /// Counts the caller as a taker and stops the room task, then holds the
    /// lock, so the caller alone writes to the terminal and waits for it; no
    /// task starts until `releaseTerminal`. A Ctrl+Z that stopped fx ask
    /// meanwhile restarts the area only once the task is stopped.
    fn takeOverTerminal(self: *Runtime) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.takers += 1;
        self.stopRoomTask();
        waitOutSuspend();
        if (giveback.resumed.swap(false, .acq_rel)) self.restartAfterResume();
    }

    /// Uncounts the caller and releases the lock `takeOverTerminal` took.
    fn releaseTerminal(self: *Runtime) void {
        self.takers -= 1;
        self.unlock();
    }

    /// Releases the lock `takeOverTerminal` took and keeps the caller
    /// counted: after `finish` nothing waits for the terminal.
    fn releaseTerminalKeepingTasksOff(self: *Runtime) void {
        self.unlock();
    }

    /// Starts the task that sends what waits for a busy terminal, unless one
    /// runs, a taker is counted, or a Ctrl+C came. Under the lock. A task
    /// that decided to end is retired, not awaited here, so a start never
    /// waits on a task.
    fn startRoomWait(self: *Runtime) void {
        if (self.takers > 0 or self.finished) return;
        if (giveback.stop_waiting.load(.acquire)) return;
        if (comptime builtin.single_threaded) return;
        if (self.wake_pipe[0] < 0) return;
        switch (self.room) {
            // It sees the new bytes on its next step.
            .running => return,
            // Only a counted taker stops a task.
            .stopping => unreachable,
            .exiting => self.retireRoomTask(),
            .stopped => {},
        }
        self.room_task = std.Io.concurrent(io_mod.getIo(), roomWait, .{self}) catch |err| {
            debug_trace.logf("ask", "room wait not started err={s}: what waits goes out with the next push", .{@errorName(err)});
            return;
        };
        self.room = .running;
        debug_trace.logf("ask", "room wait started owed={d}", .{self.shell.terminal_owed.totalOwed()});
    }

    /// Moves a task that decided to end to the retired slot, after awaiting
    /// the one already there. Under the lock: a retired task never takes it
    /// again, so the await only waits for it to return.
    fn retireRoomTask(self: *Runtime) void {
        self.awaitRetiredRoomTask();
        self.room_retired = self.room_task;
        self.room_task = null;
        self.room = .stopped;
    }

    fn awaitRetiredRoomTask(self: *Runtime) void {
        if (self.room_retired) |*task| task.await(io_mod.getIo());
        self.room_retired = null;
    }

    /// Ends the room task, if one runs, and awaits it and a retired one, for
    /// a taker that is counted, so no task starts meanwhile. Called and
    /// returns with the lock held. A running task is marked stopping and
    /// awaited with the lock released, since it takes the lock to see the
    /// mark; only the taker that marked it awaits it. Another taker waits on
    /// `room_stopped` until it is stopped. A Ctrl+C needs no exit here: the
    /// task ends on its next step after the wake, so the wait ends too.
    fn stopRoomTask(self: *Runtime) void {
        while (true) {
            self.awaitRetiredRoomTask();
            switch (self.room) {
                .stopped => return,
                .exiting => {
                    enterRoomStopForTest();
                    defer leaveRoomStopForTest();
                    if (self.room_task) |*task| task.await(io_mod.getIo());
                    self.room_task = null;
                    self.room = .stopped;
                },
                .running => {
                    self.room = .stopping;
                    self.mutex.unlock(io_mod.getIo());
                    self.stopRoomWait();
                    self.mutex.lockUncancelable(io_mod.getIo());
                    self.room_task = null;
                    self.room = .stopped;
                    self.room_stopped.broadcast(io_mod.getIo());
                },
                .stopping => self.room_stopped.waitUncancelable(io_mod.getIo(), &self.mutex),
            }
        }
    }

    /// Wakes the stopping task and awaits it, without the lock. Only the
    /// taker that marked it stopping calls this; while it is stopping, no
    /// other code touches `room_task`.
    fn stopRoomWait(self: *Runtime) void {
        const task = if (self.room_task) |*task| task else return;
        enterRoomStopForTest();
        defer leaveRoomStopForTest();
        self.wake();
        task.await(io_mod.getIo());
        self.drainWakePipe();
    }

    /// The task: each time the terminal has room, it sends what fx ask owes
    /// it and draws the frame that waited, under the lock, as the TUI's loop
    /// does after its poll. It ends once nothing waits for the terminal, a
    /// taker stops it, or a Ctrl+C came, and it marks its end under the lock
    /// before its last unlock (`RoomOwner.tla` NoLostStart).
    fn roomWait(self: *Runtime) void {
        defer runTestHook(test_at_room_exit, self);
        while (true) {
            self.lock();
            const watch = self.roomWaitStep();
            if (watch == null and self.room == .running) self.room = .exiting;
            self.unlock();
            const output = watch orelse return;
            switch (transcript_io.waitForRoom(output, self.wake_pipe[0])) {
                .room => {},
                // The next step sees a stop or a Ctrl+C before it sends.
                .woken => {
                    self.drainWakePipe();
                    runTestHook(test_at_room_woken, self);
                },
                .hung_up => {
                    self.lock();
                    self.rememberFailure(error.TerminalHungUp);
                    if (self.room == .running) self.room = .exiting;
                    self.unlock();
                    debug_trace.logf("ask", "room wait ended: the terminal hung up", .{});
                    return;
                },
            }
        }
    }

    /// Sends what waited and returns the terminal to watch for room, or null
    /// once nothing waits for it, a taker stops the task, or a Ctrl+C came,
    /// after which nothing more goes out (RULES P2). Under the lock.
    fn roomWaitStep(self: *Runtime) ?std.posix.fd_t {
        if (self.room == .stopping) return null;
        if (giveback.stop_waiting.load(.acquire)) {
            debug_trace.logf("ask", "room wait ended by a cancel owed={d}", .{self.shell.terminal_owed.totalOwed()});
            return null;
        }
        if (self.pending_error != null or self.finished) return null;
        self.sendWhatWaited() catch |err| {
            self.rememberFailure(err);
            return null;
        };
        return self.shell.owedOutputHandle();
    }

    /// Draws the frame that waited, which sends what the terminal is owed
    /// first, or sends only that when no frame waits.
    fn sendWhatWaited(self: *Runtime) !void {
        if (self.shell.render_requests.hasPending()) return self.render();
        try self.shell.drainOwedBytes(&self.metrics);
    }

    /// Sends what waits for a busy terminal and waits until it took every
    /// byte, for `finish` and an outside prompt, which need the whole screen
    /// first. A slow terminal makes it wait. A Ctrl+C ends the wait at once
    /// and leaves the rest unsent (`stopWaitingForTerminal`, RULES P2), and a
    /// hang-up ends it with `error.TerminalHungUp`. Under the lock, with no
    /// task (`takeOverTerminal`).
    fn waitForTerminal(self: *Runtime) !void {
        try self.sendWhatWaited();
        var traced = false;
        while (true) {
            if (giveback.stop_waiting.load(.acquire)) {
                if (self.shell.owedOutputHandle() != null) {
                    debug_trace.logf("ask", "wait for the terminal ended by a cancel owed={d}", .{self.shell.terminal_owed.totalOwed()});
                }
                return;
            }
            const output = self.shell.owedOutputHandle() orelse {
                const catchup_pending = switch (self.shell.transcript_commit_state) {
                    .stable => |anchor| anchor.history_catchup_pending,
                    .recovering => |receipt| receipt.history_catchup_pending,
                    .invalid => false,
                };
                if (catchup_pending and self.live_place == .known and self.shell.render_requests.hasPending()) {
                    const before_history = self.shell.transcriptCommitDiagnostic().history_visual_offset;
                    try self.render();
                    if (self.shell.owedOutputHandle() == null and
                        self.shell.transcriptCommitDiagnostic().history_visual_offset == before_history)
                    {
                        return;
                    }
                    continue;
                }
                return;
            };
            if (!traced) {
                debug_trace.logf("ask", "waiting for the terminal owed={d}", .{self.shell.terminal_owed.totalOwed()});
                traced = true;
            }
            switch (transcript_io.waitForRoom(output, self.wake_pipe[0])) {
                .room => {},
                // The loop's top sees a Ctrl+C before anything more goes out.
                .woken => {
                    self.drainWakePipe();
                    runTestHook(test_at_wait_woken, self);
                    continue;
                },
                .hung_up => return error.TerminalHungUp,
            }
            // A Ctrl+Z stopped fx ask while it waited: the shell wrote below
            // the old area, so a new area starts at the screen's top, as at
            // the next lock, with the rows the old one still owed.
            waitOutSuspend();
            if (giveback.resumed.swap(false, .acq_rel)) self.restartAfterResume();
            try self.sendWhatWaited();
        }
    }

    fn wake(self: *Runtime) void {
        if (self.wake_pipe[1] < 0) return;
        const byte = [1]u8{0};
        _ = std.c.write(self.wake_pipe[1], &byte, 1);
    }

    fn drainWakePipe(self: *Runtime) void {
        if (self.wake_pipe[0] < 0) return;
        var buf: [64]u8 = undefined;
        while (std.c.read(self.wake_pipe[0], &buf, buf.len) > 0) {}
    }

    fn checkPendingError(self: *Runtime) !void {
        if (self.pending_error) |err| return err;
    }

    fn rememberFailure(self: *Runtime, err: anyerror) void {
        if (self.pending_error == null) self.pending_error = err;
    }

    /// Records `err` as the pending failure and returns it unchanged.
    fn failWith(self: *Runtime, err: anytype) @TypeOf(err) {
        self.rememberFailure(err);
        return err;
    }

    /// Draws rows that are still pending.
    fn renderPending(self: *Runtime) !void {
        if (!self.shell.render_requests.hasPending()) return;
        try self.render();
    }
    fn render(self: *Runtime) !void {
        if (!self.shell.render_requests.hasPending()) self.shell.render_requests.request(.transcript);
        // The request stays pending for the draw at the prompt's end, or for
        // `finish` to drop after a Ctrl+C.
        if (self.live_place != .known) return;
        // The TUI's rule (`transcript_io.frameMayGoOut`): owed bytes first,
        // and no new frame while a busy terminal holds the last one back,
        // or takes no byte at all (`transcript_io.terminalHasRoom`). The
        // request stays, and the task sends it once the terminal takes
        // bytes again.
        if (!try self.shell.frameMayGoOut(&self.metrics) or !self.shell.terminalHasRoom()) {
            self.startRoomWait();
            return;
        }
        // The terminal took every byte of the last frame, so it shows it whole
        // at whatever size it has now.
        if (self.resizedLayout()) |layout| {
            try self.splitAtNewSize(layout);
            if (!try self.shell.frameMayGoOut(&self.metrics)) {
                self.startRoomWait();
                return;
            }
        }
        var attempt = (try self.shell.render_requests.beginAttempt()) orelse return;
        defer attempt.deinit();

        var source = try self.shell.prepareTranscriptSource(self.alloc, null);
        defer source.deinit(self.alloc);
        // A presentation restarted below a prompt can hold only rows that paint
        // nothing, such as a marker entry, until a push adds visible rows. Keep the
        // request pending for that push instead of asking the renderer for a paint.
        if (source.preview.natural_visual_rows == 0) {
            attempt.restore();
            return;
        }
        var prepared: ?transcript_painter.PreparedTranscriptSurfacePaint = null;
        defer if (prepared) |*paint| paint.deinit(self.alloc);
        var resolved_target: ?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget = null;
        var invalidations = attempt.snapshot.invalidations;
        self.shell.normalizeFrameInvalidations(&invalidations);

        const activity_state: render_engine.frame_layout.ActivityState = if (self.activity_row != .hidden)
            .{ .thinking = .{
                .gap_above_activity = self.shell.transientAssistantGapRows(),
            } }
        else
            .none;

        var solve_context = SolveContext{
            .runtime = self,
            .source = &source,
            .prepared = &prepared,
            .resolved_target = &resolved_target,
            .invalidations = invalidations,
        };
        const fixed = try render_engine.frame_fixed_point.solve(
            SolveContext,
            &solve_context,
            .{
                .terminal = self.shell.layout,
                .owned_top = self.shell.owned_top_row,
                .footer = .{ .natural_rows = 0, .min_rows = 0, .max_rows = 0 },
                .transcript = source.preview,
                .activity = activity_state,
                .prior = self.shell.committed_frame_layout,
            },
            SolveContext.prepareCandidate,
            SolveContext.resolveCandidate,
        );
        const paint = if (prepared) |*value| value else return error.MissingTranscriptPaint;
        const target = resolved_target orelse return error.MissingResolvedTranscriptTarget;

        const activity_placement: render_engine.activity_overlay.ActivityPlacement = if (self.activity_row != .hidden)
            if (fixed.layout.activity_row) |row|
                .{ .transient_row = .{
                    .row = row,
                    .row_count = @max(fixed.layout.activity_rows, 1),
                    .gap_above_rows = activity_state.thinking.gap_above_activity,
                } }
            else
                .none
        else
            .none;

        const resting = self.restingPlace(paint, target, activity_placement);
        var plan = fixed.layout.toPaintPlan(.{
            .footer_rows = zeroFooterRows(self.shell.layout.rows),
            .viewport = target.selection(),
            .activity = activity_placement,
            .invalidation = invalidations,
            .synchronized_update = self.shell.sync_updates_enabled,
            .cursor_target = .{ .row = resting.at.row, .col = resting.at.col, .visible = false },
            .preserve_scrollback = !self.shell.pending_scroll_compact,
            .reset_terminal = false,
        });
        var transition = try self.shell.sealTranscriptTransition(
            self.alloc,
            &source,
            paint,
            &plan,
            target,
        );
        defer transition.deinit(self.alloc);
        var paint_context = PaintContext{ .runtime = self, .prepared = paint };
        const transcript_body: render_engine.frame_builder.TranscriptBodyDisposition = switch (transition.body_disposition) {
            .paint => .paint,
            .retain_committed => |retained| .{ .retain = retained },
        };
        self.publishColors(true);
        defer self.publishColors(false);
        const result = try render_engine.frame_builder.buildAndFlushFrame(
            self.alloc,
            &self.shell,
            &self.metrics,
            .{
                .plan = plan,
                .transcript_body = transcript_body,
                .scroll_plan = fixed.scroll_plan,
                .document_append = transition.document_append,
                .proven_clear_floor = transition.clear_floor,
                .body_painter = .{ .ctx = &paint_context, .paint = PaintContext.paint },
                .activity_painter = if (activity_placement != .none)
                    .{ .ctx = &paint_context, .paint = PaintContext.paintActivity }
                else
                    null,
            },
        );

        self.shell.consumeFrameScrollCommit(self.alloc, fixed.scroll_plan, result, &transition);
        if (!result.is_committed()) {
            attempt.restore();
            // A terminal that would block takes the frame later: it stays
            // pending, as the TUI's does. Any other write error ends fx ask.
            if (self.shell.owedOutputHandle() != null) {
                self.startRoomWait();
                return;
            }
            return error.FrameCommitFailed;
        }
        self.shell.has_committed_frame = true;
        self.shell.terminal_reset_pending = false;
        self.shell.transcript_band_dirty = false;
        attempt.commit(0, render_request.animation_interval_ms, false);
        self.split = resting.split;
        self.noteEnd(resting.end, resting.at);
        // A frame that went out only in part commits with its tail owed;
        // the task sends the tail once the terminal takes bytes again.
        if (self.shell.owedOutputHandle() != null) self.startRoomWait();
    }

    /// The window's size when it is not the one the live area draws at. Only
    /// fx ask's own terminal resizes; a size fx cannot read leaves the area
    /// as it is.
    fn resizedLayout(self: *const Runtime) ?types.Layout {
        const raw = ui_terminal.queryLayout(self.shell.stdout_file.handle, 0) catch return null;
        const layout = zeroFooterLayout(raw);
        if (layout.rows == self.shell.layout.rows and layout.cols == self.shell.layout.cols) return null;
        return layout;
    }

    /// Splits the live area at its last finished row after a resize, which
    /// moved the rows the terminal holds. Those rows stay as the terminal
    /// moved them, and fx ask never draws them again. It erases what is
    /// below them, from the cursor that rests there (`CursorRest`), never the
    /// screen or its scrollback, and goes on at the new size with the
    /// transcript that is not finished. Called once the terminal took the
    /// last frame (`tests/e2e/ask-presentation.test.ts` "a resize while the
    /// stopped terminal owes a cut frame keeps every row once and in order").
    fn splitAtNewSize(self: *Runtime, layout: types.Layout) !void {
        var buf: ["\x1b[0m\r\x1b[65535A\x1b[0J".len]u8 = undefined;
        const erase: []const u8 = switch (self.split.rest) {
            .nothing_drawn => "",
            .first_unfinished_row => blk: {
                // A narrower window can wrap the cells before the cursor onto earlier rows.
                const wrapped = (self.shell.shadow_vt.?.cursor_col - 1) / layout.cols;
                if (wrapped == 0) break :blk "\x1b[0m\r\x1b[0J";
                break :blk try std.mem.print(&buf, "\x1b[0m\r\x1b[{d}A\x1b[0J", .{wrapped});
            },
            .last_finished_row => "\x1b[0m\r\n\x1b[0J",
        };
        try self.writeTerminalBytes(erase);
        // The new area starts on the bottom row, below every row the erase
        // leaves, so it never asks the terminal where the cursor went: a
        // question would make the draw wait for an answer (RULES H3) and read
        // input outside the paste guard. When the
        // answer does not fill the window, blank rows stay above the area.
        const start = shell_runtime.CursorPosition{ .row = layout.rows, .col = 1 };
        debug_trace.logf("ask", "split at a resize rest={s} kept_entry={d} kept_offset={d} layout={d}x{d}->{d}x{d}", .{
            @tagName(self.split.rest), self.split.kept.entry_id, self.split.kept.text_offset,
            self.shell.layout.cols,    self.shell.layout.rows,   layout.cols,
            layout.rows,
        });
        var next = try initBare(self.alloc, self.no_color, self.shell.stdout_file, layout, start, self.shell.sync_updates_enabled, self.shell.collapse_tool_calls, self.heldColors(), &self.shell.terminal_owed);
        errdefer next.shell.deinit(self.alloc);
        try next.shell.takeTranscriptFrom(self.alloc, &self.shell, self.split.kept);
        self.shell.deinit(self.alloc);
        self.shell = next.shell;
        self.metrics = next.metrics;
        self.split = .{};
        self.end = null;
        self.publishEnd();
        self.shell.render_requests.request(.transcript);
    }

    /// Where this frame leaves the hidden cursor, and what a resize keeps:
    /// the first row that can still change is a call that has not ended, the
    /// answer's open line, or the activity row, in that order.
    fn restingPlace(
        self: *const Runtime,
        paint: *const transcript_painter.PreparedTranscriptSurfacePaint,
        target: transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
        activity: render_engine.activity_overlay.ActivityPlacement,
    ) Resting {
        const end: Cell = .{ .row = target.cursorRow(), .col = target.cursorCol() };
        const top = @max(self.shell.owned_top_row, 1);
        if (self.shell.firstRunningToolEntryId()) |id| {
            // The first entry on screen from that call on: a row the screen
            // no longer shows stays in the scrollback, so it is not drawn
            // again.
            const rows = if (paint.row_provenance.items.len > 0) paint.row_provenance.items else self.shell.committedRowProvenance();
            for (rows) |item| switch (item.source) {
                .entry => |entry| if (entry.entry_id >= id) return .{
                    .at = .{ .row = @max(item.row, top), .col = 1 },
                    .split = .{ .rest = .first_unfinished_row, .kept = .{ .entry_id = entry.entry_id } },
                    .end = end,
                },
                else => {},
            };
        }
        if (self.openLine()) |kept| {
            const visual = paint.sourceVisualRows();
            const open_rows: u16 = if (visual.len > 0) @max(visual[visual.len - 1], 1) else 1;
            return .{
                // A full terminal can refuse the cursor move at Ctrl+Z. Leave the
                // shell after the text when the end is already on the split row.
                .at = if (open_rows == 1) end else .{ .row = @max(end.row +| 1 -| open_rows, top), .col = 1 },
                .split = .{ .rest = .first_unfinished_row, .kept = kept },
                .end = end,
            };
        }
        const finished = self.finishedTranscript();
        if (activity.reservedTopRow()) |row| return .{
            .at = .{ .row = @max(row, top), .col = 1 },
            .split = .{ .rest = .first_unfinished_row, .kept = finished },
            .end = end,
        };
        return .{
            .at = end,
            .split = .{ .rest = .last_finished_row, .kept = finished },
            .end = end,
        };
    }

    /// Where the answer's open line starts, when its last line has not
    /// ended: in the last assistant entry, after its last line break, or in
    /// the assistant tail.
    fn openLine(self: *const Runtime) ?transcript_runtime.KeptTranscript {
        const tail_open = self.shell.assistant_tail.items.len > 0;
        const last = self.lastAssistantText();
        if (last) |assistant| {
            const cut = if (std.mem.findScalarLast(u8, assistant.text, '\n')) |at| at + 1 else 0;
            if (cut < assistant.text.len or tail_open) return .{ .entry_id = assistant.id, .text_offset = cut };
            return null;
        }
        if (tail_open) return .{ .entry_id = self.shell.notebook.next_entry_id };
        return null;
    }

    /// The transcript after everything this frame shows: text that comes
    /// later into the last assistant entry, and every later entry.
    fn finishedTranscript(self: *const Runtime) transcript_runtime.KeptTranscript {
        if (self.lastAssistantText()) |assistant| return .{ .entry_id = assistant.id, .text_offset = assistant.text.len };
        return .{ .entry_id = self.shell.notebook.next_entry_id };
    }

    /// The text of the last entry, when it is an assistant entry, which
    /// streamed text still extends.
    fn lastAssistantText(self: *const Runtime) ?struct { id: u32, text: []const u8 } {
        const count = self.shell.notebook.entries.items.len;
        if (count == 0) return null;
        return switch (self.shell.notebook.entries.items[count - 1]) {
            .assistant_turn => |turn| .{ .id = turn.id, .text = turn.segments.text.items },
            else => null,
        };
    }

    /// Records where the last frame ends while the cursor rests elsewhere,
    /// for a prompt, the end, and a signal's give-back.
    fn noteEnd(self: *Runtime, end: Cell, at: Cell) void {
        const elsewhere = end.row != at.row or end.col != at.col;
        self.end = if (elsewhere) end else null;
        self.publishEnd();
    }

    /// Publishes `end` for the signal give-back, as `publishColors` does
    /// the colors: only for fx ask's own terminal.
    fn publishEnd(self: *const Runtime) void {
        if (self.shell.stdout_file.handle != std.posix.STDOUT_FILENO) return;
        giveback.end_cell.store(if (self.end) |cell| @as(u32, cell.row) << 16 | cell.col else 0, .release);
    }

    /// Moves the cursor where the last frame ends, before something else
    /// writes below the live area: a prompt, or the give-back at the end.
    fn moveCursorToEnd(self: *Runtime) !void {
        const end = self.end orelse return;
        self.end = null;
        self.publishEnd();
        var move: [cursor_move_max_bytes]u8 = undefined;
        try self.writeTerminalBytes(cursorMove(&move, end));
    }

    /// Moves the cursor where the last frame ends and shows it, for a prompt.
    fn showCursorAtEnd(self: *Runtime) !void {
        try self.moveCursorToEnd();
        try self.writeTerminalBytes(show_cursor_sequence);
    }

    /// Writes a control sequence through the one tty writer: after what a
    /// busy terminal is still owed, and what it does not take now stays owed
    /// and goes out whole (`TranscriptRuntime.writeTerminalBytes`).
    fn writeTerminalBytes(self: *Runtime, bytes: []const u8) !void {
        self.shell.writeTerminalBytes(&self.metrics, bytes) catch |err| {
            if (terminal_hangup.terminalGone(self.shell.stdout_file.handle, err)) return error.TerminalHungUp;
            return err;
        };
        if (self.shell.shadow_vt) |shadow| try shadow.feed(bytes);
        self.publishColors(false);
        if (self.shell.owedOutputHandle() != null) self.startRoomWait();
    }

    fn restoreTerminal(self: *Runtime) !void {
        if (!self.terminal_prepared) return;
        try self.moveCursorToEnd();
        self.terminal_prepared = false;
        // A theme's default text color and background go back to the
        // terminal's own; the shadow records what the frames gave it.
        if (self.shell.shadow_vt) |shadow| {
            try self.writeTerminalBytes(ui_terminal.themeColorsResetSequence(shadow.default_foreground != null, shadow.default_background != null));
        }
        try self.writeTerminalBytes(restore_terminal_sequence);
        if (self.shell.stdout_file.handle == std.posix.STDOUT_FILENO) {
            giveback.prepared.store(false, .release);
            // Paste mode still on keeps the suspend handler until it ends.
            if (giveback.paste_mode_fd.load(.acquire) < 0) giveback.uninstallSuspend();
        }
    }

    /// Called before a prompt writes below the presentation. Pending rows are
    /// drawn first, so the screen is complete. Autowrap is on while the prompt
    /// prints, so a long prompt line wraps instead of overwriting its last column.
    /// On success the lock stays held until `endOutsidePrompt`, so no other
    /// thread can write while the prompt owns the screen.
    pub fn beginOutsidePrompt(self: *Runtime) !void {
        self.takeOverTerminal();
        errdefer self.releaseTerminal();
        try self.checkPendingError();
        // `fx ask` lets one prompt at a time own the rows below (`cli_prompt_mutex`).
        if (self.live_place == .below_request_prompt) debug_trace.logf("ask", "an outside prompt began while a request prompt was open; the rows pushed since it began are dropped at its end", .{});
        if (self.finished or !self.terminal_prepared) return;
        if (self.activity_row != .hidden) {
            self.activity_row = .hidden;
            self.render() catch |err| return self.failWith(err);
        } else {
            self.renderPending() catch |err| return self.failWith(err);
        }
        // The prompt writes below what the screen shows, so a busy terminal
        // takes all of it first.
        self.showCursorAtEnd() catch |err| return self.failWith(err);
        self.waitForTerminal() catch |err| return self.failWith(err);
        // The prompt reads the terminal and echoes what it reads, so the
        // probe's late answers go first.
        settleLateAnswers("outside_prompt");
        // The presentation's last row can end mid-line, so the prompt starts on a fresh row.
        if (self.shell.shadow_vt.?.cursor_col > 1) self.writeTerminalBytes("\r\n") catch |err| return self.failWith(err);
        self.writeTerminalBytes(outside_prompt_terminal_sequence) catch |err| return self.failWith(err);
        // The prompt prints right after them, so a busy terminal takes the
        // fresh row and autowrap first.
        self.waitForTerminal() catch |err| return self.failWith(err);
    }

    /// Called after a prompt has read its answers. The rows the prompt wrote
    /// stay as they are: the presentation starts a new live area at the
    /// screen's top once they went to the scrollback (`restartAtTop`), so it
    /// never paints over them; after a Ctrl+C what is pushed stays pending.
    /// Releases the lock that `beginOutsidePrompt` took.
    pub fn endOutsidePrompt(self: *Runtime) void {
        defer self.releaseTerminal();
        if (self.finished or !self.terminal_prepared) return;
        if (giveback.stop_waiting.load(.acquire)) {
            self.live_place = .unknown_after_cancel;
            return;
        }
        // The presentation never saw the rows the prompt wrote or the echoed answer,
        // so the cursor comes from the terminal. The layout is the one the presentation
        // last drew with: a resize during the prompt is applied at the next draw.
        const layout = self.shell.layout;
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        debug_trace.logf("ask", "presentation restarts at the screen's top after an outside prompt cursor={d},{d} layout={d}x{d}", .{ cursor.row, cursor.col, layout.rows, layout.cols });
        // The terminal keeps the text color and background the old area gave
        // it, so the new area gives them back at fx ask's end and on a signal.
        self.restartAtTop(layout, cursor, self.heldColors(), false) catch |err| self.rememberFailure(err);
    }

    /// Called before the prompt of a command's request, which another thread
    /// than the run's asks, writes below the presentation. As with
    /// `beginOutsidePrompt`, pending rows are drawn first and autowrap is on
    /// while the prompt prints, and a busy terminal takes the whole screen
    /// first. The terminal is not kept: the run goes on while the person
    /// reads the prompt, so its end can end the prompt
    /// (`mcp_call_bridge.agentEnded`). Its pushes go to a new live area,
    /// drawn below the prompt once `endRequestPrompt` finds the cursor.
    pub fn beginRequestPrompt(self: *Runtime) !void {
        self.takeOverTerminal();
        defer self.releaseTerminal();
        try self.checkPendingError();
        if (self.finished or !self.terminal_prepared or self.live_place != .known) return;
        if (self.activity_row != .hidden) {
            self.activity_row = .hidden;
            self.render() catch |err| return self.failWith(err);
        } else {
            self.renderPending() catch |err| return self.failWith(err);
        }
        // As for an outside prompt: the prompt writes below what the screen
        // shows, and reads and echoes the terminal, so a busy terminal takes
        // the screen first and the probe's late answers are read before.
        self.showCursorAtEnd() catch |err| return self.failWith(err);
        self.waitForTerminal() catch |err| return self.failWith(err);
        settleLateAnswers("request_prompt");
        if (self.shell.shadow_vt.?.cursor_col > 1) self.writeTerminalBytes("\r\n") catch |err| return self.failWith(err);
        const layout = self.shell.layout;
        const cursor: shell_runtime.CursorPosition = .{ .row = self.shell.shadow_vt.?.cursor_row, .col = 1 };
        self.restartBelow(layout, cursor, self.heldColors()) catch |err| return self.failWith(err);
        // After the new area's own prepare, which turns autowrap off.
        self.writeTerminalBytes(outside_prompt_terminal_sequence) catch |err| return self.failWith(err);
        // The prompt prints right after them, so a busy terminal takes the
        // fresh row and autowrap first, as for an outside prompt.
        self.waitForTerminal() catch |err| return self.failWith(err);
        self.live_place = .below_request_prompt;
    }

    /// Called after a command's request prompt has read its answer or was
    /// cancelled. The live area that the pushes since `beginRequestPrompt`
    /// went to starts at the screen's top once the rows down to the cursor,
    /// which comes from the terminal, went to the scrollback, and is drawn;
    /// after a Ctrl+C it stays pending.
    pub fn endRequestPrompt(self: *Runtime) void {
        self.takeOverTerminal();
        defer self.releaseTerminal();
        if (self.live_place != .below_request_prompt) return;
        if (giveback.stop_waiting.load(.acquire)) {
            self.live_place = .unknown_after_cancel;
            return;
        }
        self.live_place = .known;
        if (self.finished or !self.terminal_prepared) return;
        const layout = self.shell.layout;
        var terminal = shell_runtime.TerminalState{};
        const cursor = probeTerminal(&terminal, layout, self.no_color, .after_outside_prompt, null);
        debug_trace.logf("ask", "presentation starts at the screen's top after a request prompt cursor={d},{d} layout={d}x{d}", .{ cursor.row, cursor.col, layout.rows, layout.cols });
        const top = self.scrollCursorRowToTop(layout, cursor, false) catch |err| return self.rememberFailure(err);
        self.anchorAt(layout, top) catch |err| return self.rememberFailure(err);
        self.shell.startEmptyCommittedView(self.alloc, &self.metrics, top.row) catch |err| return self.rememberFailure(err);
        self.renderPending() catch |err| self.rememberFailure(err);
    }

    /// Scrolls the screen up until the cursor's row is row 1, so what the
    /// terminal shows above the cursor goes to its scrollback and nothing is
    /// erased, then clears the rows from there down, which hold nothing
    /// written since fx stopped or the prompt read its line. A row the cursor
    /// stands inside goes up too. With `cut_open`, CAN first ends a sequence
    /// that dropped owed bytes would have ended. Returns the cursor, at row 1.
    /// A live area that starts there writes its rows top down, and the rows
    /// it holds above its screen in order.
    fn scrollCursorRowToTop(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition, cut_open: bool) !shell_runtime.CursorPosition {
        const start = shell_runtime.normalizeStartCursor(layout, cursor);
        const scrolls: usize = start.row - 1 + @intFromBool(start.col > 1);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.alloc);
        if (cut_open) try bytes.append(self.alloc, cancel_sequence);
        try bytes.print(self.alloc, "\x1b[{d};1H", .{layout.rows});
        try bytes.appendNTimes(self.alloc, '\n', scrolls);
        try bytes.appendSlice(self.alloc, "\x1b[1;1H\x1b[J");
        try self.writeTerminalBytes(bytes.items);
        return .{ .row = 1, .col = 1 };
    }

    /// Replaces the live area with an empty one at the screen's top
    /// (`scrollCursorRowToTop`), on a terminal that holds `held`.
    fn restartAtTop(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition, held: HeldColors, cut_open: bool) !void {
        try self.restartBelow(layout, .{ .row = 1, .col = 1 }, held);
        _ = try self.scrollCursorRowToTop(layout, cursor, cut_open);
        try self.shell.startEmptyCommittedView(self.alloc, &self.metrics, 1);
    }

    /// Moves a live area that has drawn nothing yet to `cursor`.
    fn anchorAt(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition) !void {
        const start = shell_runtime.normalizeStartCursor(layout, cursor);
        self.shell.shadow_vt.?.cursor_row = start.row;
        self.shell.shadow_vt.?.cursor_col = start.col;
        self.shell.cursor_row = start.row;
        self.shell.cursor_col = start.col;
        try self.writeTerminalBytes(prepare_terminal_sequence);
        try self.shell.initViewport(&self.metrics, start.row);
    }

    /// Replaces the finished live area with an empty one at `cursor`, on a
    /// terminal that holds `held`. The old transcript is dropped, not
    /// repainted: its rows are already on screen above. Only the live area
    /// changes. The lock, the pending error and the shared flags stay as they
    /// are, so the caller's lock still covers the new area.
    fn restartBelow(self: *Runtime, layout: types.Layout, cursor: shell_runtime.CursorPosition, held: HeldColors) !void {
        const next = try initBare(self.alloc, self.no_color, self.shell.stdout_file, layout, cursor, self.shell.sync_updates_enabled, self.shell.collapse_tool_calls, held, null);
        self.shell.deinit(self.alloc);
        self.shell = next.shell;
        self.metrics = next.metrics;
        self.restarted_below_prompt = true;
        self.split = .{};
        self.end = null;
        self.publishEnd();
    }
};

const SolveContext = struct {
    runtime: *Runtime,
    source: *transcript_runtime.TranscriptPreparationSource,
    prepared: *?transcript_painter.PreparedTranscriptSurfacePaint,
    resolved_target: *?transcript_runtime.TranscriptRuntime.ResolvedTranscriptTarget,
    invalidations: render_engine.paint_plan.FrameInvalidationSet,
    scroll_facts: ?transcript_runtime.TranscriptScrollFacts = null,

    fn prepareCandidate(
        self: *SolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
    ) !render_engine.frame_fixed_point.CandidatePreparation {
        if (self.prepared.*) |*paint| {
            paint.deinit(self.runtime.alloc);
            self.prepared.* = null;
        }
        self.resolved_target.* = null;
        self.scroll_facts = null;
        if (candidate.transcript_area.isEmpty()) return .{
            .inline_advance_rows = 0,
            .occupied_transcript_rows = 0,
        };
        self.prepared.* = try self.runtime.shell.prepareTranscriptSurfacePaintFromSourceForArea(
            self.runtime.alloc,
            &self.runtime.metrics,
            self.source,
            candidate.transcript_area,
        );
        const paint = &self.prepared.*.?;
        const scroll_facts = try self.runtime.shell.prepareTranscriptScrollFactsForFrame(
            self.runtime.alloc,
            paint,
            false,
            false,
        );
        self.scroll_facts = scroll_facts;
        const occupied_transcript_rows = if (paint.selection.last_visible_row >= candidate.transcript_area.top)
            paint.selection.last_visible_row - candidate.transcript_area.top + 1
        else
            0;
        return .{
            .inline_advance_rows = scroll_facts.planned_rows,
            .occupied_transcript_rows = occupied_transcript_rows,
        };
    }

    fn resolveCandidate(
        self: *SolveContext,
        candidate: render_engine.frame_layout.FrameLayout,
        scroll_plan: render_engine.frame_scroll_plan.FrameScrollPlan,
    ) !render_engine.frame_fixed_point.CandidateResolution {
        if (candidate.transcript_area.isEmpty()) return .{ .occupied_transcript_rows = 0 };
        const paint = if (self.prepared.*) |*value| value else return error.MissingTranscriptPaint;
        const scroll_facts = self.scroll_facts orelse return error.MissingTranscriptScrollFacts;
        const target_layout = render_engine.frame_layout.CommittedLayoutSnapshot.fromLayout(candidate);
        const destructive_invalidation = render_engine.frame_retention.transcriptAreaHasDestructiveInvalidation(
            self.runtime.shell.committed_frame_layout.transcript_area,
            self.invalidations,
        );
        const target = try self.runtime.shell.resolveTranscriptTransitionTargetForFrame(
            self.runtime.alloc,
            self.source,
            paint,
            target_layout,
            scroll_plan,
            scroll_facts,
            destructive_invalidation,
            false,
        );
        self.resolved_target.* = target;
        return .{ .occupied_transcript_rows = target.occupiedTranscriptRows() };
    }
};

const PaintContext = struct {
    runtime: *Runtime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,

    fn paint(raw: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) !void {
        const self: *PaintContext = @ptrCast(@alignCast(raw));
        if (surface.plan.transcript_band.isEmpty()) return;
        _ = try self.runtime.shell.paintPreparedTranscriptIntoSurface(
            self.runtime.alloc,
            surface,
            self.prepared,
        );
        // The paint names the transcript's end; fx ask's cursor rests where
        // its plan says (`CursorRest`).
        surface.cursor_target = surface.plan.cursor_target;
    }

    fn paintActivity(raw: *anyopaque, surface: *render_engine.frame_surface.FrameSurface) !void {
        const self: *PaintContext = @ptrCast(@alignCast(raw));
        if (surface.plan.activity_band.isEmpty()) return;
        var held_buf: [64]u8 = undefined;
        const label = switch (self.runtime.activity_row) {
            .hidden => return,
            .working => activity_status.markedTurnPhaseLabel(.working),
            .thinking => activity_status.markedTurnPhaseLabel(.thinking),
            .held_block => |held| activity_status.formatHeldBlockLabel(&held_buf, held),
        };
        _ = try shimmer_runtime.paintActivityIntoSurface(surface, .{
            .label = label,
            .shimmer_pos = 0,
            .style = .live,
            .thinking_blink = .lit,
        });
    }
};

/// Why the terminal is probed. Startup also sets the theme. A probe after an
/// outside prompt only reads the cursor: the theme is already set, and the
/// prompt must not change it.
const TerminalProbe = enum { startup, after_outside_prompt };

/// The answers the probe gave up on, which fx owns until they come.
/// One record for the process, as stdin is one, read under the
/// presentation's lock or before it exists.
const probe_answers = struct {
    var answers: late_answers.LateAnswers = .{};
};

/// The probe gave up before the terminal answered its cursor query: holds
/// the terminal's own mode with echo and line editing off until the answers
/// come, so the pty echoes none into fx's output. Returns false when the
/// terminal takes no mode; then the caller puts its own mode back.
fn holdForLateAnswers(terminal: *shell_runtime.TerminalState, asked_background: bool) bool {
    // The terminal's own mode does not change while fx ask runs, so the first
    // hold saves it for every later one and for the signal handlers.
    if (!giveback.own_mode_saved.load(.acquire)) {
        giveback.own_mode = terminal.original_termios;
        giveback.quiet_mode = late_answers.quietMode(terminal.original_termios);
        giveback.own_mode_saved.store(true, .release);
    }
    const own = giveback.own_mode;
    const quiet = giveback.quiet_mode;
    // Published first, so a resume from here on takes the quiet mode again.
    giveback.quiet_held.store(true, .release);
    late_answers.holdQuietMode(terminal.stdin_fd, quiet) catch |err| {
        giveback.quiet_held.store(false, .release);
        debug_trace.logf("ask", "late probe answers not held err={s}: the terminal's own mode goes back", .{@errorName(err)});
        return false;
    };
    terminal.raw_enabled = false;
    probe_answers.answers.note(own, asked_background);
    debug_trace.logf("ask", "late probe answers owed background={} cursor=true: echo and line editing stay off until they come", .{asked_background});
    return true;
}

/// Reads the answers the probe gave up on, for at most `late_answers.wait_ms`,
/// and puts the terminal's own mode back, before an outside prompt or a new
/// probe reads the terminal and at fx ask's end. A Ctrl+C skips the read
/// (RULES P2). `at` names the place in the trace.
fn settleLateAnswers(at: []const u8) void {
    if (!probe_answers.answers.owes()) return;
    const before = paste_marks.fx_ask_stdin;
    const result: late_answers.Read = if (giveback.stop_waiting.load(.acquire))
        .{ .outcome = .stopped }
    else
        probe_answers.answers.readMarked(std.posix.STDIN_FILENO, io_mod.milliTimestamp() + late_answers.wait_ms, &giveback.stop_waiting, &paste_marks.fx_ask_stdin);
    late_answers.trace(at, result);
    noteAnswerRead(before);
    // What the bound left unread may be a paste's rest.
    if (result.cut) paste_marks.fx_ask_read_cut.store(true, .release);
    releaseLateAnswers();
}

/// After a read of the terminal's answers through fx ask's tracker, from its
/// state `before`: when the read took any of a paste, the answer it stopped
/// at may be the paste's own text after an end marker of its own, with the
/// paste's next lines still waiting. fx ask's end then reads the line it may
/// have left open to its end, and what waits.
fn noteAnswerRead(before: paste_marks.Tracker) void {
    if (!paste_marks.readTouchedPaste(before, &paste_marks.fx_ask_stdin)) return;
    paste_marks.fx_ask_line_open.store(true, .release);
    debug_trace.logf("ask", "a read of the terminal's answers took part of a paste: fx ask's end reads its line to its end", .{});
}

/// Puts the terminal's own mode back with no read, for a teardown, which
/// waits for no terminal (RULES P2).
fn abandonLateAnswers(at: []const u8) void {
    if (!probe_answers.answers.owes()) return;
    debug_trace.logf("ask", "late probe answers not read at={s}: the terminal's mode goes back, and an answer may still arrive", .{at});
    releaseLateAnswers();
}

fn releaseLateAnswers() void {
    const own = probe_answers.answers.end() orelse return;
    // A close signal or a Ctrl+Z between these two steps, on any thread, puts
    // the own mode back itself (`own_mode_saved`), and a resume after the
    // first step leaves the quiet mode off.
    giveback.quiet_held.store(false, .release);
    // Without dropping unread input: keys typed after the answers stay for
    // the shell or the prompt.
    io_mod.tcsetattr(std.posix.STDIN_FILENO, .NOW, own) catch |err| {
        debug_trace.logf("ask", "terminal mode not put back after late probe answers err={s}", .{@errorName(err)});
    };
}

/// The one terminal probe: raw mode on stdin, then the cursor position. Without
/// an answer from the terminal, the last row of `layout` is used.
fn probeTerminal(
    terminal: *shell_runtime.TerminalState,
    layout: types.Layout,
    no_color: bool,
    probe: TerminalProbe,
    theme_notice: ?*ThemeNotice,
) shell_runtime.CursorPosition {
    const fallback = shell_runtime.CursorPosition{ .row = layout.rows, .col = 1 };
    const sets_theme = probe == .startup;
    // A light/dark pin was applied before presentation setup; leave it alone.
    const theme_locked = ui_render.themeInputLocked();
    if (sets_theme and !theme_locked) {
        const fallback_light = if (no_color) false else ui_render.explicitThemeOverride() orelse false;
        ui_render.initTheme(fallback_light, null);
    }
    if (std.c.isatty(std.posix.STDIN_FILENO) == 0) return fallback;
    // Every byte the probe reads goes through the paste tracker too.
    terminal.paste_seen = &paste_marks.fx_ask_stdin;
    const before = paste_marks.fx_ask_stdin;
    defer noteAnswerRead(before);
    // Answers an earlier probe gave up on come first, so this probe reads its own.
    settleLateAnswers("probe");
    terminal.captureOriginalTermios() catch return fallback;
    terminal.enableRawMode() catch return fallback;
    var answers_owed = false;
    defer if (!answers_owed) terminal.disableRawModeKeepingInput();

    const asks_background = sets_theme and !no_color and !theme_locked and ui_render.explicitThemeOverride() == null;
    if (sets_theme and !no_color and !theme_locked) {
        const theme = ui_render.detectTheme(std.heap.c_allocator, terminal, null);
        if (shared_theme.sourceName()) |name| {
            // Custom themes resolve after detection picks the variant, same
            // rule as the interactive shell.
            var theme_source: themes.Source = .{};
            defer theme_source.deinit(std.heap.c_allocator);
            const resolved = theme_source.resolve(std.heap.c_allocator, std.heap.c_allocator, name, theme.light, .{ .truecolor = ui_render.truecolorIsEnabled() }) catch null;
            if (if (resolved) |result| result.loaded() else null) |custom| {
                ui_render.applyTheme(custom, theme.rgb);
                shared_theme.noteSourceShown(true);
            } else {
                ui_render.initTheme(theme.light, theme.rgb);
                shared_theme.noteSourceShown(false);
            }
            if (resolved) |*result| if (theme_notice) |out| out.write(name, result);
        } else {
            ui_render.initTheme(theme.light, theme.rgb);
        }
    }
    return terminal.queryCursorPosition() catch |err| {
        // The query went out and its deadline passed: the terminal still owes
        // its answer, and any answer asked before it.
        if (err == error.CursorPositionUnavailable) answers_owed = holdForLateAnswers(terminal, asks_background);
        return fallback;
    };
}

/// The notice that says why `fx ask` shows fx's own colors in place of the
/// configured theme, held by value so the probe needs no allocator.
const ThemeNotice = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    fn write(self: *ThemeNotice, name: []const u8, resolved: *const themes.Resolved) void {
        const origin: themes.Origin = if (themes.envOverride() != null) .env else .settings;
        var writer: std.Io.Writer = .fixed(&self.buf);
        const wrote = themes.writeFallbackNotice(&writer, origin, name, resolved, null) catch |err| {
            // The notice only explains the colors; the reply still prints.
            debug_trace.logf("theme", "ask_theme_notice_dropped err={s}", .{@errorName(err)});
            return;
        };
        self.len = if (wrote) writer.buffered().len else 0;
    }

    fn text(self: *const ThemeNotice) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

fn zeroFooterLayout(layout: types.Layout) types.Layout {
    return .{
        .rows = layout.rows,
        .cols = layout.cols,
        .content_bottom = layout.rows,
        .divider_top_row = layout.rows,
        .input_row = layout.rows,
        .divider_bottom_row = layout.rows,
        .hint_row = layout.rows,
    };
}

fn zeroFooterRows(rows: u16) render_engine.footer_layout.FooterRows {
    return .{
        .top = rows,
        .top_divider = rows,
        .banner = rows,
        .input_base = rows,
        .picker_divider = rows,
        .picker_start = rows,
        .bottom_divider = rows,
        .hint = rows,
        .total_rows = 0,
    };
}

test "ask presentation paints ask header and assistant into a footerless frame without prompt echo" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-frame.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5", .effort = "high" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try runtime.pushText("\x1b[1manswer\x1b[22m\n");
    try runtime.finish();

    try std.testing.expect(runtime.shell.notebook.entries.items.len >= 2);
    try std.testing.expect(runtime.shell.notebook.entries.items[0] == .raw_bytes);
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.welcome,
        runtime.shell.notebook.entries.items[0].raw_bytes.class,
    );
    for (runtime.shell.notebook.entries.items) |entry| {
        try std.testing.expect(entry != .user_turn);
    }
    try std.testing.expect(runtime.shell.committed_frame_layout.footer_area.isEmpty());
    try std.testing.expectEqual(
        transcript_runtime.TranscriptCommitDiagnosticState.stable,
        runtime.shell.transcriptCommitDiagnostic().state,
    );
    const committed = runtime.shell.stableTranscriptProjectionForFlow(
        runtime.shell.notebook.transcript.items,
    ) orelse return error.TestExpectedStableTranscript;
    try std.testing.expect(
        committed.selection.last_visible_row <=
            runtime.shell.committed_frame_layout.transcript_area.bottom,
    );
    const shadow = runtime.shell.shadow_vt orelse return error.TestExpectedShadowVt;
    var row1: std.ArrayList(u8) = .empty;
    defer row1.deinit(alloc);
    try shadow.rowTextTrimmed(1, &row1);
    try std.testing.expect(std.mem.find(u8, row1.items, "𝒇x v") != null);
    try std.testing.expect(std.mem.find(u8, row1.items, "openai/gpt-5 · high · fx ask --help") != null);
    try std.testing.expect(std.mem.find(u8, row1.items, "Run /help for commands") == null);
    const length = try output.length(io_mod.getIo());
    try std.testing.expect(length > restore_terminal_sequence.len);
}

test "ask presentation gives the terminal its own text color back after a theme set one" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    for ([_]?shared_theme.Rgb{ null, .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 } }) |foreground| {
        var themed = saved;
        themed.foreground = foreground;
        ui_render.applyTheme(themed, null);

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var output = try tmp.dir.createFile(std.testing.io, "ask-foreground.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(
            alloc,
            .{ .model = "openai/gpt-5" },
            false,
            output,
            zeroFooterLayout(.{ .rows = 12, .cols = 48, .content_bottom = 12, .divider_top_row = 12, .input_row = 12, .divider_bottom_row = 12, .hint_row = 12 }),
            .{ .row = 1, .col = 1 },
            true,
        );
        defer runtime.deinit();
        try runtime.pushText("answer\n");
        try runtime.finish();

        var bytes: [64 * 1024]u8 = undefined;
        const written = bytes[0..try output.readPositionalAll(io_mod.getIo(), &bytes, 0)];
        const set = std.mem.find(u8, written, "\x1b]10;#c80df5\x1b\\");
        const reset = std.mem.findLast(u8, written, ui_terminal.foreground_reset_sequence);
        if (foreground == null) {
            try std.testing.expect(set == null and reset == null);
        } else {
            try std.testing.expect(set != null and reset != null and reset.? > set.?);
        }
    }
}

test "a close signal or a suspend gives back what the presentation's normal end does" {
    for ([_]struct { foreground: bool, background: bool }{
        .{ .foreground = false, .background = false },
        .{ .foreground = true, .background = false },
        .{ .foreground = false, .background = true },
        .{ .foreground = true, .background = true },
    }) |held| {
        const bytes = giveback.sequence(giveback.bits(held.foreground, held.background));
        try std.testing.expect(std.mem.endsWith(u8, bytes, restore_terminal_sequence));
        try std.testing.expectEqual(held.foreground, std.mem.find(u8, bytes, ui_terminal.foreground_reset_sequence) != null);
        try std.testing.expectEqual(held.background, std.mem.find(u8, bytes, ui_terminal.background_reset_sequence) != null);
    }
}

test "a SIGTSTP that fx ask's parent ignored stays ignored" {
    if (comptime !giveback.handles_suspend) return error.SkipZigTest;
    const ignore = giveback.actionOf(std.posix.SIG.IGN);
    var inherited: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, &ignore, &inherited);
    defer std.posix.sigaction(std.posix.SIG.TSTP, &inherited, null);

    giveback.installSuspend();
    var current: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, null, &current);
    giveback.uninstallSuspend();
    try std.testing.expect(current.handler.handler == std.posix.SIG.IGN);
}

test "an install that returns early under an ignored SIGTSTP keeps no forecast from the install before it" {
    if (comptime !giveback.handles_suspend) return error.SkipZigTest;
    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        // The child leads a session of its own, so the first install
        // forecasts a discarded stop. It calls only sigaction(2), setsid(2),
        // getpgrp(2), getsid(2), and _exit(2).
        if (std.c.setsid() < 0) std.c._exit(3);
        const default_stop = giveback.actionOf(std.posix.SIG.DFL);
        std.posix.sigaction(std.posix.SIG.TSTP, &default_stop, null);
        giveback.installSuspend();
        const first = giveback.stopForecast();
        giveback.uninstallSuspend();
        // The uninstall leaves no install state behind, not even part of it.
        if (giveback.suspend_install != null) std.c._exit(4);
        const ignore = giveback.actionOf(std.posix.SIG.IGN);
        std.posix.sigaction(std.posix.SIG.TSTP, &ignore, null);
        giveback.installSuspend();
        const second = giveback.stopForecast();
        giveback.uninstallSuspend();
        if (first != .process_group_leads_session) std.c._exit(2);
        std.c._exit(if (second == null) 0 else 1);
    }
    var status: c_int = undefined;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited != -1) break;
        if (std.posix.errno(waited) != .INTR) return error.WaitFailed;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(status)));
}

test "fx ask sets a theme's background and gives the terminal its own back at the end, after an outside or a request prompt too" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    ui_render.applyTheme(try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\" }", .{}), null);

    for ([_]enum { none, outside, request }{ .none, .outside, .request }) |prompt| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var output = try tmp.dir.createFile(std.testing.io, "ask-background.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(
            alloc,
            .{ .model = "openai/gpt-5" },
            false,
            output,
            zeroFooterLayout(.{ .rows = 12, .cols = 48, .content_bottom = 12, .divider_top_row = 12, .input_row = 12, .divider_bottom_row = 12, .hint_row = 12 }),
            .{ .row = 1, .col = 1 },
            true,
        );
        defer runtime.deinit();
        try runtime.pushText("answer\n");
        switch (prompt) {
            .none => try runtime.finish(),
            .outside => {
                try runtime.beginOutsidePrompt();
                try runtime.restartBelow(runtime.shell.layout, .{ .row = 4, .col = 1 }, runtime.heldColors());
                runtime.releaseTerminalKeepingTasksOff();
                try runtime.restoreTerminal();
            },
            .request => {
                try runtime.beginRequestPrompt();
                try runtime.pushText("later\n");
                runtime.endRequestPrompt();
                try runtime.finish();
            },
        }

        var bytes: [64 * 1024]u8 = undefined;
        const written = bytes[0..try output.readPositionalAll(io_mod.getIo(), &bytes, 0)];
        const set = std.mem.find(u8, written, "\x1b]11;#0b3d0b\x1b\\") orelse return error.TestExpectedBackground;
        const reset = std.mem.findLast(u8, written, "\x1b]111\x1b\\") orelse return error.TestExpectedBackgroundReset;
        try std.testing.expect(reset > set);
    }
}

test "fx ask gives the terminal its own text color back after an outside prompt" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    var themed = saved;
    themed.foreground = .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 };
    ui_render.applyTheme(themed, null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-prompt-foreground.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{ .rows = 12, .cols = 48, .content_bottom = 12, .divider_top_row = 12, .input_row = 12, .divider_bottom_row = 12, .hint_row = 12 }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    try runtime.pushText("answer\n");
    try runtime.beginOutsidePrompt();
    try std.testing.expectEqual(@as(?u24, 0xc80df5), runtime.shell.shadow_vt.?.default_foreground);
    // The prompt's rows stay, and a new live area starts below them. fx ask
    // can end before it draws there.
    try runtime.restartBelow(runtime.shell.layout, .{ .row = 4, .col = 1 }, runtime.heldColors());
    runtime.releaseTerminalKeepingTasksOff();
    try runtime.restoreTerminal();

    var bytes: [64 * 1024]u8 = undefined;
    const written = bytes[0..try output.readPositionalAll(io_mod.getIo(), &bytes, 0)];
    const set = std.mem.find(u8, written, "\x1b]10;#c80df5\x1b\\").?;
    const reset = std.mem.findLast(u8, written, ui_terminal.foreground_reset_sequence) orelse return error.TestExpectedEqual;
    try std.testing.expect(reset > set);
}

test "ask presentation carries the light theme into semantic code blocks" {
    const alloc = std.testing.allocator;
    ui_render.initTheme(true, null);
    defer ui_render.initTheme(false, null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-light-frame.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try std.testing.expect(runtime.shell.retainedTranscriptStyles().code_highlight_theme == .light);
}

fn askGridRowsContaining(runtime: *Runtime, needle: []const u8) !usize {
    var count: usize = 0;
    var row: u16 = 1;
    while (row <= runtime.shell.layout.rows) : (row += 1) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try runtime.shell.shadow_vt.?.rowText(row, &buf);
        if (std.mem.find(u8, buf.items, needle) != null) count += 1;
    }
    return count;
}

test "ask presentation draws a provisional tail and drops it when committed text arrives" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-tail.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    const events = try alloc.alloc(assistant_presentation.Event, 1);
    // The last two words of the open line wait, since a later word could still move them.
    events[0] = .{ .text = try alloc.dupe(u8, "Streaming bold words here") };
    const sink = runtime.semanticSink();
    try sink.assistant_tail.?(sink.ctx, alloc, .{ .events = events });
    try std.testing.expectEqual(@as(usize, 1), runtime.shell.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), try askGridRowsContaining(&runtime, "Streaming bold"));
    try std.testing.expectEqual(@as(usize, 0), try askGridRowsContaining(&runtime, "words"));

    try runtime.pushText("Streaming bold words here\n");
    try std.testing.expectEqual(@as(usize, 0), runtime.shell.assistant_tail.items.len);
    try std.testing.expectEqual(@as(usize, 1), try askGridRowsContaining(&runtime, "Streaming bold"));
    try runtime.finish();
}

test "ask presentation retains a streaming write failure until finish" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(std.testing.io, "ask-frame-failure.log", .{ .read = true });

    const layout = zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    output.close(io_mod.getIo());

    var observed: ?anyerror = null;
    runtime.pushText("answer\n") catch |err| {
        observed = err;
    };
    const write_err = observed orelse return error.TestExpectedError;
    try std.testing.expectError(write_err, runtime.finish());
}

/// The rows a person can read back from `bytes` on a `cols`x`rows`
/// terminal: each row that scrolled off the top, in order, then the screen.
fn askReadableRows(alloc: Allocator, cols: u16, rows: u16, bytes: []const u8) !std.ArrayList([]u8) {
    var grid = try vt_emulator.Grid.init(alloc, cols, rows);
    defer grid.deinit();
    grid.defer_sync_updates = false;
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |row| alloc.free(row);
        out.deinit(alloc);
    }
    var top: std.ArrayList(u8) = .empty;
    defer top.deinit(alloc);
    for (bytes) |byte| {
        top.clearRetainingCapacity();
        try grid.rowTextTrimmed(1, &top);
        var stats: vt_emulator.FeedStats = .{};
        try grid.feedWithStats(&.{byte}, &stats);
        if (stats.scroll_rows == 1 and grid.scroll_top == 1) try out.append(alloc, try alloc.dupe(u8, top.items));
    }
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        top.clearRetainingCapacity();
        try grid.rowTextTrimmed(row, &top);
        try out.append(alloc, try alloc.dupe(u8, top.items));
    }
    return out;
}

/// Streams one reply of `count` numbered rows through fx ask's presentation
/// on `output` and returns what the terminal got. On a `busy` terminal the
/// first row's frame goes out only in part and its tail stays owed, as a
/// terminal that stops reading leaves it, and the other rows come while the
/// terminal takes no byte.
fn askReplyOnTerminal(alloc: Allocator, dir: std.Io.Dir, name: []const u8, count: usize, busy: bool) ![]u8 {
    var output = try dir.createFile(std.testing.io, name, .{ .read = true });
    defer output.close(io_mod.getIo());
    const layout = zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    });
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, layout, .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output };
    const before = try output.length(std.testing.io);
    if (busy) {
        runtime.shell.test_tty = &tty;
        tty.budget = 20;
        // The test lets the terminal take bytes again itself, so no task
        // watches it beside the test.
        runtime.takers += 1;
    }
    for (1..count + 1) |n| {
        var buf: [64]u8 = undefined;
        // A terminal that takes no byte is no error: the frame waits.
        try runtime.pushText(try std.mem.print(&buf, "reply row {d:0>3}\n", .{n}));
        if (busy) {
            try std.testing.expect(runtime.shell.hasOwedFrameBytes());
            tty.budget = 0;
        }
    }
    if (busy) {
        // No row went out while the first frame's tail was owed: no frame
        // left the terminal inside another.
        try std.testing.expect(runtime.shell.render_requests.hasPending());
        try std.testing.expectEqual(@as(u64, 20), try output.length(std.testing.io) - before);
        tty.budget = std.math.maxInt(usize);
    }
    try runtime.finish();
    try std.testing.expect(!runtime.shell.hasOwedBytes());
    try std.testing.expect(!runtime.shell.render_requests.hasPending());
    return readTmpFile(alloc, dir, name);
}

/// Streams one reply of `count` numbered rows through fx ask's presentation
/// on `output` and returns what the terminal got. The frames of the first
/// `zero_pushes` pushes meet a terminal that takes no byte, so each is
/// retried; then the terminal takes every byte and `finish` draws the rest.
fn askReplyAfterZeroByteFrames(alloc: Allocator, dir: std.Io.Dir, name: []const u8, count: usize, zero_pushes: usize) ![]u8 {
    var output = try dir.createFile(std.testing.io, name, .{ .read = true });
    defer output.close(io_mod.getIo());
    const layout = zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    });
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, layout, .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output };
    if (zero_pushes > 0) {
        runtime.shell.test_tty = &tty;
        tty.budget = 0;
        // The test lets the terminal take bytes again itself.
        runtime.takers += 1;
    }
    for (1..count + 1) |n| {
        if (n == zero_pushes + 1) tty.budget = std.math.maxInt(usize);
        var buf: [64]u8 = undefined;
        try runtime.pushText(try std.mem.print(&buf, "reply row {d:0>3}\n", .{n}));
    }
    tty.budget = std.math.maxInt(usize);
    try runtime.finish();
    try std.testing.expect(!runtime.shell.hasOwedBytes());
    return readTmpFile(alloc, dir, name);
}

/// The readable rows of `zero_pushes` frames that took no byte, then the
/// rest, equal those of a terminal that takes every byte.
fn expectZeroByteFramesReadAsFree(count: usize, zero_pushes: usize) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const free = try askReplyAfterZeroByteFrames(alloc, tmp.dir, "ask-free.log", count, 0);
    defer alloc.free(free);
    const zero = try askReplyAfterZeroByteFrames(alloc, tmp.dir, "ask-zero.log", count, zero_pushes);
    defer alloc.free(zero);
    var want = try askReadableRows(alloc, 48, 12, free);
    defer {
        for (want.items) |row| alloc.free(row);
        want.deinit(alloc);
    }
    var got = try askReadableRows(alloc, 48, 12, zero);
    defer {
        for (got.items) |row| alloc.free(row);
        got.deinit(alloc);
    }
    try std.testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "fx ask resumes below the visible reply when a full terminal refuses the next frame" {
    const text_utils = @import("../core/shared/text_utils.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]u16{ 32, 80, 120 }) |cols| {
        var output = try tmp.dir.createFile(std.testing.io, "resume.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, askTestLayout(30, cols), .{ .row = 1, .col = 1 }, true);
        defer runtime.deinit();
        keepRoomTasksOff(&runtime);
        try runtime.pushText(text_utils.repeat("earlier\n", 35) ++ "shown 界e\u{301}");
        try std.testing.expectEqual(@as(usize, 1), try askGridRowsContaining(&runtime, "shown"));

        var tty = transcript_io.TestTty{ .file = output, .budget = 0 };
        runtime.shell.test_tty = &tty;
        try runtime.pushText("\nnext row\n");
        try std.testing.expectEqual(@as(usize, 0), try askGridRowsContaining(&runtime, "next row"));
        tty.budget = std.math.maxInt(usize);
        runtime.restartAfterResume();
        try runtime.finish();
        try std.testing.expectEqual(@as(usize, 1), try askGridRowsContaining(&runtime, "next row"));
        try std.testing.expectEqual(@as(usize, 0), try askGridRowsContaining(&runtime, "shown"));
    }
}

test "a row after a frame the terminal took no byte of lands in a free row and scrolls nothing" {
    // One frame took no byte, so the next one recovers it; its new row fits
    // under the others and pushes no row off the top.
    try expectZeroByteFramesReadAsFree(2, 1);
}

test "a reply whose every push met a terminal that took no byte reads as on a free terminal" {
    try expectZeroByteFramesReadAsFree(40, 40);
}

test "a reply a busy terminal holds back waits with no error, and finish sends all of it once the terminal takes bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const free = try askReplyOnTerminal(alloc, tmp.dir, "ask-free.log", 40, false);
    defer alloc.free(free);
    const busy = try askReplyOnTerminal(alloc, tmp.dir, "ask-busy.log", 40, true);
    defer alloc.free(busy);

    var want = try askReadableRows(alloc, 48, 12, free);
    defer {
        for (want.items) |row| alloc.free(row);
        want.deinit(alloc);
    }
    var got = try askReadableRows(alloc, 48, 12, busy);
    defer {
        for (got.items) |row| alloc.free(row);
        got.deinit(alloc);
    }
    var seen: usize = 0;
    for (got.items) |row| {
        if (std.mem.find(u8, row, "reply row ") != null) seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 40), seen);
    try std.testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "a frame a busy terminal took only part of starts the task that sends its tail" {
    // From a run on macOS, whose terminals hold less: a frame that commits
    // with its tail owed must not wait for the next push.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-tail-task.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    }), .{ .row = 1, .col = 1 }, true);
    // `deinit` stops the task.
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;
    try runtime.pushText("reply row 001\n");
    try std.testing.expect(runtime.shell.hasOwedFrameBytes());
    try std.testing.expect(runtime.room_task != null);
}

test "ask presentation leaves a refused tail's events to the caller after a write failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(std.testing.io, "ask-tail-failure.log", .{ .read = true });

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    output.close(io_mod.getIo());

    var observed: ?anyerror = null;
    runtime.pushText("answer\n") catch |err| {
        observed = err;
    };
    const write_err = observed orelse return error.TestExpectedError;

    // The stream frees the events itself when the sink fails, so the sink must not.
    const events = try alloc.alloc(assistant_presentation.Event, 1);
    events[0] = .{ .text = try alloc.dupe(u8, "tail after the hang-up") };
    const sink = runtime.semanticSink();
    try std.testing.expectError(write_err, sink.assistant_tail.?(sink.ctx, alloc, .{ .events = events }));
    assistant_presentation.freeEventSlice(alloc, events);
    try std.testing.expectEqual(@as(usize, 0), runtime.shell.assistant_tail.items.len);
}

fn testShadowContains(alloc: Allocator, runtime: *const Runtime, needle: []const u8) !bool {
    const shadow = runtime.shell.shadow_vt orelse return error.TestExpectedShadowVt;
    var row_buf: std.ArrayList(u8) = .empty;
    defer row_buf.deinit(alloc);
    var row: u16 = 1;
    while (row <= shadow.rows) : (row += 1) {
        row_buf.clearRetainingCapacity();
        try shadow.rowTextTrimmed(row, &row_buf);
        if (std.mem.find(u8, row_buf.items, needle) != null) return true;
    }
    return false;
}

fn readTmpFile(alloc: Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    var file = try dir.openFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    return io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
}

test "ask presentation shows the Working row on init and clears it on text" {
    const working_row = "• Working";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-thinking.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5", .effort = "high" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    // The first frame says Working below the header: no model has reasoned yet.
    try std.testing.expect(try testShadowContains(alloc, &runtime, "𝒇x v"));
    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));

    // Streaming text clears the transient row completely.
    try runtime.pushText("Final answer.\n");
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));
    try std.testing.expect(!try testShadowContains(alloc, &runtime, "•"));
    try std.testing.expect(try testShadowContains(alloc, &runtime, "Final answer."));

    try runtime.finish();
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));
}

test "ask presentation shows no Working between the steps of a tool burst, as the TUI's activity row" {
    const working_row = "• Working";
    const thinking_row = "• Thinking";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-tool-burst.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    // Before any call the turn works, as it says.
    try runtime.showTurnPhase(.working);
    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));

    // The model calls a tool, and the step after it begins as working
    // before its model does anything: the tool's row stays the news.
    try runtime.showTurnPhase(.running);
    const call_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_1" };
    try runtime.pushToolLifecycle(.{ .authoritative_started = .{
        .id = call_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try runtime.pushToolLifecycle(.{ .terminal = .{
        .id = call_id,
        .outcome = .{ .kind = .completed, .summary = "Reading README.md" },
    } });
    try runtime.showTurnPhase(.working);
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));

    // So does a wait for a subagent.
    try runtime.showTurnPhase(.waiting_for_subagent);
    try runtime.showTurnPhase(.working);
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));

    // The model thinks: the row says so.
    try runtime.showTurnPhase(.thinking);
    try std.testing.expect(try testShadowContains(alloc, &runtime, thinking_row));

    // After it wrote, the next step works again, as it says.
    try runtime.showTurnPhase(.generating);
    try runtime.showTurnPhase(.working);
    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));
    try runtime.finish();
}

test "ask presentation says Working after a tool, Thinking when the model thinks, and clears for text and on finish without screen clears" {
    const working_row = "• Working";
    const thinking_row = "• Thinking";
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-tool-thinking.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));

    const call_id: types.ToolLifecycleId = .{ .turn_id = 1, .call_id = "call_1" };
    try runtime.pushToolLifecycle(.{ .authoritative_started = .{
        .id = call_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));

    try runtime.pushToolLifecycle(.{ .terminal = .{
        .id = call_id,
        .outcome = .{ .kind = .completed, .summary = "Reading README.md" },
    } });
    // The next request's admission says Working; the model's reasoning says Thinking.
    try runtime.showTurnPhase(.working);
    try std.testing.expect(try testShadowContains(alloc, &runtime, working_row));
    try std.testing.expect(!try testShadowContains(alloc, &runtime, thinking_row));
    try runtime.showTurnPhase(.thinking);
    try std.testing.expect(try testShadowContains(alloc, &runtime, thinking_row));
    try std.testing.expect(!try testShadowContains(alloc, &runtime, working_row));

    try runtime.showTurnPhase(.generating);
    try std.testing.expect(!try testShadowContains(alloc, &runtime, thinking_row));

    try runtime.showTurnPhase(.thinking);
    try std.testing.expect(try testShadowContains(alloc, &runtime, thinking_row));
    try runtime.finish();
    try std.testing.expect(!try testShadowContains(alloc, &runtime, thinking_row));

    const bytes = try readTmpFile(alloc, tmp.dir, "ask-tool-thinking.log");
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1bc") == null);
}

test "ask presentation restarts below an outside prompt without repainting earlier rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-outside-prompt.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
        .divider_bottom_row = 20,
        .hint_row = 20,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    try runtime.pushText("alpha line\nbeta line\n");

    const before_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    try runtime.beginOutsidePrompt();
    try runtime.writeTerminalBytes("\nEnter a value: local-value\r\n");
    const after_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    try runtime.restartBelow(layout, .{ .row = runtime.shell.shadow_vt.?.cursor_row, .col = 1 }, runtime.heldColors());
    runtime.releaseTerminalKeepingTasksOff();
    try runtime.pushText("gamma line\n");
    try runtime.finish();

    const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes[before_prompt..after_prompt], outside_prompt_terminal_sequence) != null);
    const restarted = bytes[after_prompt..];
    try std.testing.expect(std.mem.find(u8, restarted, prepare_terminal_sequence) != null);
    try std.testing.expect(std.mem.find(u8, restarted, "gamma line") != null);
    try std.testing.expect(std.mem.find(u8, restarted, "alpha line") == null);
    try std.testing.expect(std.mem.find(u8, restarted, "𝒇x v") == null);
    try std.testing.expect(std.mem.find(u8, restarted, "Run /help") == null);
}

fn askTestLayout(rows: u16, cols: u16) types.Layout {
    return zeroFooterLayout(.{
        .rows = rows,
        .cols = cols,
        .content_bottom = rows,
        .divider_top_row = rows,
        .input_row = rows,
        .divider_bottom_row = rows,
        .hint_row = rows,
    });
}

test "fx ask under no_color proves the rows its neutral frames write, bold, dim and a link too" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-neutral-proof.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5", .effort = "high" }, true, output, askTestLayout(12, 64), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();

    try runtime.pushText("\x1b[1mbold\x1b[22m and \x1b[2mdim\x1b[22m\n\x1b]8;;https://example.com\x1b\\a link\x1b]8;;\x1b\\\n");
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, runtime.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(try runtime.shell.stableViewShownForTest(alloc));

    // A reply taller than the screen then scrolls from the proven view.
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (1..31) |row| {
        var line_buf: [32]u8 = undefined;
        try reply.appendSlice(alloc, try std.mem.print(&line_buf, "plain-row-{d:0>2}\n", .{row}));
    }
    try runtime.pushText(reply.items);
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, runtime.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(try runtime.shell.stableViewShownForTest(alloc));
    try runtime.finish();
}

/// Fails when `bytes` open a style or a link: an SGR with a parameter other
/// than a reset, or an OSC 8 with a URI. An OSC 8 ends where the terminal
/// ends it (`display_width.ansiSequenceEnd`), and the bytes inside it are no
/// style.
fn expectNoStyleOpens(bytes: []const u8) !void {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, index, 0x1b)) |escape| {
        index = escape + 1;
        const rest = bytes[escape..];
        if (std.mem.startsWith(u8, rest, link_rows.osc8_prefix)) {
            index = display_width.ansiSequenceEnd(bytes, escape);
            const sequence = bytes[escape..index];
            test_osc8_read_bytes += sequence.len;
            const effect = link_rows.linkSequence(sequence) orelse continue;
            if (effect == .open) {
                std.debug.print("link opened at byte {d}: {f}\n", .{ escape, std.zig.fmtString(sequence[0..@min(sequence.len, 40)]) });
                return error.TestUnexpectedResult;
            }
            continue;
        }
        if (rest.len < 2 or rest[1] != '[') continue;
        var end: usize = 2;
        while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == ';' or rest[end] == ':')) end += 1;
        if (end >= rest.len or rest[end] != 'm') continue;
        const params = rest[2..end];
        if (params.len == 0 or std.mem.eql(u8, params, "0")) continue;
        std.debug.print("style opened at byte {d}: {f}\n", .{ escape, std.zig.fmtString(rest[0 .. end + 1]) });
        return error.TestUnexpectedResult;
    }
}

test "expectNoStyleOpens reads each OSC 8 by itself" {
    try expectNoStyleOpens("\x1b]8;\x1b\\plain; text");
    try expectNoStyleOpens("\x1b]8;\x07plain");
    try expectNoStyleOpens("\x1b]8;id=1;\x07closed");
    try std.testing.expectError(error.TestUnexpectedResult, expectNoStyleOpens("\x1b]8;id=1;https://example.com\x07docs"));
}

/// How many bytes `expectNoStyleOpens` read to find where each OSC 8 ends.
threadlocal var test_osc8_read_bytes: usize = 0;

test "expectNoStyleOpens reads an OSC 8 once, as the terminal does" {
    try expectNoStyleOpens("\x1b]8;id=1\x1b[31m\x07plain");
    try expectNoStyleOpens("\x1b]8;id=1\x1b[31m\x1b\\plain");
    try std.testing.expectError(error.TestUnexpectedResult, expectNoStyleOpens("\x1b]8;id=1\x07\x1b[31mred"));
    var read: [2]usize = undefined;
    for ([_]usize{ 2048, 4096 }, 0..) |openers, index| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(std.testing.allocator);
        for (0..openers) |_| try bytes.appendSlice(std.testing.allocator, link_rows.osc8_prefix ++ ";x");
        const before = test_osc8_read_bytes;
        try expectNoStyleOpens(bytes.items);
        read[index] = test_osc8_read_bytes - before;
    }
    errdefer std.debug.print("{d} bytes read for 2048 openers, {d} for 4096\n", .{ read[0], read[1] });
    try std.testing.expect(read[1] <= 2 * read[0] + 64);
}

test "fx ask under no_color appends a reply taller than the screen with no style, and proves its rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-neutral-append.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5", .effort = "high" }, true, output, askTestLayout(12, 64), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();

    // Rows with the bold, italic, 256-color and link bytes fx's markdown
    // renderer writes, in a first chunk taller than the screen: its first
    // rows reach scrollback through the document append, which writes the
    // flow's raw bytes.
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (1..31) |row| {
        var line_buf: [160]u8 = undefined;
        try reply.appendSlice(alloc, try std.mem.print(
            &line_buf,
            "\x1b[1mbold-row-{d:0>2}\x1b[0m some \x1b[3mem\x1b[0m and \x1b[38;5;255mcode\x1b[39m \x1b]8;;https://example.com/{d}\x1b\\link\x1b]8;;\x1b\\\n",
            .{ row, row },
        ));
    }
    const first_chunk_end = std.mem.findPos(u8, reply.items, 0, "\x1b[1mbold-row-26").?;
    try runtime.pushText(reply.items[0..first_chunk_end]);
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, runtime.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(try runtime.shell.stableViewShownForTest(alloc));
    try runtime.pushText(reply.items[first_chunk_end..]);
    try std.testing.expectEqual(transcript_runtime.TranscriptCommitDiagnosticState.stable, runtime.shell.transcriptCommitDiagnostic().state);
    try std.testing.expect(try runtime.shell.stableViewShownForTest(alloc));
    for (runtime.shell.shadow_vt.?.cells) |cell| try std.testing.expect(cell.style.eql(.{}));
    try runtime.finish();

    const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "bold-row-01") != null);
    try expectNoStyleOpens(bytes);
}

test "long reply burst: fx ask emits every row of a 10000-line one-chunk reply once and in order" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-10k-onechunk.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5", .effort = "high" }, true, output, askTestLayout(24, 80), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();

    const line_count: usize = 10_000;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    try reply.ensureTotalCapacity(alloc, line_count * 72);
    for (1..line_count + 1) |i| {
        try reply.print(alloc, "L{d:0>5} the quick brown fox jumps over the lazy dog for padding.\n", .{i});
    }
    try runtime.pushText(reply.items);
    try runtime.finish();

    try std.testing.expect(!runtime.shell.render_requests.hasPending());
    const bytes = try io_mod.readFileToEnd(alloc, &output, 4 << 20);
    defer alloc.free(bytes);

    // Every marker L00001..L10000 must appear once and in strictly increasing order.
    var pos: usize = 0;
    for (1..line_count + 1) |i| {
        var want_buf: [16]u8 = undefined;
        const want = try std.mem.print(&want_buf, "L{d:0>5} ", .{i});
        const found = std.mem.findPos(u8, bytes, pos, want) orelse {
            std.debug.print("missing marker {s} after byte {d}\n", .{ want, pos });
            return error.TestUnexpectedResult;
        };
        pos = found + want.len;
    }
}

test "ask presentation neutralizes thinking row styling under no_color" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-nocolor-thinking.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        true,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 64,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try std.testing.expect(try testShadowContains(alloc, &runtime, "• Working"));
    try runtime.finish();

    const bytes = try readTmpFile(alloc, tmp.dir, "ask-nocolor-thinking.log");
    defer alloc.free(bytes);
    // Neutral presentation emits no color SGR codes (38;/48;) for header or thinking row.
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[38;") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[48;") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[3J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1bc") == null);
}

test "an outside prompt holds the presentation lock until it ends" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-outside-lock.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
        .divider_bottom_row = 20,
        .hint_row = 20,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    try runtime.beginOutsidePrompt();
    try std.testing.expect(!runtime.mutex.tryLock());
    var pushed = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, pushFromWorker, .{ &runtime, &pushed });
    try std.testing.expect(!pushed.load(.seq_cst));
    runtime.releaseTerminalKeepingTasksOff();
    worker.join();
    try std.testing.expect(pushed.load(.seq_cst));
    try std.testing.expect(runtime.mutex.tryLock());
    runtime.unlock();
}

test "a request prompt lets the run's pushes go on, and draws them below the prompt once it ends" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-request-prompt.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 20,
        .cols = 60,
        .content_bottom = 20,
        .divider_top_row = 20,
        .input_row = 20,
        .divider_bottom_row = 20,
        .hint_row = 20,
    });
    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        layout,
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();
    try runtime.pushText("alpha line\n");

    try runtime.beginRequestPrompt();
    // The run's thread can take the lock while the prompt waits for its answer.
    try std.testing.expect(runtime.mutex.tryLock());
    runtime.unlock();
    try output.writeStreamingAll(io_mod.getIo(), "Approve? [y/N] \n");
    const after_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    try runtime.pushText("gamma line\n");
    // Nothing is drawn over the open prompt.
    try std.testing.expectEqual(after_prompt, @as(usize, @intCast(try output.length(io_mod.getIo()))));
    runtime.endRequestPrompt();
    try runtime.finish();

    const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
    defer alloc.free(bytes);
    const below = bytes[after_prompt..];
    try std.testing.expect(std.mem.find(u8, below, prepare_terminal_sequence) != null);
    try std.testing.expect(std.mem.find(u8, below, "gamma line") != null);
    try std.testing.expect(std.mem.find(u8, below, "alpha line") == null);
}

test "a Ctrl+Z and fg while a request prompt is open set the theme's colors again below the prompt" {
    const alloc = std.testing.allocator;
    const saved = shared_theme.current();
    defer ui_render.applyTheme(saved, null);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var themed = try shared_theme.parse(arena.allocator(), "{ \"type\": \"dark\", \"background\": \"#0b3d0b\" }", .{});
    themed.foreground = .{ .r = 0xc8, .g = 0x0d, .b = 0xf5 };
    ui_render.applyTheme(themed, null);
    defer giveback.resumed.store(false, .release);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-request-prompt-resume.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    try runtime.pushText("alpha line\n");

    try runtime.beginRequestPrompt();
    try output.writeStreamingAll(io_mod.getIo(), "Approve? [y/N] \n");
    // The suspend gave the terminal its own colors back, and fg resumed fx
    // ask (`giveback.suspendHandler`); the run's next push sees the resume.
    giveback.resumed.store(true, .release);
    try runtime.pushText("gamma line\n");
    try std.testing.expect(!giveback.resumed.load(.acquire));
    const after_prompt: usize = @intCast(try output.length(io_mod.getIo()));
    runtime.endRequestPrompt();
    try runtime.finish();

    const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
    defer alloc.free(bytes);
    const below = bytes[after_prompt..];
    try std.testing.expect(std.mem.find(u8, below, "gamma line") != null);
    try std.testing.expect(std.mem.find(u8, below, "\x1b]10;#c80df5\x1b\\") != null);
    try std.testing.expect(std.mem.find(u8, below, "\x1b]11;#0b3d0b\x1b\\") != null);
}

test "after a Ctrl+C, a prompt's end asks the terminal nothing and draws nothing, and finish drops what waited" {
    const alloc = std.testing.allocator;
    for ([_]enum { outside, request }{ .outside, .request }) |prompt| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var output = try tmp.dir.createFile(std.testing.io, "ask-prompt-cancel.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
        defer runtime.deinit();
        defer clearStopWaiting();
        try runtime.pushText("alpha line\n");

        switch (prompt) {
            .outside => try runtime.beginOutsidePrompt(),
            .request => try runtime.beginRequestPrompt(),
        }
        try output.writeStreamingAll(io_mod.getIo(), "Approve? [y/N] \n");
        // The request prompt lets the run push while it waits.
        if (prompt == .request) try runtime.pushText("gamma line\n");
        giveback.stop_waiting.store(true, .release);
        const after_prompt: usize = @intCast(try output.length(io_mod.getIo()));
        switch (prompt) {
            .outside => runtime.endOutsidePrompt(),
            .request => runtime.endRequestPrompt(),
        }
        try std.testing.expectEqual(after_prompt, @as(usize, @intCast(try output.length(io_mod.getIo()))));
        // Where the area would go below the prompt is unknown, so a later
        // push does not draw over the prompt either.
        try runtime.pushText("delta line\n");
        try std.testing.expectEqual(after_prompt, @as(usize, @intCast(try output.length(io_mod.getIo()))));
        try runtime.finish();

        const bytes = try io_mod.readFileToEnd(alloc, &output, 1 << 20);
        defer alloc.free(bytes);
        const below = bytes[after_prompt..];
        try std.testing.expect(std.mem.endsWith(u8, below, restore_terminal_sequence));
        try std.testing.expect(std.mem.find(u8, below, "gamma line") == null);
        try std.testing.expect(std.mem.find(u8, below, "delta line") == null);
    }
}

test "a prompt waits until a busy terminal took the whole screen before it begins" {
    const alloc = std.testing.allocator;
    for ([_]enum { outside, request }{ .outside, .request }) |prompt| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var output = try tmp.dir.createFile(std.testing.io, "ask-prompt-busy.log", .{ .read = true });
        defer output.close(io_mod.getIo());
        var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
        defer runtime.deinit();
        var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
        runtime.shell.test_tty = &tty;
        keepRoomTasksOff(&runtime);

        const Room = struct {
            var tty_ptr: *transcript_io.TestTty = undefined;
            var wakes: usize = 0;

            // The terminal reads again only once the prompt's wait woke.
            fn atWoken(_: *Runtime) void {
                wakes += 1;
                tty_ptr.budget = std.math.maxInt(usize);
            }
        };
        Room.tty_ptr = &tty;
        Room.wakes = 0;
        test_at_wait_woken = Room.atWoken;
        defer test_at_wait_woken = null;

        try runtime.pushText("reply row 001\n");
        try std.testing.expect(runtime.shell.hasOwedFrameBytes());
        // The wake waits in the pipe, so the prompt's wait for the terminal
        // ends on it.
        runtime.wake();
        switch (prompt) {
            .outside => try runtime.beginOutsidePrompt(),
            .request => try runtime.beginRequestPrompt(),
        }
        // An outside prompt holds the lock until its end, which teardown waits for.
        defer switch (prompt) {
            .outside => runtime.endOutsidePrompt(),
            .request => runtime.endRequestPrompt(),
        };
        try std.testing.expectEqual(@as(usize, 1), Room.wakes);
        // The prompt writes to stderr, past this queue, so nothing waits in it
        // once the prompt may print.
        try std.testing.expect(!runtime.shell.hasOwedBytes());
        var buf: [16 * 1024]u8 = undefined;
        const n = try output.readPositionalAll(io_mod.getIo(), &buf, 0);
        const row = std.mem.find(u8, buf[0..n], "reply row 001") orelse return error.TestExpectedReplyRow;
        const autowrap = std.mem.findLast(u8, buf[0..n], outside_prompt_terminal_sequence) orelse return error.TestExpectedPromptMode;
        try std.testing.expect(autowrap > row);
    }
}

fn pushFromWorker(runtime: *Runtime, pushed: *std.atomic.Value(bool)) void {
    runtime.pushText("worker line\n") catch return;
    pushed.store(true, .seq_cst);
}

test "two outside prompts at once take turns to stop the room task" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-two-prompts.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    }), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;
    // A frame the busy terminal took only part of starts the task.
    try runtime.pushText("reply row 001\n");
    try std.testing.expect(runtime.room_task != null);
    runtime.lock();
    tty.budget = std.math.maxInt(usize);
    runtime.unlock();

    const Prompts = struct {
        var first_inside: std.Io.Event = .unset;
        var second_started: std.Io.Event = .unset;
        var held_first: std.atomic.Value(bool) = .init(false);

        // The first prompt waits inside its stop until the second has begun
        // its own, then gives it room to come in too.
        fn holdFirst() void {
            if (held_first.swap(true, .acq_rel)) return;
            first_inside.set(io_mod.getIo());
            second_started.waitUncancelable(io_mod.getIo());
            // A yield that fails only gives the second prompt less time to
            // come in; the count below still says whether it did.
            for (0..20_000) |_| std.Thread.yield() catch {};
        }

        fn ask(presentation: *Runtime) void {
            presentation.beginOutsidePrompt() catch return;
            presentation.endOutsidePrompt();
        }

        fn askSecond(presentation: *Runtime) void {
            second_started.set(io_mod.getIo());
            ask(presentation);
        }
    };
    test_room_stops_most.store(0, .release);
    test_in_room_stop = Prompts.holdFirst;
    defer test_in_room_stop = null;

    const first = try std.Thread.spawn(.{}, Prompts.ask, .{&runtime});
    Prompts.first_inside.waitUncancelable(io_mod.getIo());
    const second = try std.Thread.spawn(.{}, Prompts.askSecond, .{&runtime});
    first.join();
    second.join();
    try std.testing.expectEqual(@as(u32, 1), test_room_stops_most.load(.acquire));
    try std.testing.expect(runtime.room_task == null);
}

fn roomTestLayout() types.Layout {
    return zeroFooterLayout(.{
        .rows = 12,
        .cols = 48,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    });
}

fn roomTestTimeout() std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(10_000), .clock = .awake } };
}

/// No room task starts on `runtime`, as while a caller waits for the terminal
/// itself.
fn keepRoomTasksOff(runtime: *Runtime) void {
    runtime.lock();
    defer runtime.unlock();
    runtime.takers += 1;
}

test "many outside prompts at once, while the room task runs, take turns to stop it and never write beside it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-many-prompts.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output };
    runtime.shell.test_tty = &tty;

    const Prompts = struct {
        fn ask(presentation: *Runtime, rounds: usize) void {
            for (0..rounds) |_| {
                presentation.beginOutsidePrompt() catch return;
                presentation.endOutsidePrompt();
            }
        }
    };
    test_room_stops_most.store(0, .release);
    for (0..40) |round| {
        // A frame the busy terminal takes only part of starts the task, and
        // the terminal reads again as the prompts come.
        runtime.lock();
        tty.budget = 20;
        runtime.unlock();
        var line_buf: [32]u8 = undefined;
        try runtime.pushText(try std.mem.print(&line_buf, "reply row {d:0>3}\n", .{round}));
        runtime.lock();
        tty.budget = std.math.maxInt(usize);
        runtime.unlock();
        var threads: [3]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Prompts.ask, .{ &runtime, 2 });
        for (threads) |thread| thread.join();
    }
    try std.testing.expect(test_room_stops_most.load(.acquire) <= 1);
    try std.testing.expect(runtime.room_task == null);
}

test "a push that comes while the room task ends after its last step gets a task that sends it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-room-exit.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;

    const Exit = struct {
        var tty_ptr: *transcript_io.TestTty = undefined;
        var pushed: std.atomic.Value(bool) = .init(false);
        var later_end: std.Io.Event = .unset;

        // At the first task's end, after its last step, a push comes that
        // the busy terminal takes only part of; then the terminal reads
        // again. Any later task's end says it sent the rest.
        fn atExit(presentation: *Runtime) void {
            if (pushed.swap(true, .acq_rel)) {
                later_end.set(io_mod.getIo());
                return;
            }
            presentation.lock();
            tty_ptr.budget = 20;
            presentation.unlock();
            presentation.pushText("reply row 002, longer than the terminal takes\n") catch return;
            presentation.lock();
            tty_ptr.budget = std.math.maxInt(usize);
            presentation.unlock();
        }
    };
    Exit.tty_ptr = &tty;
    test_at_room_exit = Exit.atExit;
    defer test_at_room_exit = null;

    try runtime.pushText("reply row 001\n");
    runtime.lock();
    tty.budget = std.math.maxInt(usize);
    runtime.unlock();
    Exit.later_end.waitTimeout(io_mod.getIo(), roomTestTimeout()) catch return error.TestPushLeftWithoutTask;
    runtime.lock();
    defer runtime.unlock();
    try std.testing.expect(runtime.shell.owedOutputHandle() == null);
}

test "two room tasks that end in a row before any taker are each awaited once, the first when the second retires" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-room-retired.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;

    const Exits = struct {
        var tty_ptr: *transcript_io.TestTty = undefined;
        var ends: std.atomic.Value(u32) = .init(0);
        var third_end: std.Io.Event = .unset;

        // At each of the first two tasks' ends a push comes that the busy
        // terminal takes only part of, then it reads again; the third end
        // is the last.
        fn atExit(presentation: *Runtime) void {
            const end = ends.fetchAdd(1, .acq_rel) + 1;
            if (end >= 3) {
                third_end.set(io_mod.getIo());
                return;
            }
            presentation.lock();
            tty_ptr.budget = 20;
            presentation.unlock();
            presentation.pushText("one more reply row, longer than the terminal takes\n") catch return;
            presentation.lock();
            tty_ptr.budget = std.math.maxInt(usize);
            presentation.unlock();
        }
    };
    Exits.tty_ptr = &tty;
    test_at_room_exit = Exits.atExit;
    defer test_at_room_exit = null;

    try runtime.pushText("reply row 001\n");
    runtime.lock();
    tty.budget = std.math.maxInt(usize);
    runtime.unlock();
    Exits.third_end.waitTimeout(io_mod.getIo(), roomTestTimeout()) catch return error.TestRoomTaskMissing;
    runtime.lock();
    defer runtime.unlock();
    // The second task waits in the slot, the first was awaited when it came,
    // and teardown awaits the rest.
    try std.testing.expect(runtime.room_retired != null);
    try std.testing.expect(runtime.shell.owedOutputHandle() == null);
}

test "a Ctrl+C while the room task waits for the terminal ends it before it sends more" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-room-cancel.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    defer clearStopWaiting();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;

    const Cancel = struct {
        var tty_ptr: *transcript_io.TestTty = undefined;
        var ended: std.Io.Event = .unset;

        // The Ctrl+C came before the wake that ends the wait, and the
        // terminal reads again right then.
        fn atWoken(_: *Runtime) void {
            giveback.stop_waiting.store(true, .release);
            tty_ptr.budget = std.math.maxInt(usize);
        }

        fn atExit(_: *Runtime) void {
            ended.set(io_mod.getIo());
        }
    };
    Cancel.tty_ptr = &tty;
    test_at_room_woken = Cancel.atWoken;
    defer test_at_room_woken = null;
    test_at_room_exit = Cancel.atExit;
    defer test_at_room_exit = null;

    try runtime.pushText("reply row 001\n");
    try std.testing.expect(runtime.room_task != null);
    runtime.wake();
    Cancel.ended.waitTimeout(io_mod.getIo(), roomTestTimeout()) catch return error.TestRoomTaskKeptRunning;
    // Nothing went out after the Ctrl+C.
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), tty.budget);
}

test "a Ctrl+C while finish waits for the terminal sends nothing more of the reply" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-wait-cancel.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    defer clearStopWaiting();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;
    keepRoomTasksOff(&runtime);

    const Cancel = struct {
        var tty_ptr: *transcript_io.TestTty = undefined;

        fn atWoken(_: *Runtime) void {
            giveback.stop_waiting.store(true, .release);
            tty_ptr.budget = std.math.maxInt(usize);
        }
    };
    Cancel.tty_ptr = &tty;
    test_at_wait_woken = Cancel.atWoken;
    defer test_at_wait_woken = null;

    try runtime.pushText("reply row 001\n");
    // The wake waits in the pipe, so finish's wait for the terminal ends on it.
    runtime.wake();
    try runtime.finish();
    var buf: [8192]u8 = undefined;
    const n = try output.readPositionalAll(io_mod.getIo(), &buf, 0);
    try std.testing.expect(std.mem.find(u8, buf[0..n], "reply row 001") == null);
}

test "after a Ctrl+C, finish sends no last frame when the terminal has room again, only the restore bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-cancel-then-room.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    defer clearStopWaiting();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;
    keepRoomTasksOff(&runtime);

    // The busy terminal takes part of the reply's frame and owes the rest.
    try runtime.pushText("reply row 001\n");
    try std.testing.expect(runtime.shell.hasOwedFrameBytes());
    var buf: [8192]u8 = undefined;
    const before = try output.readPositionalAll(io_mod.getIo(), &buf, 0);

    // A Ctrl+C, then the terminal reads again before finish.
    giveback.stop_waiting.store(true, .release);
    tty.budget = std.math.maxInt(usize);
    const colors = if (runtime.shell.shadow_vt) |shadow|
        ui_terminal.themeColorsResetSequence(shadow.default_foreground != null, shadow.default_background != null)
    else
        "";
    try runtime.finish();

    const after = try output.readPositionalAll(io_mod.getIo(), &buf, 0);
    var expected_buf: [256]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "\x18{s}{s}", .{ colors, restore_terminal_sequence });
    try std.testing.expectEqualStrings(expected, buf[before..after]);
}

test "a Ctrl+Z while a taker stops the room task puts the terminal back and restarts below" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-stop-suspend.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;

    const Suspend = struct {
        var tty_ptr: *transcript_io.TestTty = undefined;

        // What the suspend handler does, with no lock: the give-back, then
        // the mark of a resume.
        fn duringStop() void {
            giveBackTerminal();
            giveback.resumed.store(true, .release);
        }

        // The task no longer touches the terminal here.
        fn atExit(_: *Runtime) void {
            tty_ptr.budget = std.math.maxInt(usize);
        }
    };
    Suspend.tty_ptr = &tty;
    test_in_room_stop = Suspend.duringStop;
    defer test_in_room_stop = null;
    test_at_room_exit = Suspend.atExit;
    defer test_at_room_exit = null;

    try runtime.pushText("reply row 001\n");
    try std.testing.expect(runtime.room_task != null);
    try runtime.finish();
    try std.testing.expect(runtime.restarted_below_prompt);
    try std.testing.expect(!giveback.resumed.load(.acquire));
}

test "a push while teardown stops the room task starts no task, and none outlives teardown" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-teardown-push.log", .{ .read = true });
    defer output.close(io_mod.getIo());
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, roomTestLayout(), .{ .row = 1, .col = 1 }, true);
    var torn_down = false;
    defer if (!torn_down) runtime.deinit();
    // The terminal takes part of the first frame and then nothing, so the
    // task runs until teardown stops it.
    var tty = transcript_io.TestTty{ .file = output, .budget = 20 };
    runtime.shell.test_tty = &tty;

    const Teardown = struct {
        var presentation: *Runtime = undefined;
        var pushed: bool = false;
        var still_stopping: bool = false;
        var task_kept: bool = false;

        // Teardown awaits the task here with the lock released, and a push
        // comes.
        fn duringStop() void {
            pushed = if (presentation.pushText("reply row 002\n")) true else |_| false;
            presentation.lock();
            defer presentation.unlock();
            still_stopping = presentation.room == .stopping;
            task_kept = presentation.room_task != null;
        }
    };
    Teardown.presentation = &runtime;
    test_in_room_stop = Teardown.duringStop;
    defer test_in_room_stop = null;

    try runtime.pushText("reply row 001\n");
    try std.testing.expect(runtime.room == .running);
    torn_down = true;
    runtime.deinit();
    try std.testing.expect(Teardown.pushed);
    try std.testing.expect(Teardown.still_stopping);
    try std.testing.expect(Teardown.task_kept);
    try std.testing.expect(runtime.room == .stopped);
    try std.testing.expect(runtime.room_task == null);
    try std.testing.expect(runtime.room_retired == null);
}

test "ask presentation maps closed TestPty EIO to TerminalHungUp and keeps open-file errors" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    var runtime = Runtime{
        .alloc = alloc,
        .shell = .{
            .stdout_file = slave,
            .sync_updates_enabled = false,
            .history_reset_uses_ris = false,
            .frame_presentation = .neutral,
            .layout = zeroFooterLayout(.{
                .rows = 12,
                .cols = 64,
                .content_bottom = 12,
                .divider_top_row = 12,
                .input_row = 12,
                .divider_bottom_row = 12,
                .hint_row = 12,
            }),
            .notebook = .{ .transcript_release = .{ .policy = .append_only } },
            .tail_last_line = .open,
        },
        .no_color = true,
    };
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectError(error.TerminalHungUp, runtime.writeTerminalBytes("abc"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "readonly.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminal_hangup.terminalGone(file.handle, error.InputOutput));
}

fn testOpenPastePipes() ![3][2]std.posix.fd_t {
    return .{
        try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }),
        try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }),
        try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }),
    };
}

fn closeOpenPastePipes(pipes: [3][2]std.posix.fd_t) void {
    for (pipes) |pipe| for (pipe) |fd| if (fd >= 0) {
        _ = std.c.close(fd);
    };
}

fn testNoticeText(notice_fd: std.posix.fd_t, out: []u8) []const u8 {
    var fds = [_]std.posix.pollfd{.{ .fd = notice_fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return "";
    if (ready == 0) return "";
    const n = std.c.read(notice_fd, out.ptr, out.len);
    return if (n > 0) out[0..@intCast(n)] else "";
}

test "an open paste at exit is read to its end marker however late its rest comes, and the wait says so once" {
    const pipes = try testOpenPastePipes();
    defer closeOpenPastePipes(pipes);
    const input = pipes[0];
    const notice = pipes[1];
    const wake = pipes[2];
    var marks: paste_marks.Tracker = .{};
    _ = marks.feedAll("\x1b[200~echo one\n");
    const Rest = struct {
        /// The paste's rest, after the wait began.
        fn write(write_fd: std.posix.fd_t, notice_fd: std.posix.fd_t) void {
            var fds = [_]std.posix.pollfd{.{ .fd = notice_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            // A failed or timed-out poll only acts sooner; the test's checks decide.
            _ = std.posix.poll(&fds, 5_000) catch {};
            // The end marker may be forged, so the line after it is read
            // to its end too.
            const rest = "echo two\n\x1b[201~\r";
            _ = std.c.write(write_fd, rest, rest.len);
        }
    };
    var writer = try std.Io.concurrent(io_mod.getIo(), Rest.write, .{ input[1], notice[0] });
    defer writer.await(io_mod.getIo());
    var stop = std.atomic.Value(bool).init(false);
    const result = readOpenPasteToEnd(input[0], &marks, false, wake[0], &stop, notice[1]);
    try std.testing.expectEqual(.ended, result.end);
    try std.testing.expect(result.waited);
    try std.testing.expect(!marks.inside);
    try std.testing.expectEqual(@as(usize, "echo two\n\x1b[201~\r".len), result.dropped);
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings(open_paste_notice, testNoticeText(notice[0], &text));
}

test "no open paste at exit reads nothing and says nothing" {
    const pipes = try testOpenPastePipes();
    defer closeOpenPastePipes(pipes);
    var marks: paste_marks.Tracker = .{};
    var stop = std.atomic.Value(bool).init(false);
    const result = readOpenPasteToEnd(pipes[0][0], &marks, false, pipes[2][0], &stop, pipes[1][1]);
    try std.testing.expectEqual(.ended, result.end);
    try std.testing.expect(!result.waited);
    try std.testing.expectEqual(@as(usize, 0), result.dropped);
    var text: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", testNoticeText(pipes[1][0], &text));
}

test "the end of the input ends the wait for an open paste at exit" {
    var pipes = try testOpenPastePipes();
    defer closeOpenPastePipes(pipes);
    var marks: paste_marks.Tracker = .{};
    _ = marks.feedAll("\x1b[200~echo one\n");
    _ = std.c.close(pipes[0][1]);
    pipes[0][1] = -1;
    var stop = std.atomic.Value(bool).init(false);
    const result = readOpenPasteToEnd(pipes[0][0], &marks, false, pipes[2][0], &stop, pipes[1][1]);
    try std.testing.expectEqual(.input_gone, result.end);
}

test "a terminal that hangs up ends the wait for an open paste at exit" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pipes = try testOpenPastePipes();
    defer closeOpenPastePipes(pipes);
    const pty = try test_pty.TestPty.open();
    defer test_pty.closeTestFd(pty.slave);
    var marks: paste_marks.Tracker = .{};
    _ = marks.feedAll("\x1b[200~echo one\n");
    // The terminal emulator goes away: its side of the terminal closes.
    test_pty.closeTestFd(pty.master);
    var stop = std.atomic.Value(bool).init(false);
    const result = readOpenPasteToEnd(pty.slave, &marks, false, pipes[2][0], &stop, pipes[1][1]);
    try std.testing.expectEqual(.input_gone, result.end);
}

test "a stop request wakes the wait for an open paste at exit at once" {
    const pipes = try testOpenPastePipes();
    defer closeOpenPastePipes(pipes);
    var marks: paste_marks.Tracker = .{};
    _ = marks.feedAll("\x1b[200~echo one\n");
    var stop = std.atomic.Value(bool).init(false);
    const Stop = struct {
        /// The Ctrl+C handler's two steps, after the wait began.
        fn send(flag: *std.atomic.Value(bool), wake_fd: std.posix.fd_t, notice_fd: std.posix.fd_t) void {
            var fds = [_]std.posix.pollfd{.{ .fd = notice_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            // A failed or timed-out poll only acts sooner; the test's checks decide.
            _ = std.posix.poll(&fds, 5_000) catch {};
            flag.store(true, .release);
            _ = std.c.write(wake_fd, "x", 1);
        }
    };
    var stopper = try std.Io.concurrent(io_mod.getIo(), Stop.send, .{ &stop, pipes[2][1], pipes[1][0] });
    defer stopper.await(io_mod.getIo());
    const result = readOpenPasteToEnd(pipes[0][0], &marks, false, pipes[2][0], &stop, pipes[1][1]);
    try std.testing.expectEqual(.stopped, result.end);
    try std.testing.expect(marks.inside);
}

test "ask presentation semantic text_and_tail commits and replaces tail in one frame without blanking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-text-and-tail.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    var runtime = try Runtime.initConfigured(
        alloc,
        .{ .model = "openai/gpt-5" },
        false,
        output,
        zeroFooterLayout(.{
            .rows = 12,
            .cols = 48,
            .content_bottom = 12,
            .divider_top_row = 12,
            .input_row = 12,
            .divider_bottom_row = 12,
            .hint_row = 12,
        }),
        .{ .row = 1, .col = 1 },
        true,
    );
    defer runtime.deinit();

    const sink = runtime.semanticSink();
    const initial_events = try alloc.alloc(assistant_presentation.Event, 1);
    initial_events[0] = .{ .text = try alloc.dupe(u8, "Line one\nLine two partial") };
    try sink.assistant_tail.?(sink.ctx, alloc, .{ .events = initial_events });

    const before_len = try output.length(io_mod.getIo());
    const next_events = try alloc.alloc(assistant_presentation.Event, 1);
    next_events[0] = .{ .text = try alloc.dupe(u8, "Line two complete\nLine three with enough words") };
    try sink.text_and_tail.?(sink.ctx, alloc, "Line one\n", .{ .events = next_events });

    const after_len = try output.length(io_mod.getIo());
    const delta_len: usize = @intCast(after_len - before_len);
    const delta = try alloc.alloc(u8, delta_len);
    defer alloc.free(delta);
    const n = try output.readPositionalAll(io_mod.getIo(), delta, before_len);
    // One atomic synchronized render (never an intermediate frame that erases Line two).
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, delta[0..n], "\x1b[?2026h"));

    const shadow = runtime.shell.shadow_vt orelse return error.TestExpectedShadowVt;
    var saw_one = false;
    var saw_two = false;
    var saw_three = false;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    for (1..13) |row| {
        buf.clearRetainingCapacity();
        try shadow.rowTextTrimmed(@intCast(row), &buf);
        if (std.mem.find(u8, buf.items, "Line one") != null) saw_one = true;
        if (std.mem.find(u8, buf.items, "Line two complete") != null) saw_two = true;
        if (std.mem.find(u8, buf.items, "Line three") != null) saw_three = true;
    }
    try std.testing.expect(saw_one and saw_two and saw_three);
}

test "ask presentation preserves collapse_tool_calls across restartBelow" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(std.testing.io, "ask-collapse.log", .{ .read = true });
    defer output.close(io_mod.getIo());

    const layout = zeroFooterLayout(.{
        .rows = 12,
        .cols = 60,
        .content_bottom = 12,
        .divider_top_row = 12,
        .input_row = 12,
        .divider_bottom_row = 12,
        .hint_row = 12,
    });
    var runtime = try Runtime.initConfigured(alloc, .{ .model = "openai/gpt-5" }, false, output, layout, .{ .row = 1, .col = 1 }, true);
    defer runtime.deinit();

    runtime.setCollapseToolCalls(true);
    try runtime.restartBelow(layout, .{ .row = 1, .col = 1 }, .{});
    try std.testing.expect(runtime.shell.collapse_tool_calls);

    // In collapsed mode, a held running phase with zero active tools displays .thinking.
    try runtime.showTurnPhase(.running);
    try runtime.showTurnPhase(.working);
    try std.testing.expectEqual(ActivityRow.thinking, runtime.activity_row);
}
