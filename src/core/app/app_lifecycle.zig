const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const credentials = @import("../auth/credentials.zig");
const host = @import("../hosts/host.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const closer = @import("../agent/runtime/closer.zig");
const mcp_host = @import("../mcp_host/host.zig");
const close_latch = @import("../shared/close_latch.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shared_theme = @import("../shared/theme.zig");
const signal_disposition = @import("../shared/signal_disposition.zig");
const job_stop = @import("../shared/job_stop.zig");
const text_utils = @import("../shared/text_utils.zig");
const themes = @import("../themes/themes.zig");
const record_tape = @import("../workspace/record_tape.zig");
const types = @import("../shared/types.zig");
const startup_state = @import("../config/startup_state.zig");
const ui_render = @import("../../ui/render.zig");
const transcript_presentation = @import("../output/transcript_presentation.zig");
const resize_runtime = @import("../../ui/resize_runtime.zig");
const shell_runtime = @import("../../ui/shell_runtime.zig");
const test_pty = @import("../shared/test_pty.zig");
const ui_terminal = @import("../../ui/terminal/terminal.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const terminal_progress = @import("../../ui/terminal/terminal_progress.zig");
const terminal_diff = @import("../../ui/render_engine/terminal_diff.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");

pub const CloseTrace = @import("../session/session_adapter.zig").CloseTrace;
const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const CursorPosition = shell_runtime.CursorPosition;
const TerminalState = shell_runtime.TerminalState;
const launch_cursor = shell_runtime.launch_cursor;
const LaunchCursor = launch_cursor.LaunchCursor;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
pub const ResizeHandler = shell_runtime.ResizeHandler;

/// Compile-time terminal restoration for one async-signal-safe `write(2)` call
/// (used only when the main event loop cannot run normal exit presentation).
/// Pops the Kitty keyboard stack BEFORE leaving the alternate screen so split
/// alt-screen stacks (Ghostty/Kitty) never leak `kitty_alt=[1]`, wraps DECOM
/// reset (`\x1b[?6l`) in DECSC/DECRC (`\x1b7...\x1b8`) so tmux/shell cursor
/// position is preserved without homing to row 1, resets terminal modes, colors,
/// title, and program status, and ends with a newline before the shell prompt.
const abnormal_exit_restore_head = "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>";
const abnormal_exit_restore_tail = "\x1b[?7h\x1b[4l\x1b7\x1b[?6l\x1b8\x1b[0m\x1b[?25h\x1b[?2031l\x1b[?2004l" ++ ui_terminal.foreground_reset_sequence ++ ui_terminal.background_reset_sequence ++ ui_render.terminal_title_clear_sequence ++ program_status.clear_sequence;
const abnormal_exit_restore = abnormal_exit_restore_head ++ "\x1b[<u\x1b[?1049l" ++ abnormal_exit_restore_tail ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m\n";
const progress_abnormal_exit_restore = abnormal_exit_restore_head ++ "\x1b[<u\x1b[?1049l" ++ abnormal_exit_restore_tail ++ terminal_progress.clear_sequence ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m\n";
const tmux_abnormal_exit_restore = abnormal_exit_restore_head ++ "\x1b[?1049l" ++ abnormal_exit_restore_tail ++ "\x1b[>4;0m\n";
const normal_exit_mode_restore = ui_terminal.theme_notification_disable_sequence ++ "\x1b[?2026l\x1b[?1000l\x1b[?1002l\x1b[?1004l\x1b[?1006l\x1b[?1l\x1b>\x1b[4l\x1b[?6l\x1b[?2004l" ++ ui_terminal.foreground_reset_sequence ++ ui_terminal.background_reset_sequence;
const normal_exit_restore_prefix = normal_exit_mode_restore ++ program_status.clear_sequence;
const normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const progress_normal_exit_restore = normal_exit_restore_prefix ++ terminal_progress.clear_sequence ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const tmux_normal_exit_restore = normal_exit_restore_prefix ++ "\x1b[>4;0m";
/// The normal exit's restore, but the root status record stays for the next
/// fx that an update restart starts (`ExitRecords.keep_root`).
const restart_exit_restore_prefix = normal_exit_mode_restore ++ program_status.subagent_records_clear_sequence;
const restart_exit_restore = restart_exit_restore_prefix ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const progress_restart_exit_restore = restart_exit_restore_prefix ++ terminal_progress.clear_sequence ++ "\x1b[?5522l\x1b[<u\x1b[>4;0m";
const tmux_restart_exit_restore = restart_exit_restore_prefix ++ "\x1b[>4;0m";
const alternate_mouse_tracking_enter = "\x1b[?1000h\x1b[?1006h";

/// Original handlers, written at bootstrap and restored at shutdown. Null
/// for a signal the install left ignored. Signal context never mutates them.
var old_sigterm_action: ?std.posix.Sigaction = null;
var old_sighup_action: ?std.posix.Sigaction = null;
/// From the install to the uninstall, which claims the end of fx even when
/// SIGINT alone has the close handler.
var close_handlers_installed = false;

/// Active abnormal-exit restore sequence selected by `installAbnormalExitHandlersWithProgress`.
/// Published with `.release` after `found_termios` and `terminal_given_back` are set.
const RestoreMode = enum(u8) { disarmed, normal, progress, tmux };
var restore_mode: std.atomic.Value(RestoreMode) = .init(.disarmed);

/// Set once the exit gave the terminal back, so neither a cut nor a close
/// signal during the exit restores it a second time.
var terminal_given_back: std.atomic.Value(bool) = .init(false);

/// What an exit leaves of fx's program status records in the terminal.
pub const ExitRecords = enum {
    /// fx quits, so every record goes.
    clear_all,
    /// An update restart replaces this process with the next fx, which takes
    /// over the root record. The subagent records go, since the next fx holds
    /// none. An end of the exit that does not start the next fx clears the
    /// root record too (`takeKeptStatusRecord`).
    keep_root,
};

/// Set once the exit gave the terminal back with the root status record kept
/// for the next fx.
var status_record_kept: std.atomic.Value(bool) = .init(false);

/// True once, when the exit kept the root status record for the next fx of an
/// update restart: the caller's end of the exit starts no next fx, so fx quits
/// and writes `program_status.clear_sequence`. Async-signal-safe.
pub fn takeKeptStatusRecord() bool {
    return status_record_kept.swap(false, .acq_rel);
}

fn clearKeptStatusRecordForCut() void {
    // Nothing is left to tell when this write fails.
    if (takeKeptStatusRecord()) writeExitScreen(program_status.clear_sequence);
}

/// Test-only: an exit kept the root status record, as an update restart's does.
pub fn keepStatusRecordForTest() void {
    if (comptime !builtin.is_test) @compileError("keepStatusRecordForTest is test-only");
    status_record_kept.store(true, .seq_cst);
}

/// The exit's last words, kept as the exit learns them so a cut can write
/// them from the closer thread or a signal handler: the notices no frame
/// showed (`OwedNotices`), the line that counts the prompts the exit dropped
/// before they started, then the resume line.
var cut_owed_notices: [owed_notices_max_bytes]u8 = undefined;
var cut_owed_notices_len: std.atomic.Value(usize) = .init(0);
var cut_unsent_line: [exit_prompts_line_max_bytes]u8 = undefined;
var cut_unsent_line_len: std.atomic.Value(usize) = .init(0);
var cut_resume_line: [512]u8 = undefined;
var cut_resume_line_len: std.atomic.Value(usize) = .init(0);

/// Set by `beginExit`. Only an exit that began writes its last words once:
/// a host that never began one, as the unit tests' apps, writes its own.
var exit_began: std.atomic.Value(bool) = .init(false);

/// Only the first of the normal exit, a cut, or a signal writes the final lines.
var exit_lines_taken: std.atomic.Value(bool) = .init(false);

/// The tty mode fx found at startup. Written once, before the close handlers
/// are installed, and only read by them after that.
var found_termios: ?std.posix.termios = null;

/// Puts back the tty mode fx found at startup. It runs in signal context, so it
/// uses the raw call, whose result cannot be reported from there, and TCSANOW,
/// which does not wait for queued output the way DRAIN and FLUSH do.
/// `tests/tla/tui_close/TuiClose.tla` `TtyRestored` pins this restore.
fn restoreFoundTty(fd: std.posix.fd_t) void {
    const found = found_termios orelse return;
    if (comptime builtin.target.os.tag == .linux) {
        while (std.os.linux.errno(std.os.linux.tcsetattr(fd, .NOW, &found)) == .INTR) {}
    } else {
        while (std.posix.errno(std.c.tcsetattr(fd, .NOW, &found)) == .INTR) {}
    }
}

extern "c" fn tcgetpgrp(fd: std.posix.fd_t) std.posix.pid_t;
extern "c" fn getpgrp() std.posix.pid_t;

/// Restores the interactive tty mode and screen at most once when held by the
/// foreground process group. Async-signal-safe: atomics, `tcgetpgrp(3)`,
/// `sigprocmask(2)`, `tcsetattr(3)` with `TCSANOW`, and `write(2)`.
pub fn restoreTerminalForCrash() void {
    if (comptime !shell_runtime.supports_resize_signal) return;
    const seq: []const u8 = switch (restore_mode.load(.acquire)) {
        .disarmed => return,
        .normal => abnormal_exit_restore,
        .progress => progress_abnormal_exit_restore,
        .tmux => tmux_abnormal_exit_restore,
    };
    const fg = tcgetpgrp(std.posix.STDIN_FILENO);
    if (fg > 0 and fg != getpgrp()) return;
    if (terminal_given_back.swap(true, .acq_rel)) return;
    var set = std.posix.sigemptyset();
    std.posix.sigaddset(&set, .TTOU);
    var old: std.posix.sigset_t = undefined;
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &set, &old);
    defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &old, null);
    restoreFoundTty(std.posix.STDIN_FILENO);
    writeExitScreen(seq);
}

/// Kills every child a signal stops, fx's runs in flight and the hook groups
/// among them, restores terminal state, installs the default disposition,
/// and re-raises. A terminal is left to its launcher's watchdog, which ends
/// the shell's group once fx's end closes its pipe. The closer reaches this
/// too, so the TUI's close path stops hook groups as well (RULES D7). Must remain
/// async-signal-safe: only `kill(2)`, `tcsetattr(3)`, `write(2)`,
/// `sigaction(2)`, and `raise(3)`.
fn abnormalExitHandlerWithRestore(comptime restore: []const u8, sig: std.posix.SIG) void {
    // A sign-in helper or git runs in a group of its own, so the terminal's
    // signal never reached it (`tests/tla/process_group/ProcessGroup.tla`
    // `NoGroupAfterEnd`). The closer has already stopped them in its pass.
    process_group.killLive();
    // The exit already gave the terminal back, as a third Ctrl+C during the
    // exit finds it: the restore again would move the shell's cursor.
    if (!terminal_given_back.swap(true, .acq_rel)) {
        restoreFoundTty(std.posix.STDIN_FILENO);
        // Signal context cannot recover from a failed async-signal-safe write.
        _ = std.c.write(
            std.posix.STDOUT_FILENO,
            restore.ptr,
            restore.len,
        );
    }
    // A close signal after the exit kept its last words, such as one after
    // its own end claimed the exit, still says them.
    writeExitLines();

    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

fn abnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(abnormal_exit_restore, sig);
}

fn progressAbnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(progress_abnormal_exit_restore, sig);
}

fn tmuxAbnormalExitHandler(sig: std.posix.SIG) callconv(.c) void {
    abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, sig);
}

/// A terminal that hangs up is a closed window too, and fx often sees the
/// hang-up before SIGHUP. With any agent's turn running, main's, another
/// instance's, or a subagent's, fx closes here as the closer does: it saves
/// every request in flight marked clean and ends by SIGHUP. Each turn stays
/// open, and the next launch resumes main's and each instance's turn
/// (`tests/tla/recovery/Resume.tla` Close, `tests/tla/tui_close/HangupClose.tla`
/// RunningResumes); a subagent's work ends interrupted, and its report goes to
/// main. A graceful shutdown would cancel those turns as Esc does, and nothing
/// would send them again.
/// Returns only when no turn is running.
pub fn closeOnHangup(turn_running: bool) void {
    if (!turn_running) {
        // The exit that follows keeps this deadline (`closer.beginExit`).
        _ = close_latch.setEndDeadline(closer.waitsEndFrom(io_mod.awakeMilliTimestamp()));
        // The terminal's hang-up never reached a sign-in helper, git, or a
        // hook in a group of its own, nor a terminal's job-control command,
        // and releasing the terminal next puts SIGHUP's default back. So the
        // close's own stop runs first: no child starts from here on, and every
        // one stops by how it stops, terminals included
        // (`tests/tla/process_group/ProcessGroup.tla` HangupStop,
        // `tests/tla/recovery/HeadlessClose.tla` StopsByKind).
        closer.stopEveryChild();
        return;
    }
    // The window's SIGHUP often comes with the hang-up. Only one of the two
    // closes: when the signal came first, its closer ends fx.
    closer.claimClose();
    const saved = closer.saveAndStop();
    debug_trace.logf("app", "event=closing cause=hangup records_saved={d} turn=left_open", .{saved});
    if (io_mod.getenv("TMUX") != null) {
        abnormalExitHandlerWithRestore(tmux_abnormal_exit_restore, std.posix.SIG.HUP);
    } else if (terminal_progress.supported()) {
        abnormalExitHandlerWithRestore(progress_abnormal_exit_restore, std.posix.SIG.HUP);
    } else {
        abnormalExitHandlerWithRestore(abnormal_exit_restore, std.posix.SIG.HUP);
    }
    // SIGHUP is blocked in this thread: end at once, with the status it
    // gives, as a death by SIGHUP would.
    std.c._exit(closer.signal_exit_base + @as(c_int, @intCast(@backingInt(std.posix.SIG.HUP))));
}

/// Installs handlers for SIGINT, SIGTERM, and SIGHUP, so an externally ended
/// fx saves the request in flight and restores the tty and the screen before
/// dying. Raw mode turns the terminal's own Ctrl-C into a key, so a SIGINT
/// here comes from outside. Called before raw mode turns on, with the tty
/// mode fx found at startup. A signal that fx's parent ignored stays ignored
/// (`signal_disposition.zig`).
fn installAbnormalExitHandlersWithProgress(
    tmux: ?[]const u8,
    progress_enabled: bool,
    found: std.posix.termios,
) void {
    if (!shell_runtime.supports_resize_signal) return;
    found_termios = found;

    // SIGINT, SIGTERM, and SIGHUP close fx through the closer: it saves
    // every request in flight marked clean, then this restore re-raises
    // (`closer.zig`). Without the closer, the restore runs as the handler.
    const finish: closer.Finish = if (tmux != null)
        tmuxAbnormalExitHandler
    else if (progress_enabled)
        progressAbnormalExitHandler
    else
        abnormalExitHandler;
    terminal_given_back.store(false, .release);
    restore_mode.store(if (tmux != null) .tmux else if (progress_enabled) .progress else .normal, .release);
    // Every close and cut asks the MCP servers to end before it kills them.
    closer.setSignalChildren(mcp_host.signalServersForExit, mcp_host.serversLeftForExit);
    const handler: std.posix.Sigaction.handler_fn = if (closer.start(finish)) closer.handler else finish;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };

    old_sigterm_action = signal_disposition.installUnlessIgnored(std.posix.SIG.TERM, &act);
    old_sighup_action = signal_disposition.installUnlessIgnored(std.posix.SIG.HUP, &act);
    // The uninstall never puts SIGINT's old action back.
    _ = signal_disposition.installUnlessIgnored(std.posix.SIG.INT, &act);
    close_handlers_installed = true;
}

/// Prepared before shutdown. The closer cannot borrow the app or wait on an allocator.
pub const DeadlineRestart = struct {
    argv: [:null]const ?[*:0]const u8,
    envp: [:null]const ?[*:0]const u8,
    keep_fd: ?i32,
    replace: *const fn (*const DeadlineRestart) void,
};

pub const RestartPlan = union(enum) { none, unavailable, ready: DeadlineRestart };

// Published with the exit finish in closer.beginExit. Only the deadline winner reads it.
var deadline_restart: RestartPlan = .none;
var exit_save_failed: std.atomic.Value(bool) = .init(false);

pub fn noteExitSaveFailure() void {
    if (exit_began.load(.acquire)) exit_save_failed.store(true, .release);
}

/// The exit's last words, which every end of it writes: its own end, a cut,
/// and a close signal's handler.
const ExitLastWords = struct {
    /// The notices no frame showed yet, one a line (`OwedNotices.take`).
    owed_notices: []const u8 = "",
    /// The prompts the exit drops that no session keeps (RULES D9).
    dropped_prompts: ExitPrompts,
    /// The resume line the exit's close prints, in fx's own theme, or null
    /// when it prints none.
    resume_line: ?[]const u8,
    restart: RestartPlan = .none,
};

/// Begins the app's own exit (`closer.beginExit`): from here one deadline
/// bounds it, and past it, or on a close signal such as a third Ctrl+C, the
/// closer cuts it, saves and stops, and ends fx with the exit's last words.
/// The words are a fact of the exit's start, so they are kept before the
/// closer can see the exit: a cut at once after it still writes them
/// (`tests/tla/tui_close/TuiClose.tla` LastWords).
pub fn beginExit(words: ExitLastWords) void {
    deadline_restart = words.restart;
    keepExitOwedNotices(words.owed_notices);
    noteExitUnsentPrompts(words.dropped_prompts);
    if (words.resume_line) |line| keepExitResumeLine(line);
    exit_began.store(true, .release);
    closer.beginExit(exitCutFinish);
}

/// Room for the notices an exit can still owe, with the line that counts the ones left out.
pub const owed_notices_max_bytes = 2048;
const owed_left_out_room = 64;

/// The notices written to the transcript on screen that no frame of that transcript has shown, so the person has
/// not seen them, in the order written. A notice is owed only when it went to the transcript the person was looking
/// at: a hidden agent's notice stays in that agent's transcript, and is owed to no one (`App.writeDomainNotice`). Each
/// keeps its agent's screen, and a frame that paints a transcript clears only that agent's (`painted`): a switch to
/// another agent before a frame leaves them owed. An agent that closes leaves its own for the exit (`closed`): no frame
/// can show them any more, and a session log keeps no such notice, so the exit is the one place left to show them. The
/// exit writes the ones left first among its last words, so an input pass that writes a notice and then ends fx, such
/// as a second `/close` right after the first, does not lose it (RULES D9).
pub const OwedNotices = struct {
    const max_entries = 64;
    /// The closing reset for a body with a style of its own, so none reaches the lines after it.
    const style_reset = "\x1b[0m";
    /// The screen of the notices that agents left when they closed. No agent has it, since screens count up from 0, so
    /// no paint clears them, and only the exit writes them.
    const closed_screen = std.math.maxInt(u64);

    /// A kept notice's bytes in `bytes`, with its newline.
    const Entry = struct { screen: u64, start: u16, len: u16 };
    /// The notices of `screen` that were left out: one did not fit, or came after one that did not.
    const LeftOut = struct { screen: u64, count: u32 };

    bytes: [owed_notices_max_bytes]u8 = undefined,
    used: usize = 0,
    entries: [max_entries]Entry = undefined,
    count: usize = 0,
    /// The exit only counts left-out notices, so their order does not matter and each screen keeps one count, which
    /// its paint clears. A notice is kept only while none is left out, so none is written ahead of one that was not.
    left_out: [max_entries]LeftOut = undefined,
    left_out_len: usize = 0,
    /// Left-out notices that no paint can clear, so they are counted until the exit and never dropped: those past
    /// `max_entries` screens with left-out notices of their own, which no paint can tell apart, and those of an agent
    /// that closed.
    left_out_until_exit: usize = 0,
    /// `take`'s copy, so a notice noted after it never writes into the text it returned.
    taken: [owed_notices_max_bytes]u8 = undefined,

    /// A notice `body` went to the transcript of the agent on screen `screen`.
    pub fn note(self: *OwedNotices, screen: u64, body: []const u8) void {
        std.debug.assert(screen != closed_screen);
        if (body.len == 0) return;
        const reset: []const u8 = if (std.mem.findScalar(u8, body, 0x1b) != null) style_reset else "";
        const size = body.len + reset.len + 1;
        if (self.leftOut() or self.count == max_entries or size > owed_notices_max_bytes - owed_left_out_room - self.used) {
            self.noteLeftOut(screen);
            return;
        }
        self.entries[self.count] = .{ .screen = screen, .start = @intCast(self.used), .len = @intCast(size) };
        self.count += 1;
        const line = self.bytes[self.used..][0..size];
        @memcpy(line[0..body.len], body);
        @memcpy(line[body.len..][0..reset.len], reset);
        line[size - 1] = '\n';
        self.used += size;
    }

    fn noteLeftOut(self: *OwedNotices, screen: u64) void {
        for (self.left_out[0..self.left_out_len]) |*left| {
            if (left.screen != screen) continue;
            left.count += 1;
            return;
        }
        if (self.left_out_len == max_entries) {
            self.left_out_until_exit += 1;
            return;
        }
        self.left_out[self.left_out_len] = .{ .screen = screen, .count = 1 };
        self.left_out_len += 1;
    }

    /// A frame painted the transcript of the agent on screen `screen`, and that agent's notices with it.
    pub fn painted(self: *OwedNotices, screen: u64) void {
        std.debug.assert(screen != closed_screen);
        var kept: usize = 0;
        var used: usize = 0;
        for (self.entries[0..self.count]) |entry| {
            if (entry.screen == screen) continue;
            @memmove(self.bytes[used..][0..entry.len], self.bytes[entry.start..][0..entry.len]);
            self.entries[kept] = .{ .screen = entry.screen, .start = @intCast(used), .len = entry.len };
            used += entry.len;
            kept += 1;
        }
        self.count = kept;
        self.used = used;
        var left_kept: usize = 0;
        for (self.left_out[0..self.left_out_len]) |left| {
            if (left.screen == screen) continue;
            self.left_out[left_kept] = left;
            left_kept += 1;
        }
        self.left_out_len = left_kept;
    }

    /// The agent on screen `screen` closed, and its transcript with it, before a frame showed the notices it owed.
    /// The person was looking at that screen when each was written, so they stay owed for the exit alone, in the order
    /// written, and no paint clears them now. Its left-out notices are counted until the exit, which frees its slot
    /// for another screen's count.
    pub fn closed(self: *OwedNotices, screen: u64) void {
        std.debug.assert(screen != closed_screen);
        for (self.entries[0..self.count]) |*entry| {
            if (entry.screen == screen) entry.screen = closed_screen;
        }
        for (self.left_out[0..self.left_out_len], 0..) |left, index| {
            if (left.screen != screen) continue;
            self.left_out_until_exit += left.count;
            self.left_out[index] = self.left_out[self.left_out_len - 1];
            self.left_out_len -= 1;
            return;
        }
    }

    fn leftOut(self: *const OwedNotices) bool {
        return self.left_out_len > 0 or self.left_out_until_exit > 0;
    }

    /// The owed notices, one a line in the order written, and a line that counts the ones left out. The text is a
    /// copy, valid until the next `take`, and the list starts empty again.
    pub fn take(self: *OwedNotices) []const u8 {
        var left_out = self.left_out_until_exit;
        for (self.left_out[0..self.left_out_len]) |left| left_out += left.count;
        var end = self.used;
        @memcpy(self.taken[0..end], self.bytes[0..end]);
        if (left_out > 0) {
            // `note` keeps `owed_left_out_room` free for this line, which every count fits.
            var count_buf: [owed_left_out_room]u8 = undefined;
            const line = if (left_out == 1)
                "1 more notice was not shown.\n"
            else
                std.mem.print(&count_buf, "{d} more notices were not shown.\n", .{left_out}) catch "More notices were not shown.\n";
            @memcpy(self.taken[end..][0..line.len], line);
            end += line.len;
        }
        self.used = 0;
        self.count = 0;
        self.left_out_len = 0;
        self.left_out_until_exit = 0;
        return self.taken[0..end];
    }
};

fn keepExitOwedNotices(text: []const u8) void {
    const len = @min(text.len, cut_owed_notices.len);
    @memcpy(cut_owed_notices[0..len], text[0..len]);
    cut_owed_notices_len.store(len, .release);
}

/// The notices the exit kept (`OwedNotices`), for its own end to write first.
pub fn keptOwedNotices() []const u8 {
    return cut_owed_notices[0..cut_owed_notices_len.load(.acquire)];
}

/// Keeps the resume line that a cut of the exit writes as the exit would
/// have, once the exit gave the terminal back and fx's own theme styles it.
fn keepExitResumeLine(line: []const u8) void {
    const len = @min(line.len, cut_resume_line.len);
    @memcpy(cut_resume_line[0..len], line[0..len]);
    cut_resume_line_len.store(len, .release);
}

/// The exit gave the terminal back.
pub fn noteTerminalGivenBack() void {
    terminal_given_back.store(true, .release);
}

/// The prompts the exit drops, for the cut's notice.
fn noteExitUnsentPrompts(prompts: ExitPrompts) void {
    const line = unsentPromptsLine(&cut_unsent_line, prompts) orelse "";
    cut_unsent_line_len.store(line.len, .release);
}

/// Claims the exit's last words for its own end, which writes them itself.
/// Returns false when a cut or a close signal took them first. A host that
/// began no exit always writes its own.
pub fn claimExitLines() bool {
    if (!exit_began.load(.acquire)) return true;
    return !exit_lines_taken.swap(true, .acq_rel);
}

/// Test-only: forgets the exit's last words and their claim.
fn resetExitLinesForTest() void {
    if (comptime !builtin.is_test) @compileError("resetExitLinesForTest is test-only");
    exit_began.store(false, .seq_cst);
    exit_lines_taken.store(false, .seq_cst);
    deadline_restart = .none;
    exit_save_failed.store(false, .seq_cst);
    cut_owed_notices_len.store(0, .seq_cst);
    cut_unsent_line_len.store(0, .seq_cst);
    cut_resume_line_len.store(0, .seq_cst);
    status_record_kept.store(false, .seq_cst);
}

/// Writes the exit's last words that it kept, unless another took them.
/// Async-signal-safe: one atomic exchange and `write(2)`.
fn writeExitLines() void {
    if (exit_lines_taken.swap(true, .acq_rel)) return;
    writeExitNotices();
    writeExitResumeLine();
}

fn writeExitNotices() void {
    // Nothing is left to tell when these writes fail.
    const owed = keptOwedNotices();
    if (owed.len > 0) writeExitScreen(owed);
    const unsent_len = cut_unsent_line_len.load(.acquire);
    if (unsent_len > 0) writeExitScreen(cut_unsent_line[0..unsent_len]);
}

fn writeExitResumeLine() void {
    const resume_len = cut_resume_line_len.load(.acquire);
    if (resume_len > 0) writeExitScreen(cut_resume_line[0..resume_len]);
}

/// A cut can run in a signal handler. Nothing can report a failed write here.
fn writeExitScreen(bytes: []const u8) void {
    _ = std.c.write(std.posix.STDOUT_FILENO, bytes.ptr, bytes.len);
}

/// The prompts the person typed that the exit drops, by where they were, counted when the exit begins (RULES D9). A
/// queued prompt the session log keeps is not here: it comes back when its session is reopened.
pub const ExitPrompts = struct {
    /// Prompts that had not started, which no worker had.
    unsent: usize = 0,
    /// An instance's queued prompts that its session log does not keep, from an unsaved session or a failed write.
    unsaved: usize = 0,
    /// The subagents' queued prompts.
    subagent: usize = 0,
    /// An instance's prompts that a model request carried with no response byte back, so the provider may not have
    /// them, and that its session log does not keep.
    unconfirmed: usize = 0,
    /// The subagents' prompts that a model request carried with no response byte back.
    subagent_unconfirmed: usize = 0,

    fn any(self: ExitPrompts) bool {
        return self.unsent > 0 or self.unsaved > 0 or self.subagent > 0 or self.unconfirmed > 0 or self.subagent_unconfirmed > 0;
    }
};

/// Room for the longest line, with the largest count in each sentence.
pub const exit_prompts_line_max_bytes = 512;

/// The line that says which prompts the exit drops, one sentence for each group, written into `buffer`, or null
/// for none (RULES D9). Each sentence says what happens to its prompts, and only what is true for them.
pub fn unsentPromptsLine(buffer: []u8, prompts: ExitPrompts) ?[]const u8 {
    if (!prompts.any()) return null;
    var w = std.Io.Writer.fixed(buffer);
    writeExitPromptSentences(&w, prompts) catch return null;
    w.writeAll("\n") catch return null;
    return w.buffered();
}

fn writeExitPromptSentences(w: *std.Io.Writer, prompts: ExitPrompts) std.Io.Writer.Error!void {
    if (prompts.unsent == 1) {
        try w.writeAll("1 prompt had not started, so it was not sent.");
    } else if (prompts.unsent > 1) {
        try w.print("{d} prompts had not started, so they were not sent.", .{prompts.unsent});
    }
    if (prompts.unsaved > 0) {
        if (w.end > 0) try w.writeAll(" ");
        if (prompts.unsaved == 1) {
            try w.writeAll("1 queued prompt was not sent. It was not saved, so it cannot come back.");
        } else {
            try w.print("{d} queued prompts were not sent. They were not saved, so they cannot come back.", .{prompts.unsaved});
        }
    }
    try writeUnconfirmedSentence(w, prompts.unconfirmed);
    if (prompts.subagent > 0) {
        if (w.end > 0) try w.writeAll(" ");
        if (prompts.subagent == 1) {
            try w.writeAll("1 queued subagent prompt was not sent.");
        } else {
            try w.print("{d} queued subagent prompts were not sent.", .{prompts.subagent});
        }
    }
    try writeSubagentUnconfirmedSentence(w, prompts.subagent_unconfirmed);
}

/// Writes the sentence for `count` prompts of an instance that a model request carried with no response byte back,
/// which its session log does not keep, after a space when `w` holds a sentence already; nothing for none. The exit
/// line and a close's or a switch's notice share it.
pub fn writeUnconfirmedSentence(w: *std.Io.Writer, count: usize) std.Io.Writer.Error!void {
    if (count == 0) return;
    if (w.end > 0) try w.writeAll(" ");
    if (count == 1) {
        try w.writeAll("1 prompt may not have reached the model. It was not saved, so it cannot come back.");
    } else {
        try w.print("{d} prompts may not have reached the model. They were not saved, so they cannot come back.", .{count});
    }
}

/// As `writeUnconfirmedSentence`, for a subagent's prompts.
pub fn writeSubagentUnconfirmedSentence(w: *std.Io.Writer, count: usize) std.Io.Writer.Error!void {
    if (count == 0) return;
    if (w.end > 0) try w.writeAll(" ");
    if (count == 1) {
        try w.writeAll("1 subagent prompt may not have reached the model.");
    } else {
        try w.print("{d} subagent prompts may not have reached the model.", .{count});
    }
}

/// Formats and writes the resume handoff line once for a close-signal exit
/// handled by the main event loop (`presentCloseSignalExit`, RULES A4, UI-7.1).
/// Best-effort: a terminal that already hung up (`SIGHUP`) ignores write errors
/// and never blocks.
pub fn emitCloseSignalResumeLine(resume_line: ?[]const u8) void {
    if (resume_line) |line| keepExitResumeLine(line);
    writeExitLines();
}

/// Runs after the winning close saved and stopped the children. A signal is
/// a request to close, even when it interrupted an upgrade.
fn exitCutFinish(cause: closer.ExitCut) u8 {
    restoreTerminalForCrash();
    if (cause == .signal or deadline_restart == .none) {
        clearKeptStatusRecordForCut();
        writeExitLines();
        debug_trace.logf("shutdown", "exit_ready cause=cut", .{});
        return 0;
    }
    if (!claimExitLines()) return 1;
    writeExitNotices();
    if (deadline_restart == .ready and !exit_save_failed.load(.acquire)) {
        const restart = &deadline_restart.ready;
        debug_trace.logf("upgrade", "event=relaunch_after_deadline", .{});
        restart.replace(restart);
    } else {
        debug_trace.logf("upgrade", "event=relaunch_skipped reason=handoff_unavailable", .{});
    }
    clearKeptStatusRecordForCut();
    const message = "fx: update installed, but relaunch failed after shutdown timed out.\n";
    _ = std.c.write(std.posix.STDERR_FILENO, message.ptr, message.len);
    writeExitResumeLine();
    return 1;
}

/// Gives SIGTERM and SIGHUP back once the exit took its end. SIGINT keeps its
/// close handler: a Ctrl+C from here ends fx at once by the signal
/// (`closer.handler`, `tests/tla/tui_close/TuiClose.tla` KeyExit).
pub fn uninstallAbnormalExitHandlers() void {
    if (!shell_runtime.supports_resize_signal) return;
    if (!close_handlers_installed) return;
    restore_mode.store(.disarmed, .release);
    // fx ends next. A close signal that came first ends it instead, after its
    // save, and this waits for that (`closer.claimExit`).
    closer.claimExit();

    if (old_sigterm_action) |old| {
        std.posix.sigaction(std.posix.SIG.TERM, &old, null);
        old_sigterm_action = null;
    }
    if (old_sighup_action) |old| {
        std.posix.sigaction(std.posix.SIG.HUP, &old, null);
        old_sighup_action = null;
    }
    close_handlers_installed = false;
}

pub const BootstrapConfig = struct {
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    footer_rows: u16,
    /// Gets the launch cursor query and its answer
    /// (`shell_runtime.launch_cursor`); `finishLaunchViewport` reads the
    /// answer. Null sends no query.
    launch_cursor: ?*LaunchCursor = null,
    default_model: []const u8,
    default_agent_step_limit: usize,
    secret_store: host.SecretStore,
    auth_mode: credentials.AuthMode = .local,
    resize_handler: ResizeHandler,
    fx_version: []const u8 = "",
    /// Interactive launch `--provider` override; null keeps the configured provider.
    provider_override: ?model_provider.ProviderId = null,
    /// Interactive launch `--model`; stands in for a provider without a saved model.
    model_override: ?[]const u8 = null,
};

pub fn bootstrapInteractiveApp(cfg: BootstrapConfig) !startup_state.StartupState {
    try cfg.terminal.ensureInteractive();
    try cfg.terminal.captureOriginalTermios();

    cfg.shell.sync_updates_enabled = shell_runtime.detectSyncUpdatesEnabled(cfg.alloc);
    cfg.shell.history_reset_uses_ris = shell_runtime.detectHistoryResetUsesRis(cfg.alloc);
    cfg.shell.layout = minimalLayout();
    try cfg.shell.initBacking(cfg.alloc);
    // From here every byte fx writes to the terminal goes through the shell's
    // one writer, after the bytes a busy terminal is still owed.
    cfg.terminal.tty_writer = .{ .shell = cfg.shell, .metrics = cfg.metrics };

    var state = try startup_state.loadInteractiveStartupState(
        cfg.alloc,
        cfg.secret_store,
        cfg.default_model,
        cfg.default_agent_step_limit,
        cfg.auth_mode,
        cfg.provider_override,
        cfg.model_override,
    );
    errdefer state.deinit(cfg.alloc);

    state.credential_onboarding_skipped = cfg.auth_mode == .host_managed or startup_state.credentialOnboardingDisabled();

    errdefer shutdownInteractiveShell(
        cfg.terminal,
        cfg.shell,
        cfg.metrics,
        cfg.terminal_title,
    );

    installAbnormalExitHandlersWithProgress(
        io_mod.getenv("TMUX"),
        terminal_progress.supported(),
        cfg.terminal.original_termios,
    );
    try cfg.terminal.enableRawMode();
    cfg.terminal.installResizeSignal(cfg.resize_handler);
    cfg.shell.layout = try cfg.terminal.queryLayout(cfg.footer_rows);

    record_tape.configureFromEnv(
        cfg.alloc,
        cfg.shell.layout.cols,
        cfg.shell.layout.rows,
        cfg.fx_version,
    ) catch |err| {
        debug_trace.logf("record", "startup recording failed err={t}", .{err});
        return record_tape.startFailure(err);
    };

    // The shadow VT is load-bearing: frame commit diffs the target
    // surface against it and records the accepted terminal state.
    try cfg.shell.enableShadowVt(cfg.alloc);

    // Enable keyboard/paste protocol modes and disable autowrap for the
    // interactive session, before any query, so every key and paste the
    // terminal sends from here on comes in the form the input loop reads:
    // a paste typed while fx waits for the cursor answer comes bracketed,
    // not as keys whose line breaks press Enter. Shutdown restores each
    // mode.
    try enableInteractiveTerminalModes(cfg.shell, cfg.metrics, true);

    // Asked before theme detection and the session load, so the terminal
    // answers while fx does them; `finishLaunchViewport` reads the answer.
    if (cfg.launch_cursor) |launch| cfg.terminal.askLaunchCursor(launch) catch |err| {
        debug_trace.logf("render", "launch_cursor_query_failed err={t}", .{err});
    };

    const truecolor = ui_render.truecolorSupportedForValues(
        io_mod.getenv("COLORTERM"),
        io_mod.getenv("TERM_PROGRAM"),
    );
    ui_render.setTruecolorSupport(truecolor);
    // light, dark, and off pin their theme and skip the OSC 11 probe; fx
    // follows the terminal; any other value names a theme.
    const configured_theme = themes.configured(state.theme);
    const theme_value = configured_theme.value;
    const theme_origin = configured_theme.origin orelse .settings;
    switch (theme_value) {
        .light, .dark => {
            // Any configured pin locks live theme updates out.
            shared_theme.setSource(null, if (theme_value == .light) .light else .dark);
            ui_render.initTheme(theme_value == .light, null);
        },
        .off => {
            // The terminal's own colors look the same in either mode.
            shared_theme.setSource(null, .off);
            ui_render.applyTheme(shared_theme.off(false), null);
        },
        .named => |name| {
            shared_theme.setSource(name, .none);
            const probe = ui_render.beginLaunchThemeDetection(cfg.terminal);
            const detected = probe.detection;
            state.theme_background_probe_asked = probe.probe_asked;
            state.theme_background_probe_write_uncertain = probe.probe_write_uncertain;
            if (detected.known) ui_render.noteTerminalMode(detected.light);
            const resolved = state.theme_source.resolve(cfg.alloc, cfg.alloc, name, detected.light, .{ .truecolor = truecolor }) catch |err| blk: {
                debug_trace.logf("theme", "custom_theme_resolve_failed name={s} err={t}", .{ name, err });
                break :blk null;
            };
            if (if (resolved) |result| result.loaded() else null) |theme| {
                ui_render.applyTheme(theme, detected.rgb);
                shared_theme.noteSourceShown(true);
            } else {
                ui_render.initTheme(detected.light, detected.rgb);
            }
            if (resolved) |*result| state.theme_notice = try themes.fallbackNotice(cfg.alloc, theme_origin, name, result, null);
        },
        .fx => {
            shared_theme.setSource(null, .none);
            const probe = ui_render.beginLaunchThemeDetection(cfg.terminal);
            const detected = probe.detection;
            state.theme_background_probe_asked = probe.probe_asked;
            state.theme_background_probe_write_uncertain = probe.probe_write_uncertain;
            if (detected.known) ui_render.noteTerminalMode(detected.light);
            ui_render.initTheme(detected.light, detected.rgb);
        },
    }
    // Custom themes keep live monitoring: terminal mode flips re-resolve the
    // theme pair. Only a configured light/dark pin locks updates out.
    state.theme_monitor_enabled = !ui_render.themeInputLocked();

    return state;
}

const LaunchViewportConfig = struct {
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    /// The launch cursor that `bootstrapInteractiveApp` asked with, or null.
    launch_cursor: ?*LaunchCursor,
    startup_min_body_rows: u16 = 0,
    /// The terminal still shows the screen of the fx build this launch
    /// replaces after an update, and the first frame clears it and draws the
    /// conversation from the top. Startup leaves that screen where it is
    /// instead of scrolling it to keep rows free for the welcome.
    takes_over_screen: bool = false,
};

/// Places fx's first row, right before the first frame, without waiting on
/// any terminal reply (`RULES.md` H3). If the terminal already answered the
/// launch cursor query during startup work, fx places its first row directly
/// below the shell's text. Otherwise fx opens a provisional viewport without
/// scrolling the shell, and the event loop corrects the layout if a late reply
/// arrives before the viewport scrolls (`applyLateLaunchCursorPosition`).
pub fn finishLaunchViewport(cfg: LaunchViewportConfig) !void {
    const resolved = nonBlockingLaunchCursor(cfg);
    if (resolved.provisional) {
        if (cfg.takes_over_screen) {
            cfg.shell.provisional_launch = null;
            try cfg.shell.initViewportWithReservedRows(cfg.metrics, 1, cfg.startup_min_body_rows);
        } else {
            try cfg.shell.initProvisionalLaunchViewport(cfg.metrics, cfg.startup_min_body_rows);
        }
        return;
    }

    const cursor = resolved.position;
    const start_row = shell_runtime.normalizeStartCursor(cfg.shell.layout, cursor).row;
    if (cursor.row == 0 or cursor.row > cfg.shell.layout.rows) {
        debug_trace.logf("render", "launch_cursor_clamped raw_row={d} raw_col={d} clamped_row={d} rows={d}", .{
            cursor.row,
            cursor.col,
            start_row,
            cfg.shell.layout.rows,
        });
    }
    var launch_start_row = start_row;
    const effective_startup_min_body_rows = if (cfg.takes_over_screen) kept: {
        // Scrolling here would move the old screen up until the first frame
        // clears it.
        debug_trace.logf("render", "launch_scrollback_push skipped start_row={d} reason=first_frame_clears_terminal", .{start_row});
        break :kept cfg.startup_min_body_rows;
    } else try prepareStartupViewport(
        cfg.shell,
        cfg.metrics,
        &launch_start_row,
        cfg.startup_min_body_rows,
    );
    cfg.shell.provisional_launch = null;
    try cfg.shell.initViewportWithReservedRows(cfg.metrics, launch_start_row, effective_startup_min_body_rows);
}

/// Applies a launch cursor reply that arrived in the event loop after
/// `finishLaunchViewport` opened a provisional relative viewport. Before the
/// first frame commits, this pushes scrollback if the shell was near the
/// bottom; after the first frame commits, it shifts `shadow_vt` and
/// `owned_top_row` onto the true physical row without flickering or losing
/// shell lines.
pub fn applyLateLaunchCursorPosition(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    cursor: CursorPosition,
    takes_over_screen: bool,
) !void {
    if (comptime builtin.target.os.tag == .wasi) return;
    if (shell.provisional_launch == null) return;
    const start_row = shell_runtime.normalizeStartCursor(shell.layout, cursor).row;
    if (cursor.row == 0 or cursor.row > shell.layout.rows) {
        debug_trace.logf("render", "launch_cursor_clamped raw_row={d} raw_col={d} clamped_row={d} rows={d}", .{
            cursor.row,
            cursor.col,
            start_row,
            shell.layout.rows,
        });
    }
    if (!shell.has_committed_frame) {
        var launch_start_row = start_row;
        const effective_min = if (takes_over_screen) kept: {
            debug_trace.logf("render", "launch_scrollback_push skipped start_row={d} reason=first_frame_clears_terminal", .{start_row});
            break :kept shell.min_visible_viewport_rows;
        } else try prepareStartupViewport(
            shell,
            metrics,
            &launch_start_row,
            shell.min_visible_viewport_rows,
        );
        shell.provisional_launch = null;
        try shell.initViewportWithReservedRows(metrics, launch_start_row, effective_min);
        return;
    }
    _ = shell.settleProvisionalLaunchWithRow(metrics, start_row);
}

/// Traces `launch_cursor_unknown` once when the launch cursor listener gives up
/// without an answer.
pub fn traceLaunchCursorUnknown(
    shell: *const TranscriptRuntime,
    launch: *LaunchCursor,
) void {
    const miss = launch.takeMissToTrace() orelse return;
    debug_trace.logf("render", "launch_cursor_unknown reason={s} deadline_ms={d} fallback_row={d} held_bytes={d}", .{
        @tagName(miss),
        launch_cursor.cursor_reply_deadline_ms,
        shell.layout.content_bottom,
        launch.heldBytes().len,
    });
}

const LaunchCursorResolution = struct {
    position: CursorPosition,
    provisional: bool = false,
};

/// Resolves the launch cursor without blocking or prereading stdin.
/// Any ready terminal bytes stay in the terminal for the event loop's single
/// ordered input pipeline so early keystrokes and fragmented pastes cannot be
/// split across queues before the first frame.
fn nonBlockingLaunchCursor(cfg: LaunchViewportConfig) LaunchCursorResolution {
    const fallback: CursorPosition = .{ .row = cfg.shell.layout.content_bottom, .col = 1 };
    const launch = cfg.launch_cursor orelse {
        debug_trace.logf("render", "launch_cursor_unknown reason=not_asked fallback_row={d}", .{fallback.row});
        return .{ .position = fallback };
    };
    if (!launch.asked and launch.position == null) launch.giveUp(.not_asked);
    if (launch.position) |position| return .{ .position = position };
    if (launch.waiting()) return .{ .position = fallback, .provisional = true };
    traceLaunchCursorUnknown(cfg.shell, launch);
    return .{ .position = fallback };
}

fn prepareStartupViewport(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    launch_start_row: *u16,
    startup_min_body_rows: u16,
) !u16 {
    // A resume has no welcome to reserve. The first frame scrolls the shell
    // and draws the transcript together, after the session has loaded.
    const reserve_rows = @min(startup_min_body_rows, shell.layout.content_bottom);
    if (reserve_rows > 0) {
        const max_start_row = shell.layout.content_bottom - reserve_rows + 1;
        if (launch_start_row.* > max_start_row) {
            try pushLaunchRowsIntoScrollback(shell, metrics, launch_start_row.* - max_start_row);
            launch_start_row.* = max_start_row;
        }
    }
    return startup_min_body_rows;
}

fn pushLaunchRowsIntoScrollback(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    rows: u16,
) !void {
    if (rows == 0 or shell.layout.rows == 0) return;
    debug_trace.logf("render", "launch_scrollback_push rows={d} cols={d} content_bottom={d}", .{
        rows,
        shell.layout.cols,
        shell.layout.content_bottom,
    });
    var cursor_buf: [32]u8 = undefined;
    const cursor = try ui_terminal.moveCursorSequence(&cursor_buf, shell.layout.rows, 1);
    try writeLifecycleTerminalBytes(shell, metrics, cursor);

    var newlines: [64]u8 = undefined;
    @memset(newlines[0..], '\n');
    var remaining = rows;
    while (remaining > 0) {
        const count: u16 = @min(remaining, newlines.len);
        try writeLifecycleTerminalBytes(shell, metrics, newlines[0..count]);
        remaining -= count;
    }
}

const shutdown_hold_timeout_ms: i64 = 15_000;
const shutdown_hold_file_permissions = std.Io.File.Permissions.fromMode(0o600);

const ShutdownReleaseControls = struct {
    held_path: []const u8,
    release_path: []const u8,
};

fn shutdownReleaseControls(
    held_path: ?[]const u8,
    release_path: ?[]const u8,
) ?ShutdownReleaseControls {
    return .{
        .held_path = held_path orelse return null,
        .release_path = release_path orelse return null,
    };
}

fn writeShutdownMarker(path: []const u8) !void {
    var marker = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .truncate = true,
        .permissions = shutdown_hold_file_permissions,
    });
    defer marker.close(io_mod.getIo());
    try marker.writeStreamingAll(io_mod.getIo(), "shutdown_release_held");
    try marker.sync(io_mod.getIo());
}

// Test-only barrier holding `shutdownInteractiveShell` before `disableRawMode`
// (`tests/e2e/tui-resume.test.ts`); compiled out of libfx and returns after one
// getenv when unset.
var before_disable_raw_test_hook: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

fn holdBeforeDisableRawMode() void {
    if (builtin.is_test) {
        if (before_disable_raw_test_hook) |hook| hook();
    }
    if (comptime build_options.libfx) return;
    const controls = shutdownReleaseControls(
        io_mod.getenvAbsolutePath("FX_TEST_SHUTDOWN_RELEASE_HELD"),
        io_mod.getenvAbsolutePath("FX_TEST_SHUTDOWN_RELEASE_RELEASE"),
    ) orelse return;
    writeShutdownMarker(controls.held_path) catch return;

    const deadline = io_mod.milliTimestamp() + shutdown_hold_timeout_ms;
    while (io_mod.milliTimestamp() < deadline) {
        if (std.Io.Dir.accessAbsolute(io_mod.getIo(), controls.release_path, .{})) |_| break else |_| {}
        io_mod.sleep(std.time.ns_per_ms);
    }
}

pub fn shutdownInteractiveShell(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
) void {
    shutdownInteractiveShellWithOptions(terminal, shell, metrics, terminal_title, .clear_all, true);
}

/// Restores the terminal without removing TERM/HUP close handlers yet, so
/// `App.shutdownForProcessExit` keeps saving any active request until
/// persistence finishes (`tests/tla/tui_close/TuiClose.tla` `CloseSavesRequest`).
pub fn shutdownInteractiveShellForProcessExit(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    records: ExitRecords,
) void {
    shutdownInteractiveShellWithOptions(terminal, shell, metrics, terminal_title, records, false);
    // Also on an error path, which gives the terminal back before the exit
    // begins: a cut or a close signal then leaves it as it is.
    noteTerminalGivenBack();
}

fn shutdownInteractiveShellWithOptions(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    terminal_title: host.TerminalTitle,
    records: ExitRecords,
    uninstall_close_handlers: bool,
) void {
    leaveAlternateScreens(terminal, shell, metrics);
    if (terminal.tty_writer != null) {
        if (terminal.queryLayout(4)) |live| {
            const committed = shell.committed_frame_layout;
            const ref_rows = if (committed.terminal_rows != 0) committed.terminal_rows else shell.layout.rows;
            const ref_cols = if (committed.terminal_cols != 0) committed.terminal_cols else shell.layout.cols;
            if (live.rows != ref_rows or live.cols != ref_cols) {
                shell.terminal_reset_pending = true;
            }
        } else |_| {}
    }
    restoreTerminalModesOnLeave(
        shell,
        metrics,
        exitRestoreSequence(records, io_mod.getenv("TMUX"), terminal_progress.supported()),
    );
    if (records == .keep_root) status_record_kept.store(true, .release);
    terminal_title.clear();
    record_tape.shutdown();
    holdBeforeDisableRawMode();
    finishLeavingInteractiveMode(terminal, shell, metrics);
    terminal.tty_writer = null;
    terminal.uninstallResizeSignal();
    if (uninstall_close_handlers) uninstallAbnormalExitHandlers();
}

/// Stage timing for interactive shutdown. Each mark logs the delta since the
/// previous stage plus the total, so a slow exit names its stage in
/// FX_TRACE_LOG under the "shutdown" scope. Stages are also recorded in
/// memory and persisted at exit, so the next session's /trace report shows
/// the last shutdown breakdown without any flag.
pub const ShutdownStageTrace = struct {
    const max_recorded_stages = 24;
    // Includes the final prompt saves, child sessions, and main session.
    const max_close_steps = 64;
    const max_session_id_bytes = 128;
    const CloseStep = struct { stage: usize, name: []const u8, step_ms: i64 };

    const Stage = struct {
        name: []const u8,
        step_ms: i64,
        total_ms: i64,
    };

    started_ms: i64,
    last_ms: i64,
    /// The step that began last and has not ended, or null.
    open_step: ?[]const u8 = null,
    stages: [max_recorded_stages]Stage = undefined,
    stages_len: usize = 0,
    close_steps: [max_close_steps]CloseStep = undefined,
    close_len: usize = 0,
    close_current: ?usize = null,
    close_since_ms: i64 = 0,
    session_id_buf: [max_session_id_bytes]u8 = @splat(0),
    session_id_len: u8 = 0,

    pub fn setSessionId(self: *ShutdownStageTrace, id: []const u8) void {
        const kept = text_utils.utf8PrefixByBytes(id, self.session_id_buf.len);
        @memcpy(self.session_id_buf[0..kept.len], kept);
        self.session_id_len = @intCast(kept.len);
    }

    pub fn sessionId(self: *const ShutdownStageTrace) []const u8 {
        return self.session_id_buf[0..self.session_id_len];
    }

    pub fn traceSessionClose(self: *ShutdownStageTrace) CloseTrace.Scope {
        return CloseTrace.start(.{ .context = self, .begin_fn = beginCloseStep });
    }

    pub fn beginCloseStage(self: *ShutdownStageTrace, comptime stage: []const u8, comptime first: []const u8) void {
        self.begin(stage);
        self.beginCloseStepAt(first, self.last_ms);
    }

    fn beginCloseStep(context: *anyopaque, name: []const u8) void {
        const self: *ShutdownStageTrace = @ptrCast(@alignCast(context));
        if (self.close_current == null) return;
        self.beginCloseStepAt(name, io_mod.awakeMilliTimestamp());
    }

    // All children share a stage. Add their times by name rather than
    // growing the report with the number of sessions being closed.
    fn beginCloseStepAt(self: *ShutdownStageTrace, name: []const u8, now_ms: i64) void {
        self.endCloseStepAt(now_ms);
        self.close_since_ms = now_ms;
        for (self.close_steps[0..self.close_len], 0..) |step, i| {
            if (step.stage == self.stages_len and std.mem.eql(u8, step.name, name)) {
                self.close_current = i;
                return;
            }
        }
        if (self.close_len == self.close_steps.len) return;
        self.close_steps[self.close_len] = .{ .stage = self.stages_len, .name = name, .step_ms = 0 };
        self.close_current = self.close_len;
        self.close_len += 1;
    }

    fn endCloseStepAt(self: *ShutdownStageTrace, now_ms: i64) void {
        const current = self.close_current orelse return;
        self.close_steps[current].step_ms += now_ms - self.close_since_ms;
        self.close_current = null;
    }

    pub fn init() ShutdownStageTrace {
        const now_ms = io_mod.awakeMilliTimestamp();
        return .{ .started_ms = now_ms, .last_ms = now_ms };
    }

    /// Logs that a step starts, before it can wait, so a stuck exit names its
    /// step while it waits, and ends the step before it: its line and its
    /// stage in the report say how long it took. A step has no mark of its
    /// own at its end.
    pub fn begin(self: *ShutdownStageTrace, step: []const u8) void {
        self.endOpenStep();
        debug_trace.logf(
            "shutdown",
            "stage_begin name={s} total_ms={d}",
            .{ step, io_mod.awakeMilliTimestamp() - self.started_ms },
        );
        self.open_step = step;
    }

    /// Ends the last step: the exit's own steps are over.
    pub fn finish(self: *ShutdownStageTrace) void {
        self.endOpenStep();
    }

    fn endOpenStep(self: *ShutdownStageTrace) void {
        const step = self.open_step orelse return;
        self.open_step = null;
        const now_ms = io_mod.awakeMilliTimestamp();
        self.endCloseStepAt(now_ms);
        const step_ms = now_ms - self.last_ms;
        const total_ms = now_ms - self.started_ms;
        debug_trace.logf(
            "shutdown",
            "stage name={s} step_ms={d} total_ms={d}",
            .{ step, step_ms, total_ms },
        );
        self.last_ms = now_ms;
        if (self.stages_len < max_recorded_stages) {
            self.stages[self.stages_len] = .{ .name = step, .step_ms = step_ms, .total_ms = total_ms };
            self.stages_len += 1;
        }
    }

    fn recordedStages(self: *const ShutdownStageTrace) []const Stage {
        return self.stages[0..self.stages_len];
    }

    fn totalMs(self: *const ShutdownStageTrace) i64 {
        return self.last_ms - self.started_ms;
    }
};

/// Persists the shutdown breakdown for the next session's /trace report.
/// Best-effort: a diagnostics write failure must never fail exit. It ends the
/// last step first, and its own write is traced after the report is saved, so
/// the report never holds it. A diagnostic, so it is replaced whole but never
/// synced to disk: a crash right after an exit may lose it.
pub fn writeLastShutdownReport(alloc: Allocator, trace: *ShutdownStageTrace) void {
    trace.finish();
    debug_trace.logf("shutdown", "stage_begin name=shutdown_report_write total_ms={d}", .{io_mod.awakeMilliTimestamp() - trace.started_ms});
    const write_started_ms = io_mod.awakeMilliTimestamp();
    writeLastShutdownReportInner(alloc, trace) catch |err| {
        debug_trace.logf("shutdown", "last shutdown report write failed err={t}", .{err});
    };
    const now_ms = io_mod.awakeMilliTimestamp();
    debug_trace.logf("shutdown", "stage name=shutdown_report_write step_ms={d} total_ms={d}", .{ now_ms - write_started_ms, now_ms - trace.started_ms });
}

fn skipSyncFile(_: ?*anyopaque, _: std.Io.File) anyerror!void {}

fn skipSyncDir(_: ?*anyopaque, _: std.Io.Dir) anyerror!void {}

/// The report's replace: whole, private, and never synced.
const report_write_ops: io_mod.DurableOps = .{ .sync_file = skipSyncFile, .sync_dir = skipSyncDir };

fn writeLastShutdownReportInner(alloc: Allocator, trace: *const ShutdownStageTrace) !void {
    const home = io_mod.homeDir() orelse return;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"version\":1,\"recorded_at_ms\":");
    try out.writer.print("{d}", .{io_mod.milliTimestamp()});
    try out.writer.writeAll(",\"total_ms\":");
    try out.writer.print("{d}", .{trace.totalMs()});
    if (comptime builtin.target.os.tag != .wasi and builtin.target.os.tag != .windows and builtin.target.os.tag != .freestanding) {
        try out.writer.writeAll(",\"pid\":");
        try out.writer.print("{d}", .{std.c.getpid()});
    }
    const session_id = trace.sessionId();
    if (session_id.len > 0) {
        try out.writer.writeAll(",\"session_id\":");
        try text_utils.writeJsonCompact(session_id, &out.writer);
    }
    try out.writer.writeAll(",\"stages\":[");
    for (trace.recordedStages(), 0..) |stage, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"name\":\"{s}\",\"step_ms\":{d},\"total_ms\":{d}",
            .{ stage.name, stage.step_ms, stage.total_ms },
        );
        var first = true;
        for (trace.close_steps[0..trace.close_len]) |step| {
            if (step.stage != index) continue;
            try out.writer.writeAll(if (first) ",\"steps\":[" else ",");
            first = false;
            try out.writer.print("{{\"name\":\"{s}\",\"step_ms\":{d}}}", .{ step.name, step.step_ms });
        }
        if (!first) try out.writer.writeByte(']');
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("]}");

    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&home_dir, profile_paths.rootName());
    defer fx_dir.close();
    var diagnostics = try io_mod.openOrCreateVerifiedPrivateDir(&fx_dir, profile_paths.diagnostics_dir_name);
    defer diagnostics.close();
    try io_mod.durableReplaceVerifiedWithOps(
        alloc,
        &diagnostics,
        profile_paths.last_shutdown_report_file_name,
        out.writer.buffered(),
        report_write_ops,
    );
}

/// Reads the persisted shutdown breakdown under `home` for the /trace report.
/// A home folder that is not known reads as missing; the bytes are allocated
/// in `alloc`.
pub fn readLastShutdownReportIn(alloc: Allocator, home_dir: ?[]const u8) io_mod.FileRead {
    const home = home_dir orelse return .missing;
    const path = profile_paths.lastShutdownReportPath(alloc, home) catch return .unreadable;
    defer alloc.free(path);
    return readLastShutdownReportAt(alloc, path);
}

/// The most bytes of the saved shutdown report that the reader reads.
const last_shutdown_max_bytes = 64 * 1024;

/// Reads the shutdown breakdown at `path`, up to `last_shutdown_max_bytes`.
fn readLastShutdownReportAt(alloc: Allocator, path: []const u8) io_mod.FileRead {
    return io_mod.readRegularFile(alloc, path, last_shutdown_max_bytes + 1);
}

test "last shutdown report read refuses a FIFO at once and reads a regular file" {
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fifo = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "last-shutdown.json" });
    const fifo_z = try arena.allocator().allocSentinel(u8, fifo.len, 0);
    @memcpy(fifo_z, fifo);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(fifo_z, 0o600));
    try std.testing.expect(std.meta.activeTag(readLastShutdownReportAt(arena.allocator(), fifo)) == .unreadable);

    const normal_name = "shutdown.json";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = normal_name, .data = "{\"total_ms\":1}" });
    const normal = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, normal_name });
    switch (readLastShutdownReportAt(arena.allocator(), normal)) {
        .bytes => |bytes| try std.testing.expectEqualStrings("{\"total_ms\":1}", bytes),
        else => return error.TestExpectedBytes,
    }
}

test "last shutdown report read takes a file of exactly last_shutdown_max_bytes, and one byte more is too large" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const text = try arena.alloc(u8, last_shutdown_max_bytes + 1);
    @memset(text, ' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "full.json", .data = text[0..last_shutdown_max_bytes] });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "over.json", .data = text });

    switch (readLastShutdownReportAt(arena, try std.Io.Dir.path.join(arena, &.{ dir, "full.json" }))) {
        .bytes => |bytes| try std.testing.expectEqual(last_shutdown_max_bytes, bytes.len),
        else => return error.TestExpectedBytes,
    }
    try std.testing.expect(std.meta.activeTag(readLastShutdownReportAt(arena, try std.Io.Dir.path.join(arena, &.{ dir, "over.json" }))) == .too_large);
}

test "shutdown stage trace sums repeated child waits and keeps the main session separate" {
    var trace = ShutdownStageTrace.init();
    const scope = trace.traceSessionClose();
    defer scope.end();
    trace.beginCloseStage("children_close", "children_release");
    const start = trace.last_ms;
    trace.beginCloseStepAt("index_lock_wait", start + 2);
    trace.beginCloseStepAt("log_sync", start + 12);
    trace.beginCloseStepAt("index_lock_wait", start + 15);
    trace.endCloseStepAt(start + 35);
    try std.testing.expectEqual(@as(usize, 3), trace.close_len);
    try std.testing.expectEqual(@as(i64, 30), trace.close_steps[1].step_ms);
    try std.testing.expectEqual(@as(i64, 3), trace.close_steps[2].step_ms);
    trace.beginCloseStage("session_close", "draft_flush");
    CloseTrace.begin("index_lock_wait");
    trace.begin("persistence_finalize");
    CloseTrace.begin("detach_hooks");
    trace.finish();
    try std.testing.expectEqual(@as(usize, 5), trace.close_len);
    try std.testing.expectEqual(@as(usize, 1), trace.close_steps[4].stage);
    try std.testing.expectEqualStrings("index_lock_wait", trace.close_steps[4].name);
}

test "shutdown stage trace advances monotonically and records each step when the next begins" {
    var trace = ShutdownStageTrace.init();
    trace.begin("first");
    trace.begin("second");
    try std.testing.expect(trace.last_ms >= trace.started_ms);
    try std.testing.expectEqual(@as(usize, 1), trace.recordedStages().len);
    trace.finish();
    try std.testing.expect(trace.last_ms >= trace.started_ms);
    try std.testing.expectEqual(@as(usize, 2), trace.recordedStages().len);
    try std.testing.expectEqualStrings("first", trace.recordedStages()[0].name);
    try std.testing.expectEqualStrings("second", trace.recordedStages()[1].name);
}

test "shutdown stage trace names a step when it begins and records only finished stages" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, path);

    var trace = ShutdownStageTrace.init();
    trace.begin("worker_join");
    switch (io_mod.readRegularFile(alloc, path, 64 * 1024)) {
        .bytes => |before_end| {
            defer alloc.free(before_end);
            try std.testing.expect(std.mem.find(u8, before_end, "[shutdown] stage_begin name=worker_join total_ms=") != null);
        },
        else => return error.TestExpectedBytes,
    }
    try std.testing.expectEqual(@as(usize, 0), trace.recordedStages().len);

    trace.finish();
    try std.testing.expectEqual(@as(usize, 1), trace.recordedStages().len);
    try std.testing.expectEqualStrings("worker_join", trace.recordedStages()[0].name);
}

test "the last shutdown report write is traced when it starts and ends, and saves only the finished stages" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "shutdown");

    var trace = ShutdownStageTrace.init();
    trace.setSessionId("sess-shutdown-1");
    trace.begin("session_close");
    writeLastShutdownReport(alloc, &trace);

    const trace_text = switch (io_mod.readRegularFile(alloc, trace_path, 64 * 1024)) {
        .bytes => |bytes| bytes,
        else => return error.TestExpectedBytes,
    };
    defer alloc.free(trace_text);
    const write_begin = std.mem.find(u8, trace_text, "[shutdown] stage_begin name=shutdown_report_write ") orelse
        return error.TestExpectedReportWriteBegin;
    const written = std.mem.find(u8, trace_text, "[shutdown] stage name=shutdown_report_write ") orelse
        return error.TestExpectedReportWritten;
    try std.testing.expect(write_begin < written);

    const report_path = try profile_paths.lastShutdownReportPath(alloc, home);
    defer alloc.free(report_path);
    const report = switch (io_mod.readRegularFile(alloc, report_path, 64 * 1024)) {
        .bytes => |bytes| bytes,
        else => return error.TestExpectedBytes,
    };
    defer alloc.free(report);
    try std.testing.expect(std.mem.startsWith(u8, report, "{\"version\":1,\"recorded_at_ms\":"));
    try std.testing.expect(std.mem.find(u8, report, "\"session_id\":\"sess-shutdown-1\"") != null);
    if (comptime builtin.target.os.tag != .wasi and builtin.target.os.tag != .windows and builtin.target.os.tag != .freestanding) {
        var pid_buf: [32]u8 = undefined;
        const pid_field = try std.mem.print(&pid_buf, "\"pid\":{d}", .{std.c.getpid()});
        try std.testing.expect(std.mem.find(u8, report, pid_field) != null);
    }
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, report, "\"name\":"));
    try std.testing.expect(std.mem.find(u8, report, "\"name\":\"session_close\"") != null);
}

test "the last shutdown report write traces its start, its failure, and its end when the diagnostics folder cannot be made" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    // A regular file where the profile folder goes: the verified open refuses it, whatever the sandbox lets a
    // read-only file take.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = profile_paths.rootName(), .data = "not a folder" });
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ home, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "shutdown");

    var trace = ShutdownStageTrace.init();
    trace.begin("session_close");
    // Best effort: a write that fails never fails exit (RULES V2).
    writeLastShutdownReport(alloc, &trace);

    const trace_text = switch (io_mod.readRegularFile(alloc, trace_path, 64 * 1024)) {
        .bytes => |bytes| bytes,
        else => return error.TestExpectedBytes,
    };
    defer alloc.free(trace_text);
    const write_begin = std.mem.find(u8, trace_text, "[shutdown] stage_begin name=shutdown_report_write ") orelse
        return error.TestExpectedReportWriteBegin;
    const failed = std.mem.find(u8, trace_text, "[shutdown] last shutdown report write failed err=DurablePathUnsafe") orelse
        return error.TestExpectedReportWriteFailure;
    const written = std.mem.find(u8, trace_text, "[shutdown] stage name=shutdown_report_write ") orelse
        return error.TestExpectedReportWritten;
    try std.testing.expect(write_begin < failed and failed < written);
    // The write itself is traced, not recorded.
    try std.testing.expectEqual(@as(usize, 1), trace.recordedStages().len);
}

test "shutdown stage trace bounds recorded stages" {
    var trace = ShutdownStageTrace.init();
    for (0..ShutdownStageTrace.max_recorded_stages + 4) |_| trace.begin("stage");
    trace.finish();
    try std.testing.expectEqual(ShutdownStageTrace.max_recorded_stages, trace.recordedStages().len);
}

const SuspendedAlternateScreen = struct {
    owner: shell_runtime.AlternateScreenOwner = .none,
    mouse_tracking: bool = false,
};

/// Cooked-mode handoff for Ctrl-Z / SIGTSTP. Same terminal restore as
/// shutdown, but keeps signal handlers, title, and recording so resume can
/// continue the same session. Returns the alternate screen that was active so
/// `resumeTerminalAfterJobControl` can restore the exact view (RULES D7).
pub fn suspendTerminalForJobControlWithInput(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    keep_input: bool,
) SuspendedAlternateScreen {
    const suspended: SuspendedAlternateScreen = .{
        .owner = terminal.alternate_screen_owner,
        .mouse_tracking = terminal.alternate_mouse_tracking_active,
    };
    leaveAlternateScreens(terminal, shell, metrics);
    const can_erase_provisional = primaryScreenCleanupAnchorValid(shell) or
        (comptime builtin.target.os.tag != .wasi) and
            shell.provisional_launch != null and
            shell.provisional_launch.?.band_rows > 0 and
            primaryScreenGeometryValid(shell);
    const suspend_cleanup: transcript_runtime.SuspendPrimaryCleanup = if (can_erase_provisional)
        shell.captureResumeCommittedHistory()
    else blk: {
        _ = shell.captureResumeCommittedHistory();
        break :blk .keep_committed;
    };
    restoreTerminalModesOnLeave(
        shell,
        metrics,
        normalExitRestoreSequenceWithProgress(io_mod.getenv("TMUX"), terminal_progress.supported()),
    );
    finishLeavingInteractiveModeForSuspend(terminal, shell, metrics, suspend_cleanup, keep_input);
    return suspended;
}

/// Raise SIGTSTP after restoring cooked mode; on SIGCONT rebuild interactive
/// terminal state, reanchor inline below the shell cursor without clearing
/// scrollback, and restore any alternate screen that was open (RULES D7).
/// Platforms without job-control signals (same set as `supports_resize_signal`)
/// are a no-op.
pub fn suspendToJobControlWithInput(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
    paste_events_enabled: bool,
    resume_cursor: ?*LaunchCursor,
    keep_input: bool,
) !void {
    if (!shell_runtime.supports_resize_signal) return;

    const suspended_screen = suspendTerminalForJobControlWithInput(terminal, shell, metrics, keep_input);
    stopForJobControl();
    try resumeTerminalAfterJobControl(
        terminal,
        shell,
        metrics,
        footer_rows,
        paste_events_enabled,
        suspended_screen,
        resume_cursor,
    );
}

/// Stops fx for Ctrl+Z. A stop the kernel discards still leads to the
/// resume's redraw, so the person's key does nothing: before the raise, fx
/// traces that this is likely and why (RULES D9). The raise happens in every
/// case, so the trace never changes what Ctrl+Z does.
fn stopForJobControl() void {
    if (job_stop.forecast()) |reason| job_stop.trace("app", reason);
    _ = std.c.raise(std.posix.SIG.TSTP);
}

fn leaveAlternateScreens(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    switch (terminal.alternate_screen_owner) {
        .none => {},
        .file_approval => _ = leaveApprovalScreen(terminal, shell, metrics) catch {},
        .full_transcript => _ = leaveFullTranscriptScreen(terminal, shell, metrics) catch {},
        .catalog_menu => _ = leaveCatalogMenuScreen(terminal, shell, metrics) catch {},
    }
}

fn finishLeavingInteractiveMode(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) void {
    shell.footer_viewport.eraseCurrentFrame(shell) catch {};
    terminal.disableRawMode();
    emitShutdownCleanupAndResume(shell, metrics);
}

fn finishLeavingInteractiveModeForSuspend(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    suspend_cleanup: transcript_runtime.SuspendPrimaryCleanup,
    keep_input: bool,
) void {
    const erase_top = switch (suspend_cleanup) {
        .keep_committed => {
            // Best-effort footer erase on suspend; if the terminal already closed,
            // we still restore cooked mode and emit cleanup bytes.
            shell.footer_viewport.eraseCurrentFrame(shell) catch {};
            if (keep_input) terminal.disableRawModeKeepingInput() else terminal.disableRawMode();
            emitShutdownCleanupAndResume(shell, metrics);
            return;
        },
        .erase_from_row => |row| row,
    };
    shell.footer_viewport.eraseCurrentFrame(shell) catch {};
    if (keep_input) terminal.disableRawModeKeepingInput() else terminal.disableRawMode();
    if (shell.sync_updates_enabled) {
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?2026l") catch {};
    }
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?7h\x1b[0m") catch {};
    if (comptime builtin.target.os.tag != .wasi) {
        if (shell.provisional_launch) |state| {
            // While provisional (terminal did not answer CPR), `restoreTerminalModesOnLeave`
            // kept the terminal cursor at `state.cursor_rel_row` inside the relative band.
            // Move relatively to `erase_top -| 1` and erase uncommitted rows line-by-line
            // with `EL 2` so committed rows above stay readable and tmux never pushes
            // erased rows into scrollback (`RULES.md` A4).
            if (state.band_rows > 0 and primaryScreenGeometryValid(shell)) {
                var rel_buf: [32]u8 = undefined;
                const target_rel: u16 = erase_top -| 1;
                if (state.cursor_rel_row > target_rel) {
                    const move = std.mem.print(&rel_buf, "\x1b[{d}A\r", .{state.cursor_rel_row - target_rel}) catch "\r";
                    _ = writeLifecycleTerminalBytes(shell, metrics, move) catch {};
                } else if (target_rel > state.cursor_rel_row) {
                    const move = std.mem.print(&rel_buf, "\x1b[{d}B\r", .{target_rel - state.cursor_rel_row}) catch "\r";
                    _ = writeLifecycleTerminalBytes(shell, metrics, move) catch {};
                } else {
                    _ = writeLifecycleTerminalBytes(shell, metrics, "\r") catch {};
                }
                const clear_rows: u16 = @max(state.band_rows, target_rel +| 1) -| target_rel;
                var i: u16 = 0;
                while (i < clear_rows) : (i += 1) {
                    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[2K") catch {};
                    if (i + 1 < clear_rows) {
                        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[1B\r") catch {};
                    }
                }
                if (clear_rows > 1) {
                    const back = std.mem.print(&rel_buf, "\x1b[{d}A\r", .{clear_rows - 1}) catch "\r";
                    _ = writeLifecycleTerminalBytes(shell, metrics, back) catch {};
                } else {
                    _ = writeLifecycleTerminalBytes(shell, metrics, "\r") catch {};
                }
                _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?25h") catch {};
                return;
            }
        }
    }
    // Erase only uncommitted primary rows (`erase_top..rows`: provisional live
    // tail or an out-of-order mid-drain preview) line-by-line with `EL 2`
    // (`\x1b[2K`) instead of `ED 0` from `(1,1)` (which tmux treats like `ED 2`
    // and pushes into scrollback), leaving every committed row above `erase_top`
    // readable in the shell (`RULES.md` A4).
    var cursor_buf: [32]u8 = undefined;
    const top_row = @max(erase_top, 1);
    const bottom_row = @max(shell.layout.rows, top_row);
    var row: u16 = top_row;
    while (row <= bottom_row) : (row += 1) {
        if (ui_terminal.moveCursorSequence(&cursor_buf, row, 1)) |cursor| {
            _ = writeLifecycleTerminalBytes(shell, metrics, cursor) catch {};
            _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[2K") catch {};
        } else |_| {}
    }
    if (ui_terminal.moveCursorSequence(&cursor_buf, top_row, 1)) |cursor| {
        _ = writeLifecycleTerminalBytes(shell, metrics, cursor) catch {};
    } else |_| {}
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?25h") catch {};
}

/// Re-arm raw mode after a job-control continue, re-query layout in case the
/// terminal was resized while stopped, anchor the inline primary viewport below
/// the shell cursor without wiping shell output above fx, restore any alternate
/// screen that was open, and request a full repaint (RULES D7).
fn resumeTerminalAfterJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_rows: u16,
    paste_events_enabled: bool,
    suspended_screen: SuspendedAlternateScreen,
    resume_cursor: ?*LaunchCursor,
) !void {
    adoptResumedLayout(shell, terminal.queryLayout(footer_rows));
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    try enableInteractiveTerminalModes(shell, metrics, paste_events_enabled);
    var start_row: u16 = 0;
    if (!shell.terminal_dimensions_invalid) {
        start_row = resumeStartRow(terminal, shell, resume_cursor);
        try shell.reanchorAfterJobControlResume(metrics, start_row);
    } else {
        shell.forgetScreenPaintCut(.terminal_reset);
    }
    try restoreAlternateScreenAfterJobControl(terminal, shell, metrics, suspended_screen);
    debug_trace.logf(
        "app",
        "event=job_control_resume_redraw start_row={d} alternate_screen={s} reason=resumed_after_suspend",
        .{ start_row, @tagName(suspended_screen.owner) },
    );
    shell.render_requests.request(.first_frame);
}

fn resumeStartRow(
    terminal: *TerminalState,
    shell: *const TranscriptRuntime,
    resume_cursor: ?*LaunchCursor,
) u16 {
    const fallback_row = @max(shell.layout.rows, 1);
    const launch = resume_cursor orelse return fallback_row;
    if (shell.owedOutputHandle() != null) {
        debug_trace.logf("render", "resume_cursor_skipped reason=owed_output fallback_row={d}", .{fallback_row});
        return fallback_row;
    }
    launch.prepareRequery();
    const prior_held_len = launch.heldBytes().len;
    terminal.askLaunchCursor(launch) catch |err| {
        debug_trace.logf("render", "resume_cursor_query_failed err={t} fallback_row={d}", .{ err, fallback_row });
        return fallback_row;
    };
    if (launch.waiting()) terminal.awaitLaunchCursorAnswer(launch);
    if (!launch.asked and launch.position == null) launch.giveUp(.not_asked);
    record_tape.recordStdin(launch.heldBytes()[prior_held_len..]);
    if (launch.position) |position| {
        return shell_runtime.normalizeStartCursor(shell.layout, position).row;
    }
    debug_trace.logf("render", "resume_cursor_unknown reason={s} fallback_row={d} held_bytes={d}", .{
        @tagName(launch.miss.?),
        fallback_row,
        launch.heldBytes().len,
    });
    return fallback_row;
}

fn restoreAlternateScreenAfterJobControl(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    suspended: SuspendedAlternateScreen,
) !void {
    switch (suspended.owner) {
        .none => return,
        .file_approval => {
            try enterApprovalScreen(terminal, shell, metrics);
            if (suspended.mouse_tracking) {
                try setApprovalScreenMouseTracking(terminal, shell, metrics, true);
            }
        },
        .full_transcript => {
            try enterFullTranscriptScreen(terminal, shell, metrics);
            if (suspended.mouse_tracking) {
                try setFullTranscriptScreenMouseTracking(terminal, shell, metrics, true);
            }
        },
        .catalog_menu => {
            try enterCatalogMenuScreen(terminal, shell, metrics);
            if (suspended.mouse_tracking) {
                try setAlternateScreenMouseTracking(terminal, shell, metrics, .catalog_menu, true);
            }
        },
    }
}

/// The terminal can have any size when fx continues, and no resize signal
/// tells fx of a change made while it was stopped. A size fx draws becomes the
/// layout. One it cannot draw keeps the last layout and holds frames until a
/// resize brings a size that fits, as a live resize to it does
/// (`resize_runtime.handleInvalidResize`). A terminal that hung up keeps the
/// last layout, and the next write to it finds the hang-up.
/// (`tests/tla/resize_runtime/ResizeLifecycle.tla` `Resume`, `NoFrameAtBad`)
fn adoptResumedLayout(shell: *TranscriptRuntime, read: anyerror!types.Layout) void {
    const layout = read catch |err| {
        if (!ui_terminal.isInvalidLayoutError(err)) return;
        shell.terminal_dimensions_invalid = true;
        debug_trace.logf("resize", "invalid_dimensions err={t} prior_layout={d}x{d} after=job_control_resume", .{ err, shell.layout.cols, shell.layout.rows });
        return;
    };
    // A tape replays its frames at the size its last resize frame names, so
    // a new size goes on it, as a live resize records it
    // (`resize_runtime.applyResizeWithLayoutResolved`).
    if (layout.cols != shell.layout.cols or layout.rows != shell.layout.rows) record_tape.recordResize(layout.cols, layout.rows);
    shell.layout = layout;
    shell.terminal_dimensions_invalid = false;
}

fn enableInteractiveTerminalModes(shell: *TranscriptRuntime, metrics: *Metrics, paste_events_enabled: bool) !void {
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.interactiveModeEnableSequenceWithPasteEvents(io_mod.getenv("TMUX"), paste_events_enabled),
    );
}

fn normalExitRestoreSequenceWithProgress(tmux: ?[]const u8, progress_enabled: bool) []const u8 {
    if (tmux != null) return tmux_normal_exit_restore;
    return if (progress_enabled)
        progress_normal_exit_restore
    else
        normal_exit_restore;
}

fn exitRestoreSequence(records: ExitRecords, tmux: ?[]const u8, progress_enabled: bool) []const u8 {
    switch (records) {
        .clear_all => return normalExitRestoreSequenceWithProgress(tmux, progress_enabled),
        .keep_root => {
            if (tmux != null) return tmux_restart_exit_restore;
            return if (progress_enabled) progress_restart_exit_restore else restart_exit_restore;
        },
    }
}

/// Full transcript steady state is `active`: the terminal owns the
/// full-transcript alternate screen and the shell projection is active.
/// The drift states exist only while a recovery or approval handoff path
/// is resolving a partially transitioned screen.
const FullTranscriptLifecycleState = enum {
    inactive,
    active,
    terminal_only,
    projection_only,
};

const FullTranscriptApprovalTransition = enum {
    inactive,
    closed,
    handed_off,
};

fn fullTranscriptLifecycleState(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) FullTranscriptLifecycleState {
    const terminal_active = terminal.fullTranscriptScreenActive();
    const projection_active = shell.fullTranscriptActive();
    if (terminal_active and projection_active) return .active;
    if (terminal_active) return .terminal_only;
    if (projection_active) return .projection_only;
    return .inactive;
}

fn fullTranscriptActive(
    terminal: *const TerminalState,
    shell: *const TranscriptRuntime,
) bool {
    return fullTranscriptStateIsActive(fullTranscriptLifecycleState(terminal, shell));
}

fn fullTranscriptStateIsActive(state: FullTranscriptLifecycleState) bool {
    return state != .inactive;
}

fn fullTranscriptStateOwnsAlternateScreen(state: FullTranscriptLifecycleState) bool {
    return state == .active or state == .terminal_only;
}

fn fullTranscriptStateDrifted(state: FullTranscriptLifecycleState) bool {
    return state == .terminal_only or state == .projection_only;
}

pub fn closeFullTranscriptIfActive(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    if (!fullTranscriptActive(terminal, shell)) return false;
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn recoverFullTranscriptDriftBeforeRender(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !bool {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateDrifted(state)) return false;

    debug_trace.logf(
        "full_transcript",
        "reconcile_before_render state={s} action=recover_to_inline",
        .{@tagName(state)},
    );
    try closeFullTranscript(alloc, terminal, shell, metrics);
    return true;
}

pub fn transitionFullTranscriptForApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    approval_screen_active: bool,
) !FullTranscriptApprovalTransition {
    const state = fullTranscriptLifecycleState(terminal, shell);
    if (!fullTranscriptStateIsActive(state)) return .inactive;

    if (approval_screen_active and fullTranscriptStateOwnsAlternateScreen(state)) {
        try handoffFullTranscriptToApproval(alloc, terminal, shell, metrics);
        return .handed_off;
    }

    try closeFullTranscript(alloc, terminal, shell, metrics);
    return .closed;
}

pub fn enterApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn leaveApprovalScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .file_approval);
}

pub fn approvalInlineRestoreTransition(
    terminal: *const TerminalState,
) terminal_diff.FrameTerminalTransition {
    if (!terminal.fileApprovalScreenActive()) return .none;
    return .{ .restore_normal_screen = .{
        .mouse_tracking_active = terminal.alternate_mouse_tracking_active,
        .kitty_keyboard_active = terminal.alternate_kitty_keyboard_active,
    } };
}

pub fn commitApprovalInlineRestore(terminal: *TerminalState, shell: *TranscriptRuntime) void {
    if (!terminal.fileApprovalScreenActive()) return;
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_kitty_keyboard_active = false;
    setAlternateScreenOwner(terminal, shell, .none);
    shell.adoptPendingLaunchCursor();
}

pub fn setApprovalScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .file_approval, enabled);
}

fn enterCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn leaveCatalogMenuScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .catalog_menu);
}

pub fn openFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (terminal.alternate_screen_owner != .none and !terminal.fullTranscriptScreenActive()) {
        return error.AlternateScreenAlreadyOwned;
    }

    setFullTranscriptProjection(alloc, shell, .full);
    errdefer {
        if (terminal.fullTranscriptScreenActive()) {
            leaveFullTranscriptScreen(terminal, shell, metrics) catch {};
        }
        setFullTranscriptProjection(alloc, shell, .inline_mode);
    }

    try enterFullTranscriptScreen(terminal, shell, metrics);
}

pub fn closeFullTranscript(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    const primary_restore = shell.fullTranscriptPrimaryRestore();
    debug_trace.logf(
        "full_transcript",
        "close_full_transcript restore={s}",
        .{@tagName(primary_restore)},
    );
    if (terminal.fullTranscriptScreenActive()) {
        try leaveFullTranscriptScreen(terminal, shell, metrics);
    }
    setFullTranscriptProjection(alloc, shell, .inline_mode);
    shell.adoptPendingLaunchCursor();
    switch (primary_restore) {
        .changed => if (!shell.footer_viewport.has_frame) {
            try shell.recordPrimaryViewportReanchorInvalidation();
        },
        .exact => shell.retainRestoredPrimaryTranscript(),
        .resized => try shell.repaintRestoredPrimaryTranscriptAfterResize(metrics),
    }
}

fn handoffFullTranscriptToApproval(
    alloc: Allocator,
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
) !void {
    if (!fullTranscriptStateOwnsAlternateScreen(fullTranscriptLifecycleState(terminal, shell))) {
        return error.FullTranscriptScreenNotActive;
    }
    try setFullTranscriptScreenMouseTracking(terminal, shell, metrics, true);
    const from = shell.transcriptPresentationDepth();
    setFullTranscriptProjection(alloc, shell, .inline_mode);
    debug_trace.logf(
        "full_transcript",
        "depth_transition from={s} to=inline route=root trigger=approval_handoff",
        .{switch (from) {
            .inline_mode => "inline",
            .full => "full",
        }},
    );
    setAlternateScreenOwner(terminal, shell, .file_approval);
}

fn setFullTranscriptProjection(
    _: Allocator,
    shell: *TranscriptRuntime,
    depth: transcript_presentation.Depth,
) void {
    _ = shell.setTranscriptPresentationDepth(depth);
}

fn enterFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try enterAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn leaveFullTranscriptScreen(terminal: *TerminalState, shell: *TranscriptRuntime, metrics: *Metrics) !void {
    try leaveAlternateScreen(terminal, shell, metrics, .full_transcript);
}

fn setFullTranscriptScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    enabled: bool,
) !void {
    try setAlternateScreenMouseTracking(terminal, shell, metrics, .full_transcript, enabled);
}

fn enterAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner == owner) return;
    if (terminal.alternate_screen_owner != .none) return error.AlternateScreenAlreadyOwned;
    const kitty_keyboard = io_mod.getenv("TMUX") == null;
    // Keep the flags set if the write fails so shutdown still attempts a restore.
    setAlternateScreenOwner(terminal, shell, owner);
    terminal.alternate_kitty_keyboard_active = kitty_keyboard;
    try writeLifecycleTerminalBytes(shell, metrics, ui_terminal.alternateScreenEnterSequence(kitty_keyboard));
}

fn leaveAlternateScreen(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
) !void {
    if (terminal.alternate_screen_owner != owner) return;
    const restore = ui_terminal.alternateScreenLeaveSequence(
        terminal.alternate_mouse_tracking_active,
        terminal.alternate_kitty_keyboard_active,
    );
    try writeLifecycleTerminalBytes(shell, metrics, restore);
    terminal.alternate_mouse_tracking_active = false;
    terminal.alternate_kitty_keyboard_active = false;
    setAlternateScreenOwner(terminal, shell, .none);
    shell.adoptPendingLaunchCursor();
}

/// Every change of the alternate screen's owner goes through here. The new
/// owner starts with no frame layout and no kept paint: a paint cut on one
/// screen never resumes on another (`TranscriptRuntime.writeScreenFrame`).
fn setAlternateScreenOwner(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    owner: shell_runtime.AlternateScreenOwner,
) void {
    if (owner != .none and terminal.alternate_screen_owner != owner) {
        terminal.alternate_screens_opened +%= 1;
    }
    terminal.alternate_screen_owner = owner;
    terminal.alternate_frame_layout = .{};
    shell.screenChanged();
}

fn setAlternateScreenMouseTracking(
    terminal: *TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    owner: shell_runtime.AlternateScreenOwner,
    enabled: bool,
) !void {
    if (terminal.alternate_screen_owner != owner or
        terminal.alternate_mouse_tracking_active == enabled)
    {
        return;
    }
    if (enabled) {
        // Keep the state armed on an enable write failure so leave/shutdown
        // still attempts to restore the terminal mode.
        terminal.alternate_mouse_tracking_active = true;
        try writeLifecycleTerminalBytes(shell, metrics, alternate_mouse_tracking_enter);
        return;
    }

    // Keep the state armed on a disable failure so leave/shutdown still
    // attempts to restore the terminal mode.
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        ui_terminal.alternate_mouse_tracking_leave_sequence,
    );
    terminal.alternate_mouse_tracking_active = false;
}

fn restoreTerminalModesOnLeave(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    restore_sequence: []const u8,
) void {
    // When the primary screen's row layout is stale or a reset has not painted
    // yet, `emitShutdownCleanupAndResume` erases from the terminal's restored
    // primary cursor instead of a guessed row. Preserve that cursor across
    // `restore_sequence`, whose DECOM reset (`\x1b[?6l`) homes the cursor to
    // row 1, col 1.
    const preserve_cursor = (shell.has_committed_frame or shell.footer_viewport.has_frame) and
        !primaryScreenCleanupAnchorValid(shell);
    if (preserve_cursor) {
        // Best effort: the terminal can close while fx returns it to the shell.
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b7") catch {};
    }
    // Best effort: the terminal can close while fx returns it to the shell.
    _ = writeLifecycleTerminalBytes(shell, metrics, restore_sequence) catch {};
    if (preserve_cursor) {
        // Best effort: the terminal can close while fx returns it to the shell.
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b8") catch {};
    }
}

fn emitShutdownCleanupAndResume(shell: *TranscriptRuntime, metrics: *Metrics) void {
    if (shell.sync_updates_enabled) {
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?2026l") catch {};
    }
    _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?7h\x1b[0m") catch {};

    // Before a frame commits, this process has not drawn on the terminal, so
    // erasing from a clamped startup row or printing a newline would disturb
    // the previous screen (for example during an upgrade relaunch fallback).
    if (!shell.has_committed_frame and !shell.footer_viewport.has_frame) {
        // Best-effort visibility restore during shutdown; caller is already exiting.
        _ = writeLifecycleTerminalBytes(shell, metrics, "\x1b[?25h") catch {};
        return;
    }

    if (comptime builtin.target.os.tag != .wasi) {
        if (shell.provisional_launch) |state| {
            // `restoreTerminalModesOnLeave` wrapped `\x1b[?6l` in DECSC/DECRC
            // because `primaryScreenCleanupAnchorValid` is false while
            // provisional, so the terminal cursor is back on `state.cursor_rel_row`.
            if (state.band_rows > 0 and primaryScreenGeometryValid(shell)) {
                var cursor_buf: [32]u8 = undefined;
                const target_rel: u16 = shutdownCleanupRow(shell) -| 1;
                if (state.cursor_rel_row > target_rel) {
                    const move = std.mem.print(&cursor_buf, "\x1b[{d}A\r", .{state.cursor_rel_row - target_rel}) catch "\r";
                    _ = writeLifecycleTerminalBytes(shell, metrics, move) catch {};
                } else if (target_rel > state.cursor_rel_row) {
                    const move = std.mem.print(&cursor_buf, "\x1b[{d}B\r", .{target_rel - state.cursor_rel_row}) catch "\r";
                    _ = writeLifecycleTerminalBytes(shell, metrics, move) catch {};
                } else {
                    _ = writeLifecycleTerminalBytes(shell, metrics, "\r") catch {};
                }
                const cleanup = "\x1b[J\x1b[?25h";
                const bytes = if (shell.footer_viewport.has_frame) cleanup else cleanup ++ "\n";
                // Best effort: the terminal can close while fx returns it to the shell.
                _ = writeLifecycleTerminalBytes(shell, metrics, bytes) catch {};
                return;
            }
        }
    }

    if (!primaryScreenCleanupAnchorValid(shell)) {
        // The primary screen was resized or queued for a reset that never
        // committed (for example exiting or suspending from a resized full
        // transcript or approval screen, or a signal arriving mid-resize).
        // `restoreTerminalModesOnLeave` preserved the terminal's restored
        // primary cursor across DECOM reset (`\x1b7\x1b[?6l\x1b8`), so move
        // up by the committed transient-row offset above that cursor
        // (`• Generating`, `• Working`, `• Running`, tool-activity row, or
        // footer top) before `\r\x1b[J` so stale activity rows are erased
        // without touching completed conversation lines above (UI-7.1, RULES A4).
        const up_rows = unanchoredCleanupRowsAboveCursor(shell);
        if (up_rows > 0) {
            var move_buf: [24]u8 = undefined;
            const move = std.mem.print(&move_buf, "\x1b[{d}A", .{up_rows}) catch "";
            if (move.len > 0) _ = writeLifecycleTerminalBytes(shell, metrics, move) catch {};
        }
        // Best effort: the terminal can close while fx returns it to the shell.
        _ = writeLifecycleTerminalBytes(shell, metrics, "\r\x1b[J\x1b[?25h") catch {};
        return;
    }

    var cursor_buf: [32]u8 = undefined;
    if (ui_terminal.moveCursorSequence(&cursor_buf, shutdownCleanupRow(shell), 1)) |cursor| {
        _ = writeLifecycleTerminalBytes(shell, metrics, cursor) catch {};
    } else |_| {}
    const cleanup = "\x1b[J\x1b[?25h";
    const bytes = if (shell.footer_viewport.has_frame) cleanup else cleanup ++ "\n";
    // Best effort: the terminal can close while fx returns it to the shell.
    _ = writeLifecycleTerminalBytes(shell, metrics, bytes) catch {};
}

/// Whether `shell` holds an uncommitted resize or reset that invalidates its
/// primary-screen row geometry.
fn primaryScreenGeometryValid(shell: *const TranscriptRuntime) bool {
    if (shell.terminal_reset_pending or !shell_runtime.resizeLifecycleIdle(shell)) return false;
    if (shell.resize_history_row_delta != null) return false;
    const committed = shell.committed_frame_layout;
    if (committed.terminal_rows != 0 and committed.terminal_cols != 0) {
        if (committed.terminal_rows != shell.layout.rows or
            committed.terminal_cols != shell.layout.cols)
        {
            return false;
        }
    }
    return true;
}

/// Whether `shell` still holds a committed primary-screen footer anchor that
/// matches the terminal's current geometry. When a launch is still provisional
/// (cursor-relative rows without an absolute physical anchor), a reset is
/// pending, or a resize has not yet repainted the primary screen, absolute row
/// fields do not describe the physical primary screen.
fn primaryScreenCleanupAnchorValid(shell: *const TranscriptRuntime) bool {
    if (shell.provisional_launch != null) return false;
    return primaryScreenGeometryValid(shell);
}

/// Writes `bytes` whole after the bytes the terminal still owes, so they never
/// go out ahead of a cut frame's cleanup (`TranscriptRuntime.writeTerminalBytes`).
fn writeLifecycleTerminalBytes(shell: *TranscriptRuntime, metrics: *Metrics, bytes: []const u8) !void {
    try shell.writeTerminalBytes(metrics, bytes);
    feedLifecycleShadow(shell, bytes);
}

/// Feeds bytes fx wrote outside a frame commit to the shadow grid.
pub fn feedLifecycleShadow(shell: *TranscriptRuntime, bytes: []const u8) void {
    if (shell.shadow_vt) |grid| {
        grid.feed(bytes) catch |err| debug_trace.logf(
            "render",
            "lifecycle_shadow_feed_drop bytes={d} err={t}",
            .{ bytes.len, err },
        );
    }
}

fn rawShutdownCleanupRow(shell: *const TranscriptRuntime) u16 {
    var row = if (shell.footer_viewport.has_frame)
        shell.footer_viewport.geometry.top
    else
        shell.cursor_row;

    if (shell.footer_viewport.has_frame) {
        // Erase transient activity rows (`• Generating`, `• Running`,
        // `• Thinking`, `• Working`) and any transient tool-activity row
        // painted above the footer band, while preserving every conversation
        // line on screen that `fx --resume` will show (UI-7.1, RULES A4, RULES D9).
        if (shell.footer_viewport.geometry.activity_row) |act_row| {
            if (act_row > 0) row = @min(row, act_row);
        }
        if (shell.committed_frame_layout.activity_row) |act_row| {
            if (act_row > 0) row = @min(row, act_row);
        }
    }

    return @max(@as(u16, 1), row);
}

/// Number of rows from the last committed primary frame's cursor row up to its
/// earliest transient row (`activity_row` or footer top),
/// computed strictly in the committed frame's coordinate space (never clamped
/// to a newly resized `shell.layout.rows`).
fn unanchoredCleanupRowsAboveCursor(shell: *const TranscriptRuntime) u16 {
    if (shell.footer_viewport.has_frame and shell.footer_viewport.cursor.row > 0) {
        return shell.footer_viewport.cursor.row -| rawShutdownCleanupRow(shell);
    }
    return shell.last_primary_cursor_to_cleanup_rows;
}

fn shutdownCleanupRow(shell: *const TranscriptRuntime) u16 {
    const floor = @max(@as(u16, 1), shell.owned_top_row);
    const clamped = @max(floor, rawShutdownCleanupRow(shell));
    if (shell.layout.rows == 0) return clamped;
    return @min(clamped, shell.layout.rows);
}

fn minimalLayout() types.Layout {
    return .{
        .rows = 1,
        .cols = 1,
        .content_bottom = 1,
        .divider_top_row = 1,
        .input_row = 1,
    };
}

test "minimal layout is safe for shutdown fallback" {
    const layout = minimalLayout();
    try std.testing.expectEqual(@as(u16, 1), layout.rows);
    try std.testing.expectEqual(@as(u16, 1), layout.cols);
    try std.testing.expectEqual(@as(u16, 1), layout.input_row);
}

test "shutdownCleanupRow erases stale activity rows while preserving streamed conversation lines" {
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{
        .layout = .{
            .rows = 26,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 22,
            .input_row = 23,
        },
        .owned_top_row = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = 22;

    // 1. Idle frame with no activity row: erases from footer top (row 22).
    try std.testing.expectEqual(@as(u16, 22), shutdownCleanupRow(&shell));

    // 2. Active spinner row above footer: erases from activity_row (row 20), preserving streamed text above it.
    var metrics = Metrics{};
    _ = try shell.streamAssistantChunk(alloc, &metrics, "complete line 1\nhalf written line");
    shell.notebook.transcript_release = shell.notebook.transcript_release.with_assistant_tail_writable(true);
    shell.last_visible_transcript_last_row = 18;
    shell.footer_viewport.geometry.activity_row = 20;
    try std.testing.expectEqual(@as(u16, 20), shutdownCleanupRow(&shell));

    // 4. Async-signal-safe fallback restore pops Kitty keyboard stack BEFORE
    //    leaving alternate screen and wraps DECOM reset in DECSC/DECRC.
    for ([_][]const u8{ abnormal_exit_restore, progress_abnormal_exit_restore }) |seq| {
        const pop = std.mem.find(u8, seq, "\x1b[<u") orelse return error.TestUnexpectedResult;
        const leave_alt = std.mem.find(u8, seq, "\x1b[?1049l") orelse return error.TestUnexpectedResult;
        try std.testing.expect(pop < leave_alt);
        try std.testing.expect(std.mem.find(u8, seq, "\x1b7\x1b[?6l\x1b8") != null);
    }
    try std.testing.expect(std.mem.find(u8, tmux_abnormal_exit_restore, "\x1b7\x1b[?6l\x1b8") != null);

    // 5. After a shrink resize (80x24 -> 54x12) with an active spinner row above
    //    the committed cursor, unanchored cleanup moves up by the committed
    //    offset (2 rows), NOT clamped to the new 12-row height and NOT 0 rows.
    shell.committed_frame_layout.terminal_rows = 24;
    shell.committed_frame_layout.terminal_cols = 80;
    shell.layout.rows = 12;
    shell.layout.cols = 54;
    shell.footer_viewport.geometry.activity_row = 20;
    shell.footer_viewport.geometry.top = 22;
    shell.footer_viewport.cursor = .{ .row = 22, .col = 3 };
    shell.recordCommittedPrimaryCleanupOffset();
    try std.testing.expect(!primaryScreenCleanupAnchorValid(&shell));
    try std.testing.expectEqual(@as(u16, 2), unanchoredCleanupRowsAboveCursor(&shell));
    // Even after a resize invalidates `footer_viewport.has_frame` (e.g. while on alt screen),
    // the recorded primary cleanup offset survives so stale `• Working` rows still erase.
    shell.footer_viewport.has_frame = false;
    shell.committed_frame_layout = .{};
    try std.testing.expectEqual(@as(u16, 2), unanchoredCleanupRowsAboveCursor(&shell));
}

test "lifecycle terminal writer updates bytes metrics and shadow" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "lifecycle.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 8,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    try writeLifecycleTerminalBytes(&shell, &metrics, "x");
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 32);
    defer alloc.free(bytes);

    try std.testing.expectEqualStrings("x", bytes);
    try std.testing.expectEqual(@as(usize, 1), metrics.ansi_bytes);
    try std.testing.expectEqual(@as(u21, 'x'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "approval alternate screen lifecycle restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "approval-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};
    try writeLifecycleTerminalBytes(&shell, &metrics, "normal");

    try enterApprovalScreen(&terminal, &shell, &metrics);
    try enterApprovalScreen(&terminal, &shell, &metrics);
    try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
    try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
    try writeLifecycleTerminalBytes(&shell, &metrics, "approval");
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006l"));
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u21, 'n'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "alternate screen pushes kitty keyboard flags on enter and pops before leave outside tmux" {
    if (io_mod.getenv("TMUX") != null) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "alt-kitty.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    try enterFullTranscriptScreen(&terminal, &shell, &metrics);
    try leaveFullTranscriptScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[?1049h\x1b[>1u") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[<u\x1b[?1049l") != null);
}

test "approval inline restore keeps ownership armed until frame commit" {
    var terminal = TerminalState{
        .alternate_screen_owner = .file_approval,
        .alternate_mouse_tracking_active = true,
        .alternate_frame_layout = .{ .layout_id = 51 },
    };

    switch (approvalInlineRestoreTransition(&terminal)) {
        .none => return error.TestExpectedApprovalRestore,
        .restore_normal_screen => |restore| {
            try std.testing.expect(restore.mouse_tracking_active);
        },
    }
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u64, 51), terminal.alternate_frame_layout.layout_id);

    var shell = TranscriptRuntime{ .stdout_file = std.Io.File.stdout() };
    defer shell.deinit(std.testing.allocator);
    try shell.screen_paint_cut.appendSlice(std.testing.allocator, "\x1b[?25l");
    commitApprovalInlineRestore(&terminal, &shell);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expectEqual(
        terminal_diff.FrameTerminalTransition.none,
        approvalInlineRestoreTransition(&terminal),
    );
}

test "full transcript alternate screen preserves native selection and restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "full-transcript-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{
        .alternate_frame_layout = .{ .layout_id = 41 },
    };
    try enterFullTranscriptScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try enterFullTranscriptScreen(&terminal, &shell, &metrics);
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    terminal.alternate_frame_layout.layout_id = 42;
    try leaveFullTranscriptScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try leaveFullTranscriptScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "\x1b[?1006l"));
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
}

test "skills menu alternate screen lifecycle restores the shadow terminal once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "skills-menu-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};
    try enterCatalogMenuScreen(&terminal, &shell, &metrics);
    try enterCatalogMenuScreen(&terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "skills");
    try leaveCatalogMenuScreen(&terminal, &shell, &metrics);
    try leaveCatalogMenuScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expect(!terminal.catalogMenuScreenActive());
    try std.testing.expectEqual(@as(u21, ' '), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "full transcript handoff to approval reuses the alternate screen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "full-transcript-to-approval-screen.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};
    try writeLifecycleTerminalBytes(&shell, &metrics, "normal");
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "viewer");
    try std.testing.expect(shell.fullTranscriptActive());
    terminal.alternate_frame_layout.layout_id = 43;
    try handoffFullTranscriptToApproval(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(u64, 0), terminal.alternate_frame_layout.layout_id);
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try writeLifecycleTerminalBytes(&shell, &metrics, "approval");
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 256);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006l"));
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expectEqual(@as(u21, 'n'), shell.shadow_vt.?.cellAt(1, 1).?.codepoint);
}

test "full transcript transitions own terminal and projection together" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "full-transcript-transition.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal = TerminalState{};

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.active,
        fullTranscriptLifecycleState(&terminal, &shell),
    );
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);

    try handoffFullTranscriptToApproval(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&terminal, &shell),
    );
    try std.testing.expect(terminal.fileApprovalScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(terminal.alternate_mouse_tracking_active);
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try std.testing.expect(!terminal.fileApprovalScreenActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    shell.render_requests.clearReason(.footer);
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(!shell.fullTranscriptActive());
    try std.testing.expect(!terminal.alternate_mouse_tracking_active);
    try std.testing.expect(!shell.transcript_band_dirty);
    try std.testing.expect(!shell.render_requests.hasReason(.transcript));
    try std.testing.expect(shell.render_requests.hasReason(.footer));

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    shell.layout.cols += 1;
    shell.terminal_reset_pending = true;
    shell.resize_history_row_delta = 12;
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(shell.transcript_band_dirty);
    try std.testing.expect(shell.render_requests.hasReason(.transcript));
    try std.testing.expect(shell.terminal_reset_pending);
    try std.testing.expectEqual(@as(?i32, null), shell.resize_history_row_delta);
    shell.layout.cols -= 1;
    shell.terminal_reset_pending = false;
    shell.transcript_band_dirty = false;
    shell.render_requests.clearReason(.transcript);

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    shell.markTranscriptContentDirty();
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expect(shell.transcript_band_dirty);
    try std.testing.expect(shell.render_requests.hasReason(.transcript));

    shell.stdout_file.close(io_mod.getIo());
    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 512);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\x1b[?1049h"));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, bytes, "\x1b[?1049l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1000l"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?1006l"));
}

test "full transcript drift recovery is explicit and scoped to lifecycle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const terminal_only_path = "terminal-only.out";
    const terminal_only_file = try tmp.dir.createFile(io_mod.getIo(), terminal_only_path, .{ .truncate = true });
    var terminal_only_shell = TranscriptRuntime{
        .stdout_file = terminal_only_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer terminal_only_shell.deinit(alloc);
    try terminal_only_shell.enableShadowVt(alloc);

    var metrics = Metrics{};
    var terminal_only = TerminalState{ .alternate_screen_owner = .full_transcript };
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.terminal_only,
        fullTranscriptLifecycleState(&terminal_only, &terminal_only_shell),
    );
    try std.testing.expect(try recoverFullTranscriptDriftBeforeRender(
        alloc,
        &terminal_only,
        &terminal_only_shell,
        &metrics,
    ));
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&terminal_only, &terminal_only_shell),
    );
    terminal_only_shell.stdout_file.close(io_mod.getIo());

    var terminal_only_read = try tmp.dir.openFile(io_mod.getIo(), terminal_only_path, .{});
    defer terminal_only_read.close(io_mod.getIo());
    const terminal_only_bytes = try io_mod.readFileToEnd(alloc, &terminal_only_read, 64);
    defer alloc.free(terminal_only_bytes);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(
            u8,
            terminal_only_bytes,
            ui_terminal.alternate_screen_leave_sequence,
        ),
    );

    const projection_only_path = "projection-only.out";
    const projection_only_file = try tmp.dir.createFile(io_mod.getIo(), projection_only_path, .{ .truncate = true });
    var projection_only_shell = TranscriptRuntime{
        .stdout_file = projection_only_file,
        .layout = terminal_only_shell.layout,
    };
    defer projection_only_shell.deinit(alloc);
    setFullTranscriptProjection(alloc, &projection_only_shell, .full);

    var projection_only = TerminalState{};
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.projection_only,
        fullTranscriptLifecycleState(&projection_only, &projection_only_shell),
    );
    try std.testing.expect(try recoverFullTranscriptDriftBeforeRender(
        alloc,
        &projection_only,
        &projection_only_shell,
        &metrics,
    ));
    try std.testing.expectEqual(
        FullTranscriptLifecycleState.inactive,
        fullTranscriptLifecycleState(&projection_only, &projection_only_shell),
    );
    projection_only_shell.stdout_file.close(io_mod.getIo());

    var projection_only_read = try tmp.dir.openFile(io_mod.getIo(), projection_only_path, .{});
    defer projection_only_read.close(io_mod.getIo());
    const projection_only_bytes = try io_mod.readFileToEnd(alloc, &projection_only_read, 64);
    defer alloc.free(projection_only_bytes);
    try std.testing.expectEqual(
        @as(usize, 0),
        std.mem.count(
            u8,
            projection_only_bytes,
            ui_terminal.alternate_screen_leave_sequence,
        ),
    );
}

test "abnormal exit restoration leaves the alternate screen" {
    try std.testing.expect(std.mem.startsWith(u8, abnormal_exit_restore, "\x1b[?2026l"));
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?2026l").? <
        std.mem.find(u8, abnormal_exit_restore, ui_terminal.alternate_screen_leave_sequence).?);
    try std.testing.expect(std.mem.startsWith(
        u8,
        normal_exit_restore,
        ui_terminal.theme_notification_disable_sequence ++ "\x1b[?2026l",
    ));
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?1000l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?1006l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?1049l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?2031l") != null);
    try std.testing.expect(std.mem.find(u8, normal_exit_restore, "\x1b[?2031l") != null);
}

/// The close signals in the order of `startCloseSignalsForTest`.
const test_close_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

/// Starts each of `test_close_signals` with the handler in `starts`, so a
/// test does not depend on what the test process inherited, and returns what
/// each had, for `restoreCloseSignalsForTest`.
fn startCloseSignalsForTest(starts: [test_close_signals.len]?std.posix.Sigaction.handler_fn) [test_close_signals.len]std.posix.Sigaction {
    var saved: [test_close_signals.len]std.posix.Sigaction = undefined;
    for (test_close_signals, starts, &saved) |sig, start, *old| {
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = start }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(sig, &action, old);
    }
    return saved;
}

fn restoreCloseSignalsForTest(saved: [test_close_signals.len]std.posix.Sigaction) void {
    for (test_close_signals, saved) |sig, old| std.posix.sigaction(sig, &old, null);
}

const at_default_for_test: [test_close_signals.len]?std.posix.Sigaction.handler_fn = @splat(std.posix.SIG.DFL);

test "installed close handlers cover SIGINT as they cover SIGTERM" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    const saved = startCloseSignalsForTest(at_default_for_test);
    defer restoreCloseSignalsForTest(saved);
    // The install starts the closer and the uninstall claims the end of fx,
    // so a later test starts from neither.
    defer closer.resetForTest();

    installAbnormalExitHandlersWithProgress(null, false, std.mem.zeroes(std.posix.termios));
    defer uninstallAbnormalExitHandlers();

    var int_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &int_action);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closer.handler), int_action.handler.handler);
}

test "uninstalling the close handlers keeps SIGINT's close handler" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    const saved = startCloseSignalsForTest(at_default_for_test);
    defer restoreCloseSignalsForTest(saved);
    defer closer.resetForTest();

    installAbnormalExitHandlersWithProgress(null, false, std.mem.zeroes(std.posix.termios));
    uninstallAbnormalExitHandlers();

    var int_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.INT, null, &int_action);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closer.handler), int_action.handler.handler);
}

/// Takes `sig` as its close handler does before any closer thread can wake,
/// so the save has not begun, installs the close handlers, and reports
/// whether the uninstall then waits for the closer instead of returning.
fn uninstallWaitsAfterCloseForTest(sig: std.posix.SIG) !bool {
    closer.resetForTest();
    defer closer.resetForTest();
    closer.handler(sig);
    installAbnormalExitHandlersWithProgress(null, false, std.mem.zeroes(std.posix.termios));
    const Uninstaller = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            uninstallAbnormalExitHandlers();
            self.returned.store(true, .seq_cst);
        }
    };
    var uninstaller = Uninstaller{};
    // An owned task, awaited below (RULES.md D7).
    var task = try std.testing.io.concurrent(Uninstaller.run, .{&uninstaller});
    while (closer.heldClaimsForTest() == 0 and !uninstaller.returned.load(.seq_cst)) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    const held = closer.heldClaimsForTest() == 1 and !uninstaller.returned.load(.seq_cst);
    // Gives the claim back, as only a test can, so the uninstall ends.
    closer.resetForTest();
    task.await(std.testing.io);
    return held;
}

test "uninstalling the close handlers waits for the closer once fx took a close signal, even before its save" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    const saved = startCloseSignalsForTest(at_default_for_test);
    defer restoreCloseSignalsForTest(saved);
    // The shutdown neither ended fx nor gave SIGTERM and SIGHUP back.
    try std.testing.expect(try uninstallWaitsAfterCloseForTest(.TERM));
}

test "the close handlers leave each close signal that fx's parent ignored, and the uninstall keeps it ignored" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    const ignored: [test_close_signals.len]?std.posix.Sigaction.handler_fn = @splat(std.posix.SIG.IGN);
    const saved = startCloseSignalsForTest(ignored);
    defer restoreCloseSignalsForTest(saved);
    defer closer.resetForTest();

    installAbnormalExitHandlersWithProgress(null, false, std.mem.zeroes(std.posix.termios));
    var during: [test_close_signals.len]std.posix.Sigaction = undefined;
    for (test_close_signals, &during) |sig, *now| std.posix.sigaction(sig, null, now);
    uninstallAbnormalExitHandlers();
    var after: [test_close_signals.len]std.posix.Sigaction = undefined;
    for (test_close_signals, &after) |sig, *now| std.posix.sigaction(sig, null, now);

    // `handler` is an untagged C union, so compare the handler pointer, the field the install sets.
    for (during, after) |now, later| {
        try std.testing.expect(now.handler.handler == std.posix.SIG.IGN);
        try std.testing.expect(later.handler.handler == std.posix.SIG.IGN);
    }
}

test "with SIGTERM and SIGHUP ignored, the uninstall still waits for the closer once fx took SIGINT" {
    if (!shell_runtime.supports_resize_signal) return error.SkipZigTest;
    const saved = startCloseSignalsForTest(.{ std.posix.SIG.IGN, std.posix.SIG.IGN, std.posix.SIG.DFL });
    defer restoreCloseSignalsForTest(saved);
    try std.testing.expect(try uninstallWaitsAfterCloseForTest(.INT));
}

test "the close path puts back the tty mode fx found at startup" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);

    const found = try io_mod.tcgetattr(pty.slave);
    found_termios = found;
    defer found_termios = null;

    var raw = found;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    try io_mod.tcsetattr(pty.slave, .NOW, raw);

    restoreFoundTty(pty.slave);

    const after = try io_mod.tcgetattr(pty.slave);
    try std.testing.expectEqual(found.lflag.ICANON, after.lflag.ICANON);
    try std.testing.expectEqual(found.lflag.ECHO, after.lflag.ECHO);
    try std.testing.expectEqual(found.lflag.ISIG, after.lflag.ISIG);
}

test "shutdown release test controls require both absolute paths" {
    try std.testing.expect(shutdownReleaseControls("/tmp/held", null) == null);
    try std.testing.expect(shutdownReleaseControls(null, "/tmp/release") == null);
    try std.testing.expect(shutdownReleaseControls("/tmp/held", "/tmp/release") != null);
}

const noop_terminal_title: host.TerminalTitle = .{
    .set_fn = struct {
        fn ignore(_: ?*anyopaque, _: []const u8) void {}
    }.ignore,
    .clear_fn = struct {
        fn ignore(_: ?*anyopaque) void {}
    }.ignore,
};

test "shutdownInteractiveShell keeps TERM and HUP close handlers until after disableRawMode" {
    if (!shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);

    const saved = startCloseSignalsForTest(at_default_for_test);
    defer restoreCloseSignalsForTest(saved);

    const found = try io_mod.tcgetattr(pty.slave);
    defer closer.resetForTest();
    installAbnormalExitHandlersWithProgress(null, false, found);
    defer uninstallAbnormalExitHandlers();
    defer found_termios = null;

    var raw = found;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.lflag.ISIG = false;
    try io_mod.tcsetattr(pty.slave, .NOW, raw);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "shut.out", .{ .truncate = true });
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{
        .stdin_fd = pty.slave,
        .original_termios = found,
        .raw_enabled = true,
    };

    const Probe = struct {
        var saw_term_during_raw: bool = false;
        var saw_hup_during_raw: bool = false;
        fn check() void {
            var act_term: std.posix.Sigaction = undefined;
            var act_hup: std.posix.Sigaction = undefined;
            std.posix.sigaction(std.posix.SIG.TERM, null, &act_term);
            std.posix.sigaction(std.posix.SIG.HUP, null, &act_hup);
            saw_term_during_raw = act_term.handler.handler == closer.handler;
            saw_hup_during_raw = act_hup.handler.handler == closer.handler;
        }
    };
    Probe.saw_term_during_raw = false;
    Probe.saw_hup_during_raw = false;
    before_disable_raw_test_hook = Probe.check;
    defer before_disable_raw_test_hook = null;

    shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
    shell.stdout_file.close(io_mod.getIo());

    try std.testing.expect(Probe.saw_term_during_raw);
    try std.testing.expect(Probe.saw_hup_during_raw);
    try std.testing.expect(!terminal.raw_enabled);
    const after_tty = try io_mod.tcgetattr(pty.slave);
    try std.testing.expectEqual(found.lflag.ICANON, after_tty.lflag.ICANON);
    try std.testing.expectEqual(found.lflag.ECHO, after_tty.lflag.ECHO);
    try std.testing.expectEqual(found.lflag.ISIG, after_tty.lflag.ISIG);

    var term_after: std.posix.Sigaction = undefined;
    var hup_after: std.posix.Sigaction = undefined;
    var int_after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &term_after);
    std.posix.sigaction(std.posix.SIG.HUP, null, &hup_after);
    std.posix.sigaction(std.posix.SIG.INT, null, &int_after);
    try std.testing.expectEqual(std.posix.SIG.DFL, term_after.handler.handler);
    try std.testing.expectEqual(std.posix.SIG.DFL, hup_after.handler.handler);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closer.handler), int_after.handler.handler);
}

test "shutdownInteractiveShellForProcessExit keeps TERM and HUP close handlers until uninstall" {
    if (!shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);

    const saved = startCloseSignalsForTest(at_default_for_test);
    defer restoreCloseSignalsForTest(saved);

    const found = try io_mod.tcgetattr(pty.slave);
    defer closer.resetForTest();
    installAbnormalExitHandlersWithProgress(null, false, found);
    defer uninstallAbnormalExitHandlers();
    defer found_termios = null;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "shut-pe.out", .{ .truncate = true });
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{
        .stdin_fd = pty.slave,
        .original_termios = found,
        .raw_enabled = true,
    };

    shutdownInteractiveShellForProcessExit(&terminal, &shell, &metrics, noop_terminal_title, .clear_all);
    shell.stdout_file.close(io_mod.getIo());
    try std.testing.expect(!terminal.raw_enabled);

    var term_mid: std.posix.Sigaction = undefined;
    var hup_mid: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &term_mid);
    std.posix.sigaction(std.posix.SIG.HUP, null, &hup_mid);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closer.handler), term_mid.handler.handler);
    try std.testing.expectEqual(@as(?std.posix.Sigaction.handler_fn, closer.handler), hup_mid.handler.handler);

    uninstallAbnormalExitHandlers();
    var term_end: std.posix.Sigaction = undefined;
    var hup_end: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &term_end);
    std.posix.sigaction(std.posix.SIG.HUP, null, &hup_end);
    try std.testing.expectEqual(std.posix.SIG.DFL, term_end.handler.handler);
    try std.testing.expectEqual(std.posix.SIG.DFL, hup_end.handler.handler);
}

test "every exit and suspend gives the terminal its own background back" {
    for ([_][]const u8{
        normal_exit_restore,
        progress_normal_exit_restore,
        tmux_normal_exit_restore,
        abnormal_exit_restore,
        progress_abnormal_exit_restore,
        tmux_abnormal_exit_restore,
    }) |restore| {
        try std.testing.expect(std.mem.find(u8, restore, ui_terminal.background_reset_sequence) != null);
    }
}

test "a Ctrl+Z stop that an ignored SIGTSTP discards is traced before the raise" {
    if (comptime !shell_runtime.supports_resize_signal) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "app");

    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, &ignore, &previous);
    defer std.posix.sigaction(std.posix.SIG.TSTP, &previous, null);
    stopForJobControl();

    const trace_text = switch (io_mod.readRegularFile(alloc, trace_path, 64 * 1024)) {
        .bytes => |bytes| bytes,
        else => return error.TestExpectedBytes,
    };
    defer alloc.free(trace_text);
    try std.testing.expect(std.mem.find(u8, trace_text, "[app] event=suspend_stop_likely_discarded dropped=ctrl_z_stop reason=ignored") != null);
}

test "a suspend gives the terminal its own colors back and the shadow forgets them, so resume sets them again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "suspend.out", .{ .truncate = true, .read = true });
    defer out_file.close(io_mod.getIo());
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{ .rows = 4, .cols = 16, .content_bottom = 1, .divider_top_row = 1, .input_row = 2 },
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    // What a committed frame of a theme with both colors gave the terminal.
    try shell.shadow_vt.?.feed("\x1b]10;#c80df5\x1b\\\x1b]11;#0b3d0b\x1b\\");
    var terminal = TerminalState{};
    var metrics = Metrics{};

    _ = suspendTerminalForJobControlWithInput(&terminal, &shell, &metrics, true);

    var bytes: [4096]u8 = undefined;
    const written = bytes[0..try out_file.readPositionalAll(io_mod.getIo(), &bytes, 0)];
    try std.testing.expect(std.mem.find(u8, written, ui_terminal.foreground_reset_sequence) != null);
    try std.testing.expect(std.mem.find(u8, written, ui_terminal.background_reset_sequence) != null);
    try std.testing.expectEqual(@as(?u24, null), shell.shadow_vt.?.default_foreground);
    try std.testing.expectEqual(@as(?u24, null), shell.shadow_vt.?.default_background);
}

test "a resume holds frames in a terminal larger than fx draws, and draws at a size that fits again" {
    if (!shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    // `native_session.resizeFd` knows the window size request on these two.
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const native_session = @import("../terminal/native_session.zig");
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "resume.out", .{ .truncate = true });
    defer out_file.close(io_mod.getIo());

    const footer_rows: u16 = 4;
    const before = try ui_terminal.layoutFromSize(30, 120, footer_rows);
    var shell = TranscriptRuntime{ .stdout_file = out_file, .layout = before, .owned_top_row = 1, .has_committed_frame = true };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{ .stdin_fd = pty.slave };

    // The terminal grew past what fx draws while fx was stopped.
    try native_session.resizeFd(pty.master, .{ .columns = 4, .rows = 65535 });
    try resumeTerminalAfterJobControl(&terminal, &shell, &metrics, footer_rows, false, .{}, null);
    terminal.disableRawMode();
    try std.testing.expect(shell.terminal_dimensions_invalid);
    try std.testing.expectEqual(before, shell.layout);

    // It fits again by the next resume, and no resize signal said so.
    try native_session.resizeFd(pty.master, .{ .columns = 100, .rows = 40 });
    try resumeTerminalAfterJobControl(&terminal, &shell, &metrics, footer_rows, false, .{}, null);
    terminal.disableRawMode();
    try std.testing.expect(!shell.terminal_dimensions_invalid);
    try std.testing.expectEqual(try ui_terminal.layoutFromSize(40, 100, footer_rows), shell.layout);
}

test "a resume into another size records it on the tape, and one fx keeps or refuses records nothing" {
    // A session recorded with FX_RECORD and resized while fx is stopped
    // replays the frames after `fg` at the new size.
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const tape_path = try std.Io.Dir.path.join(alloc, &.{ dir, "resume.fxtape" });
    defer alloc.free(tape_path);
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "resume.out", .{ .truncate = true });
    defer out_file.close(io_mod.getIo());

    record_tape.shutdown();
    defer record_tape.shutdown();
    try record_tape.configureWithOptions(alloc, tape_path, 120, 30, "vtest", false, false, true);

    const footer_rows: u16 = 4;
    var shell = TranscriptRuntime{ .stdout_file = out_file, .layout = try ui_terminal.layoutFromSize(30, 120, footer_rows) };
    defer shell.deinit(alloc);
    adoptResumedLayout(&shell, ui_terminal.layoutFromSize(30, 120, footer_rows));
    adoptResumedLayout(&shell, ui_terminal.layoutFromSize(65535, 4, footer_rows));
    try std.testing.expect(shell.terminal_dimensions_invalid);
    adoptResumedLayout(&shell, ui_terminal.layoutFromSize(40, 100, footer_rows));
    record_tape.shutdown();

    var tape = try tmp.dir.openFile(io_mod.getIo(), "resume.fxtape", .{});
    defer tape.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &tape, 4096);
    defer alloc.free(bytes);
    var parser = try record_tape.Parser.init(bytes);
    const frame = (try parser.next()) orelse return error.TestExpectedResizeFrame;
    try std.testing.expectEqual(record_tape.Kind.resize, frame.kind);
    try std.testing.expectEqual(@as(usize, 4), frame.payload.len);
    try std.testing.expectEqual(@as(u16, 100), std.mem.readInt(u16, frame.payload[0..2], .little));
    try std.testing.expectEqual(@as(u16, 40), std.mem.readInt(u16, frame.payload[2..4], .little));
    try std.testing.expect((try parser.next()) == null);
}

test "exit and suspend restoration clear the program status record" {
    for ([_][]const u8{
        normal_exit_restore,
        progress_normal_exit_restore,
        tmux_normal_exit_restore,
        abnormal_exit_restore,
        progress_abnormal_exit_restore,
        tmux_abnormal_exit_restore,
    }) |restore| {
        try std.testing.expect(std.mem.find(u8, restore, program_status.clear_sequence) != null);
    }
}

test "an update restart's exit restore keeps the root status record and restores the rest as a quit does" {
    const alloc = std.testing.allocator;
    for ([_]?[]const u8{ null, "tmux" }) |tmux| {
        for ([_]bool{ false, true }) |progress_enabled| {
            const restart = exitRestoreSequence(.keep_root, tmux, progress_enabled);
            const quit = exitRestoreSequence(.clear_all, tmux, progress_enabled);
            try std.testing.expect(std.mem.find(u8, restart, program_status.clear_sequence) == null);
            const expected = try std.mem.replaceOwned(u8, alloc, quit, program_status.clear_sequence, program_status.subagent_records_clear_sequence);
            defer alloc.free(expected);
            try std.testing.expectEqualStrings(expected, restart);
        }
    }
}

test "an update restart's exit gives the terminal back with the root status record kept for the next fx" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);
    const found = try io_mod.tcgetattr(pty.slave);
    defer terminal_given_back.store(false, .seq_cst);
    defer status_record_kept.store(false, .seq_cst);

    for ([_]ExitRecords{ .clear_all, .keep_root }) |records| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const out_path = "exit-records.out";
        const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
        var shell = TranscriptRuntime{ .stdout_file = out_file };
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var terminal = TerminalState{ .stdin_fd = pty.slave, .original_termios = found, .raw_enabled = true };

        shutdownInteractiveShellForProcessExit(&terminal, &shell, &metrics, noop_terminal_title, records);
        shell.stdout_file.close(io_mod.getIo());

        var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
        defer read_file.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
        defer alloc.free(bytes);
        try std.testing.expectEqual(records == .clear_all, std.mem.find(u8, bytes, program_status.clear_sequence) != null);
        try std.testing.expectEqual(records == .keep_root, std.mem.find(u8, bytes, program_status.subagent_records_clear_sequence) != null);
        try std.testing.expectEqual(records == .keep_root, status_record_kept.load(.acquire));
    }
}

test "exit restoration clears OSC 9;4 only when progress reporting is enabled outside tmux and abnormal exits clear OSC 0 title" {
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequenceWithProgress(null, true), terminal_progress.clear_sequence) != null);
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequenceWithProgress(null, false), terminal_progress.clear_sequence) == null);
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequenceWithProgress("tmux", true), terminal_progress.clear_sequence) == null);

    try std.testing.expect(std.mem.find(u8, progress_abnormal_exit_restore, terminal_progress.clear_sequence) != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, terminal_progress.clear_sequence) == null);
    try std.testing.expect(std.mem.find(u8, tmux_abnormal_exit_restore, terminal_progress.clear_sequence) == null);

    for ([_][]const u8{
        abnormal_exit_restore,
        progress_abnormal_exit_restore,
        tmux_abnormal_exit_restore,
    }) |restore| {
        try std.testing.expect(std.mem.find(u8, restore, ui_render.terminal_title_clear_sequence) != null);
    }
}

test "terminal keyboard stack restore stays paired with enable policy" {
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequenceWithProgress(null, false), "\x1b[<u") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[<u") != null);
    try std.testing.expect(std.mem.find(u8, normalExitRestoreSequenceWithProgress(null, false), "\x1b[?5522l") != null);
    try std.testing.expect(std.mem.find(u8, abnormal_exit_restore, "\x1b[?5522l") != null);

    const tmux_restore = normalExitRestoreSequenceWithProgress("", false);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[<u") == null);
    try std.testing.expect(std.mem.find(u8, tmux_abnormal_exit_restore, "\x1b[<u") == null);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[?5522l") == null);
    try std.testing.expect(std.mem.find(u8, tmux_abnormal_exit_restore, "\x1b[?5522l") == null);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[?2004l") != null);
    try std.testing.expect(std.mem.find(u8, tmux_restore, "\x1b[>4;0m") != null);
}

test "every exit returns the default text color a theme set" {
    for ([_][]const u8{
        normalExitRestoreSequenceWithProgress(null, false),
        normalExitRestoreSequenceWithProgress("", false),
        abnormal_exit_restore,
        tmux_abnormal_exit_restore,
    }) |restore| {
        try std.testing.expect(std.mem.find(u8, restore, ui_terminal.foreground_reset_sequence) != null);
    }
}

test "launch scrollback push creates top-of-viewport space" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "launch.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    try pushLaunchRowsIntoScrollback(&shell, &metrics, 3);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expectEqualStrings("\x1b[24;1H\n\n\n", bytes);
}

test "prepare startup viewport scrolls only the rows that do not fit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const fits_path = "fits.out";
    const fits_file = try tmp.dir.createFile(io_mod.getIo(), fits_path, .{ .truncate = true });
    var fits_shell = TranscriptRuntime{
        .stdout_file = fits_file,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
    };
    defer fits_shell.deinit(alloc);

    var metrics = Metrics{};
    var fits_launch_row: u16 = 6;
    const fits_reservation = try prepareStartupViewport(&fits_shell, &metrics, &fits_launch_row, 11);
    fits_shell.stdout_file.close(io_mod.getIo());

    var fits_read = try tmp.dir.openFile(io_mod.getIo(), fits_path, .{});
    defer fits_read.close(io_mod.getIo());
    const fits_bytes = try io_mod.readFileToEnd(alloc, &fits_read, 1024);
    defer alloc.free(fits_bytes);

    try std.testing.expectEqual(@as(u16, 6), fits_launch_row);
    try std.testing.expectEqual(@as(u16, 11), fits_reservation);
    try std.testing.expectEqualStrings("", fits_bytes);

    const low_path = "low.out";
    const low_file = try tmp.dir.createFile(io_mod.getIo(), low_path, .{ .truncate = true });
    var low_shell = TranscriptRuntime{
        .stdout_file = low_file,
        .layout = fits_shell.layout,
    };
    defer low_shell.deinit(alloc);

    var low_launch_row: u16 = 15;
    const low_reservation = try prepareStartupViewport(&low_shell, &metrics, &low_launch_row, 11);
    low_shell.stdout_file.close(io_mod.getIo());

    var low_read = try tmp.dir.openFile(io_mod.getIo(), low_path, .{});
    defer low_read.close(io_mod.getIo());
    const low_bytes = try io_mod.readFileToEnd(alloc, &low_read, 1024);
    defer alloc.free(low_bytes);

    try std.testing.expectEqual(@as(u16, 10), low_launch_row);
    try std.testing.expectEqual(@as(u16, 11), low_reservation);
    try std.testing.expectEqualStrings("\x1b[24;1H\n\n\n\n\n", low_bytes);
}

test "prepare startup viewport with welcome reservation does not push ten blank lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "bottom.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 49,
            .cols = 146,
            .content_bottom = 45,
            .divider_top_row = 46,
            .input_row = 47,
        },
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    var launch_row: u16 = 45;
    _ = try prepareStartupViewport(&shell, &metrics, &launch_row, ui_render.welcome_message_reserved_rows);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(u16, 2), ui_render.welcome_message_reserved_rows);
    try std.testing.expectEqual(@as(u16, 44), launch_row);
    try std.testing.expectEqualStrings("\x1b[49;1H\n", bytes);
}

test "finishLaunchViewport does not wait for a silent terminal before the first frame" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer {
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
    }

    const out_path = "silent_launch.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 49,
            .cols = 146,
            .content_bottom = 45,
            .divider_top_row = 46,
            .input_row = 47,
        },
    };
    defer shell.deinit(alloc);

    var terminal = TerminalState{ .stdin_fd = pipe[0] };
    var metrics = Metrics{};
    var launch: LaunchCursor = .{};
    const started_ms = io_mod.milliTimestamp();
    launch.noteAsked(started_ms);

    try finishLaunchViewport(.{
        .terminal = &terminal,
        .shell = &shell,
        .metrics = &metrics,
        .launch_cursor = &launch,
        .startup_min_body_rows = ui_render.welcome_message_reserved_rows,
    });
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expect(elapsed_ms < 200);
    try std.testing.expect(launch.waiting());
    try std.testing.expect(shell.provisional_launch != null);
    try std.testing.expectEqual(@as(u16, 1), shell.owned_top_row);
    try std.testing.expectEqualStrings("", bytes);
}

test "finishLaunchViewport leaves pending terminal bytes in wire order for the event loop" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer {
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
    }
    const pending = "a\x1b[20";
    try std.testing.expectEqual(@as(isize, pending.len), std.c.write(pipe[1], pending.ptr, pending.len));

    const out_path = "wire_order_launch.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
    };
    defer shell.deinit(alloc);

    var terminal = TerminalState{ .stdin_fd = pipe[0] };
    var metrics = Metrics{};
    var launch: LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());

    try finishLaunchViewport(.{
        .terminal = &terminal,
        .shell = &shell,
        .metrics = &metrics,
        .launch_cursor = &launch,
        .startup_min_body_rows = ui_render.welcome_message_reserved_rows,
    });
    shell.stdout_file.close(io_mod.getIo());

    // Prereading into `launch.held` + `launch.probe` would split the letter and
    // paste-start prefix across two queues; all bytes stay in the terminal for
    // the event loop's single ordered pipeline.
    try std.testing.expectEqualStrings("", launch.heldBytes());
    try std.testing.expect(!launch.hasPendingCandidate());
    var read_back: [16]u8 = undefined;
    const n = try std.posix.read(pipe[0], &read_back);
    try std.testing.expectEqualStrings(pending, read_back[0..n]);
}

test "shutdown cleanup erases from footer frame top after frame commit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
        },
        .cursor_row = 6,
        .cursor_col = 1,
        .has_committed_frame = true,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{
        .top = 21,
        .top_divider = 21,
        .input_base = 22,
        .hint = 24,
    };

    var metrics = Metrics{};
    emitShutdownCleanupAndResume(&shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[6;1H\x1b[J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[21;1H\x1b[J") != null);
}

test "shutdown cleanup before first frame leaves existing screen untouched" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown_unpainted.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = .{
            .rows = 49,
            .cols = 146,
            .content_bottom = 45,
            .divider_top_row = 46,
            .input_row = 47,
        },
        .cursor_row = 35,
        .cursor_col = 1,
        .has_committed_frame = false,
    };
    defer shell.deinit(alloc);

    var metrics = Metrics{};
    emitShutdownCleanupAndResume(&shell, &metrics);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 1024);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[35;1H") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[J") == null);
    try std.testing.expect(std.mem.findScalar(u8, bytes, '\n') == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[?25h") != null);
}

fn layoutForShutdownTest(cols: u16, rows: u16) types.Layout {
    const input_row = if (rows > 2) rows - 2 else 1;
    const divider_top_row = if (rows > 3) rows - 3 else 1;
    const content_bottom = if (divider_top_row > 1) divider_top_row - 1 else 1;
    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = content_bottom,
        .divider_top_row = divider_top_row,
        .input_row = input_row,
    };
}

fn seedPrimaryScreenForLeaveTest(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    footer_top: u16,
) !void {
    try shell.enableShadowVt(alloc);
    try writeLifecycleTerminalBytes(
        shell,
        metrics,
        "\x1b[?2004h\x1b[?1004h" ++
            "\x1b[1;1H$ echo before-fx" ++
            "\x1b[2;1Hbefore-fx" ++
            "\x1b[4;1HCONVERSATION_LINE_ONE" ++
            "\x1b[5;1HCONVERSATION_SENTINEL" ++
            "\x1b[8;1H┃ " ++
            "\x1b[10;1Hauto · test-model" ++
            "\x1b[8;3H",
    );
    shell.has_committed_frame = true;
    shell.committed_frame_layout = .{
        .terminal_rows = shell.layout.rows,
        .terminal_cols = shell.layout.cols,
    };
    shell.cursor_row = 6;
    shell.cursor_col = 1;
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{
        .top = footer_top,
        .top_divider = footer_top,
        .input_base = 8,
        .hint = 10,
    };
}

test "shutdown from resized full transcript after debounce keeps primary conversation and restores modes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown_resized_ctrlo_settled.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = layoutForShutdownTest(80, 24),
    };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 7);
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "\x1b[2J\x1b[1;1HFull transcript view");

    const next_layout = layoutForShutdownTest(54, 12);
    try shell.shadow_vt.?.resize(next_layout.cols, next_layout.rows);
    try resize_runtime.applyResizeWithLayoutResolved(&shell, &metrics, next_layout, false, null);
    try resize_runtime.applyResizeWithLayoutResolved(&shell, &metrics, next_layout, true, null);
    try std.testing.expect(shell.terminal_reset_pending);
    try std.testing.expect(!shell.footer_viewport.has_frame);
    try std.testing.expectEqual(@as(u16, 1), shell.cursor_row);

    shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
    try writeLifecycleTerminalBytes(&shell, &metrics, "Resume this session with:\r\nfx --resume test-session\r\n");
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[?1049l") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[1;1H\x1b[J") == null);
    try std.testing.expect(!terminal.fullTranscriptScreenActive());
    try std.testing.expect(shell.shadow_vt.?.saved_normal_screen == null);
    try std.testing.expect(!shell.shadow_vt.?.bracketed_paste);
    try std.testing.expect(!shell.shadow_vt.?.focus_tracking);
    try std.testing.expect(!shell.shadow_vt.?.origin_mode);
    try std.testing.expect(shell.shadow_vt.?.cursor_visible);

    var snap: std.ArrayList(u8) = .empty;
    defer snap.deinit(alloc);
    try shell.shadow_vt.?.snapshot(&snap);
    try std.testing.expect(std.mem.find(u8, snap.items, "$ echo before-fx") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "CONVERSATION_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "fx --resume test-session") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
}

test "shutdown from resized full transcript during debounce does not erase conversation at stale footer row" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown_resized_ctrlo_debounce.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = layoutForShutdownTest(80, 24),
    };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    // Use a pre-resize footer_top (4) above the actual reflowed conversation (5)
    // to prove stale pre-resize footer geometry is not trusted after resize.
    try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 4);
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "\x1b[2J\x1b[1;1HFull transcript view");

    const next_layout = layoutForShutdownTest(54, 12);
    try shell.shadow_vt.?.resize(next_layout.cols, next_layout.rows);
    try resize_runtime.applyResizeWithLayoutResolved(&shell, &metrics, next_layout, false, null);
    try std.testing.expect(!shell.terminal_reset_pending);
    try std.testing.expect(shell.footer_viewport.has_frame);

    shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[4;1H\x1b[J") == null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[1;1H\x1b[J") == null);

    var snap: std.ArrayList(u8) = .empty;
    defer snap.deinit(alloc);
    try shell.shadow_vt.?.snapshot(&snap);
    try std.testing.expect(std.mem.find(u8, snap.items, "$ echo before-fx") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "CONVERSATION_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
}

test "suspend from resized full transcript and resized file approval preserves primary screen" {
    const alloc = std.testing.allocator;
    for ([_]shell_runtime.AlternateScreenOwner{ .full_transcript, .file_approval }) |owner| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        const out_path = "suspend_resized_alt.out";
        const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
        var shell = TranscriptRuntime{
            .stdout_file = out_file,
            .sync_updates_enabled = false,
            .layout = layoutForShutdownTest(80, 24),
        };
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var terminal = TerminalState{};

        try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 7);
        switch (owner) {
            .full_transcript => try openFullTranscript(alloc, &terminal, &shell, &metrics),
            .file_approval => {
                try enterApprovalScreen(&terminal, &shell, &metrics);
                try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
            },
            else => unreachable,
        }
        try writeLifecycleTerminalBytes(&shell, &metrics, "\x1b[2J\x1b[1;1HAlternate view");

        const next_layout = layoutForShutdownTest(54, 12);
        try shell.shadow_vt.?.resize(next_layout.cols, next_layout.rows);
        try resize_runtime.applyResizeWithLayoutResolved(&shell, &metrics, next_layout, false, null);
        try resize_runtime.applyResizeWithLayoutResolved(&shell, &metrics, next_layout, true, null);

        const suspended = suspendTerminalForJobControlWithInput(&terminal, &shell, &metrics, true);
        try std.testing.expectEqual(owner, suspended.owner);
        try std.testing.expectEqual(owner == .file_approval, suspended.mouse_tracking);
        shell.stdout_file.close(io_mod.getIo());

        var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
        defer read_file.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
        defer alloc.free(bytes);

        try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, terminal.alternate_screen_owner);
        try std.testing.expect(!terminal.alternate_mouse_tracking_active);
        try std.testing.expect(std.mem.find(u8, bytes, "\x1b[1;1H\x1b[J") == null);
        try std.testing.expect(shell.shadow_vt.?.saved_normal_screen == null);

        var snap: std.ArrayList(u8) = .empty;
        defer snap.deinit(alloc);
        try shell.shadow_vt.?.snapshot(&snap);
        try std.testing.expect(std.mem.find(u8, snap.items, "$ echo before-fx") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "CONVERSATION_SENTINEL") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
    }
}

test "shutdown from unresized full transcript still erases from committed footer top" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown_unresized_ctrlo.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = layoutForShutdownTest(80, 24),
    };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 7);
    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try writeLifecycleTerminalBytes(&shell, &metrics, "\x1b[2J\x1b[1;1HFull transcript view");

    shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[7;1H\x1b[J") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "\x1b7") == null);

    var snap: std.ArrayList(u8) = .empty;
    defer snap.deinit(alloc);
    try shell.shadow_vt.?.snapshot(&snap);
    try std.testing.expect(std.mem.find(u8, snap.items, "$ echo before-fx") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "CONVERSATION_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
}

test "shutdown with pending inline terminal reset preserves primary conversation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out_path = "shutdown_pending_inline_reset.out";
    const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .sync_updates_enabled = false,
        .layout = layoutForShutdownTest(80, 24),
    };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 7);
    try shell.requestTerminalReset(&metrics);
    try std.testing.expect(shell.terminal_reset_pending);

    shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
    shell.stdout_file.close(io_mod.getIo());

    var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
    defer read_file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
    defer alloc.free(bytes);

    try std.testing.expect(std.mem.find(u8, bytes, "\x1b[1;1H\x1b[J") == null);

    var snap: std.ArrayList(u8) = .empty;
    defer snap.deinit(alloc);
    try shell.shadow_vt.?.snapshot(&snap);
    try std.testing.expect(std.mem.find(u8, snap.items, "$ echo before-fx") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "CONVERSATION_SENTINEL") != null);
    try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
}

test "shutdown and suspend while launch is provisional preserve shell lines and conversation across DECOM reset" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |is_suspend| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        const out_path = if (is_suspend) "suspend_provisional.out" else "shutdown_provisional.out";
        const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
        var shell = TranscriptRuntime{
            .stdout_file = out_file,
            .sync_updates_enabled = false,
            .layout = layoutForShutdownTest(80, 24),
        };
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var terminal = TerminalState{};

        // Seed physical screen: SHELL-1..5 on rows 1..5, provisional fx band on rows 6..15
        // (virtual rows 1..10: welcome at 1, prompt at 3, answer at 5, footer at 7..10,
        // composer cursor at virtual row 8 = physical row 13, col 3).
        try shell.enableShadowVt(alloc);
        try writeLifecycleTerminalBytes(
            &shell,
            &metrics,
            "\x1b[1;1HSHELL-1\x1b[2;1HSHELL-2\x1b[3;1HSHELL-3\x1b[4;1HSHELL-4\x1b[5;1HSHELL-5" ++
                "\x1b[6;1Hfx v0.0.21 · Run /help for commands" ++
                "\x1b[8;1H┃ hi" ++
                "\x1b[10;1HCONVERSATION_ANSWER" ++
                "\x1b[12;1H────────" ++
                "\x1b[13;1H┃ " ++
                "\x1b[14;1H────────" ++
                "\x1b[15;1Hauto · test-model" ++
                "\x1b[13;3H",
        );
        shell.has_committed_frame = true;
        shell.owned_top_row = 1;
        shell.viewport_top_row = 1;
        shell.cursor_row = 6;
        shell.cursor_col = 1;
        shell.footer_viewport.has_frame = true;
        shell.footer_viewport.geometry = .{
            .top = 7,
            .top_divider = 7,
            .input_base = 8,
            .hint = 10,
        };
        shell.provisional_launch = .{
            .band_rows = 10,
            .max_band_rows = 10,
            .cursor_rel_row = 7,
        };

        if (is_suspend) {
            _ = suspendTerminalForJobControlWithInput(&terminal, &shell, &metrics, true);
        } else {
            shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
        }
        shell.stdout_file.close(io_mod.getIo());

        var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
        defer read_file.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
        defer alloc.free(bytes);

        // DECOM reset (`\x1b[?6l`) homes the cursor to (1,1); restore must wrap it in DECSC/DECRC.
        const decsc = std.mem.find(u8, bytes, "\x1b7") orelse return error.TestExpectedDecsc;
        const decom_reset = std.mem.find(u8, bytes, "\x1b[?6l") orelse return error.TestExpectedDecomReset;
        const decrc = std.mem.find(u8, bytes, "\x1b8") orelse return error.TestExpectedDecrc;
        try std.testing.expect(decsc < decom_reset);
        try std.testing.expect(decom_reset < decrc);

        var snap: std.ArrayList(u8) = .empty;
        defer snap.deinit(alloc);
        try shell.shadow_vt.?.snapshot(&snap);
        try std.testing.expect(std.mem.find(u8, snap.items, "SHELL-1") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "SHELL-5") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "┃ hi") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "CONVERSATION_ANSWER") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
        try std.testing.expectEqual(@as(u16, 12), shell.shadow_vt.?.cursor_row);
    }
}

test "late launch cursor reply arriving during an alt screen defers until close and preserves conversation on exit" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |use_full_transcript| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();

        const out_path = if (use_full_transcript) "f8e_ctrlo.out" else "f8e_approval.out";
        const out_file = try tmp.dir.createFile(io_mod.getIo(), out_path, .{ .truncate = true });
        var shell = TranscriptRuntime{
            .stdout_file = out_file,
            .sync_updates_enabled = false,
            .layout = layoutForShutdownTest(80, 24),
        };
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var terminal = TerminalState{};

        // Real terminal (`physical_vt`) holds SHELL-1..5 on rows 1..5 and the
        // provisional fx band on physical rows 6..15. `shell.shadow_vt` holds
        // the same provisional band in virtual rows 1..10 (offset by shift=5).
        var physical_vt = try @import("../terminal/engine.zig").Grid.init(alloc, 80, 24);
        defer physical_vt.deinit();
        try physical_vt.feed(
            "\x1b[1;1HSHELL-1\x1b[2;1HSHELL-2\x1b[3;1HSHELL-3\x1b[4;1HSHELL-4\x1b[5;1HSHELL-5" ++
                "\x1b[6;1Hfx v0.0.21 · Run /help for commands" ++
                "\x1b[8;1H┃ hi" ++
                "\x1b[10;1HEVID-ANSWER-OK" ++
                "\x1b[12;1H────────" ++
                "\x1b[13;1H┃ " ++
                "\x1b[14;1H────────" ++
                "\x1b[15;1Hauto · test-model" ++
                "\x1b[13;3H",
        );
        try shell.enableShadowVt(alloc);
        try shell.shadow_vt.?.feed(
            "\x1b[1;1Hfx v0.0.21 · Run /help for commands" ++
                "\x1b[3;1H┃ hi" ++
                "\x1b[5;1HEVID-ANSWER-OK" ++
                "\x1b[7;1H────────" ++
                "\x1b[8;1H┃ " ++
                "\x1b[9;1H────────" ++
                "\x1b[10;1Hauto · test-model" ++
                "\x1b[8;3H",
        );
        shell.has_committed_frame = true;
        shell.owned_top_row = 1;
        shell.viewport_top_row = 1;
        shell.cursor_row = 6;
        shell.cursor_col = 1;
        shell.footer_viewport.has_frame = true;
        shell.footer_viewport.geometry = .{
            .top = 7,
            .top_divider = 7,
            .input_base = 8,
            .hint = 10,
        };
        shell.provisional_launch = .{
            .band_rows = 10,
            .max_band_rows = 10,
            .cursor_rel_row = 7,
        };

        if (use_full_transcript) {
            try openFullTranscript(alloc, &terminal, &shell, &metrics);
        } else {
            try enterApprovalScreen(&terminal, &shell, &metrics);
        }

        // Delayed launch CPR reply lands while the alternate screen is active.
        try applyLateLaunchCursorPosition(&shell, &metrics, .{ .row = 6, .col = 1 }, false);
        try std.testing.expect(shell.provisional_launch != null);

        if (use_full_transcript) {
            try closeFullTranscript(alloc, &terminal, &shell, &metrics);
        } else {
            try leaveApprovalScreen(&terminal, &shell, &metrics);
        }
        try std.testing.expect(shell.provisional_launch == null);
        try std.testing.expectEqual(@as(u16, 6), shell.owned_top_row);
        try std.testing.expectEqual(@as(u16, 12), shell.footer_viewport.geometry.top);

        // Immediate exit with no intermediate frame must erase from physical row 12, never row 7 or 6.
        shutdownInteractiveShell(&terminal, &shell, &metrics, noop_terminal_title);
        shell.stdout_file.close(io_mod.getIo());

        var read_file = try tmp.dir.openFile(io_mod.getIo(), out_path, .{});
        defer read_file.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(alloc, &read_file, 4096);
        defer alloc.free(bytes);

        try std.testing.expect(std.mem.find(u8, bytes, "\x1b[12;1H\x1b[J") != null);
        try std.testing.expect(std.mem.find(u8, bytes, "\x1b[7;1H\x1b[J") == null);
        try std.testing.expect(std.mem.find(u8, bytes, "\x1b[6;1H\x1b[J") == null);

        try physical_vt.feed(bytes);
        var snap: std.ArrayList(u8) = .empty;
        defer snap.deinit(alloc);
        try physical_vt.snapshot(&snap);
        try std.testing.expect(std.mem.find(u8, snap.items, "SHELL-1") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "SHELL-5") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "┃ hi") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "EVID-ANSWER-OK") != null);
        try std.testing.expect(std.mem.find(u8, snap.items, "auto · test-model") == null);
    }
}

test "settleProvisionalLaunchWithRow shifts footer cursor row so native clear probe matches physical cursor" {
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{
        .layout = layoutForShutdownTest(80, 24),
        .has_committed_frame = true,
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
    };
    defer shell.deinit(alloc);
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry = .{
        .top = 2,
        .top_divider = 2,
        .input_base = 3,
        .hint = 5,
    };
    shell.footer_viewport.cursor = .{ .row = 3, .col = 3 };
    shell.provisional_launch = .{
        .band_rows = 5,
        .max_band_rows = 5,
        .cursor_rel_row = 2,
    };
    var metrics = Metrics{};
    try std.testing.expect(shell.settleProvisionalLaunchWithRow(&metrics, 6));
    try std.testing.expectEqual(@as(u16, 6), shell.owned_top_row);
    try std.testing.expectEqual(@as(u16, 7), shell.footer_viewport.geometry.top);
    try std.testing.expectEqual(@as(u16, 8), shell.footer_viewport.cursor.row);
}

test "repaintInlineInActiveStyles preserves owed resumed history rows when launch theme arrives after frame 1" {
    const alloc = std.testing.allocator;
    var shell = TranscriptRuntime{
        .layout = layoutForShutdownTest(80, 24),
        .has_committed_frame = true,
        .owned_top_row = 1,
        .viewport_top_row = 1,
    };
    defer shell.deinit(alloc);
    try shell.enableShadowVt(alloc);
    shell.transcript_commit_state = .{ .stable = .{
        .selection = .{ .top_row = 1, .bottom_row = 20, .start_line = 136, .partial_skip_rows = 0, .line_count = 20 },
        .flow = &.{},
        .visual_offset = 136,
        .history_visual_offset = 0,
        .total_visual_rows = 156,
        .cursor_row = 20,
        .cursor_col = 1,
        .occupied_last_row = 20,
        .occupied_last_row_blank = false,
        .layout_id = 1,
        .normal_buffer_recovery_pending = false,
        .history_catchup_pending = false,
    } };
    shell.footer_viewport.has_frame = true;

    shell.repaintInlineInActiveStyles();

    const diag = shell.transcriptCommitDiagnostic();
    try std.testing.expectEqual(.stable, diag.state);
    try std.testing.expectEqual(@as(u32, 0), diag.history_visual_offset);
    try std.testing.expectEqual(@as(u32, 136), diag.visual_offset);
    try std.testing.expect(shell.historyCatchupPending());
}

test "job-control suspend and resume restores inline anchor, full transcript, and file approval without resetting row 1" {
    if (!shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const native_session = @import("../terminal/native_session.zig");
    const alloc = std.testing.allocator;

    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, &ignore, &previous);
    defer std.posix.sigaction(std.posix.SIG.TSTP, &previous, null);

    const footer_rows: u16 = 4;
    for ([_]shell_runtime.AlternateScreenOwner{ .none, .full_transcript, .file_approval }) |owner| {
        const pty = try test_pty.TestPty.open();
        defer _ = std.c.close(pty.master);
        defer _ = std.c.close(pty.slave);
        try native_session.resizeFd(pty.master, .{ .columns = 80, .rows = 24 });

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const out_file = try tmp.dir.createFile(io_mod.getIo(), "suspend_resume.out", .{ .truncate = true });
        defer out_file.close(io_mod.getIo());

        var shell = TranscriptRuntime{
            .stdout_file = out_file,
            .sync_updates_enabled = false,
            .layout = layoutForShutdownTest(80, 24),
            .owned_top_row = 4,
        };
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var terminal = TerminalState{ .stdin_fd = pty.slave };
        defer terminal.disableRawMode();

        try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 7);
        switch (owner) {
            .none => {},
            .full_transcript => try openFullTranscript(alloc, &terminal, &shell, &metrics),
            .file_approval => {
                try enterApprovalScreen(&terminal, &shell, &metrics);
                try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
            },
            .catalog_menu => unreachable,
        }

        try suspendToJobControlWithInput(&terminal, &shell, &metrics, footer_rows, true, null, true);

        try std.testing.expect(!shell.terminal_reset_pending);
        try std.testing.expect(shell.owned_top_row > 1);
        try std.testing.expectEqual(owner, terminal.alternate_screen_owner);
        try std.testing.expectEqual(owner == .file_approval, terminal.alternate_mouse_tracking_active);
        if (owner == .full_transcript) {
            try std.testing.expectEqual(
                FullTranscriptLifecycleState.active,
                fullTranscriptLifecycleState(&terminal, &shell),
            );
            try std.testing.expect(!(try recoverFullTranscriptDriftBeforeRender(alloc, &terminal, &shell, &metrics)));
            // Closing Ctrl+O after fg repaints inline from the reanchored cursor
            // without retaining pre-suspend rows or resetting from row 1.
            try std.testing.expect(shell.fullTranscriptPrimaryRestore() == .changed);
            try closeFullTranscript(alloc, &terminal, &shell, &metrics);
            try std.testing.expect(!shell.terminal_reset_pending);
            try std.testing.expect(shell.owned_top_row > 1);
        }
    }
}

test "job-control resume queries shell cursor row, preserves unread held input, and handles resize while stopped" {
    if (!shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const native_session = @import("../terminal/native_session.zig");
    const alloc = std.testing.allocator;
    const footer_rows: u16 = 4;

    for ([_]shell_runtime.AlternateScreenOwner{ .none, .full_transcript, .file_approval }) |owner| {
        const pty = try test_pty.TestPty.open();
        defer _ = std.c.close(pty.master);
        defer _ = std.c.close(pty.slave);
        try native_session.resizeFd(pty.master, .{ .columns = 80, .rows = 24 });

        var shell = TranscriptRuntime{
            .stdout_file = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } },
            .sync_updates_enabled = false,
            .layout = layoutForShutdownTest(80, 24),
            .owned_top_row = 4,
        };
        defer shell.deinit(alloc);
        var metrics = Metrics{};
        var terminal = TerminalState{
            .stdin_fd = pty.slave,
            .tty_writer = .{ .shell = &shell, .metrics = &metrics },
        };
        defer terminal.disableRawMode();

        // Drain the PTY master on an owned task so writes never block, and reply
        // to the resume DSR cursor query with row 19 followed by a typed 'z'.
        const Responder = struct {
            master: std.posix.fd_t,
            done: std.atomic.Value(bool) = .init(false),
            reply_armed: std.atomic.Value(bool) = .init(false),

            fn run(self: *@This()) void {
                var replied = false;
                var tail: [4]u8 = .{ 0, 0, 0, 0 };
                var tail_len: usize = 0;
                var buf: [512]u8 = undefined;
                while (!self.done.load(.acquire)) {
                    var fds = [_]std.posix.pollfd{.{
                        .fd = self.master,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    }};
                    const ready = std.c.poll(&fds, 1, 5);
                    if (ready <= 0 or (fds[0].revents & std.posix.POLL.IN) == 0) continue;
                    const n = std.c.read(self.master, &buf, buf.len);
                    if (n <= 0) break;
                    const chunk = buf[0..@intCast(n)];
                    if (!replied and self.reply_armed.load(.acquire)) {
                        var joined: [516]u8 = undefined;
                        @memcpy(joined[0..tail_len], tail[0..tail_len]);
                        @memcpy(joined[tail_len..][0..chunk.len], chunk);
                        if (std.mem.find(u8, joined[0 .. tail_len + chunk.len], "\x1b[6n") != null) {
                            const reply = "\x1b[19;1R\x1b[19;2Rz";
                            _ = std.c.write(self.master, reply, reply.len);
                            replied = true;
                        }
                    }
                    const keep = @min(chunk.len, tail.len);
                    @memcpy(tail[0..keep], chunk[chunk.len - keep ..]);
                    tail_len = keep;
                }
            }
        };
        var responder = Responder{ .master = pty.master };
        var group: std.Io.Group = .init;
        try group.concurrent(io_mod.getIo(), Responder.run, .{&responder});
        defer {
            responder.done.store(true, .release);
            // `std.Io.Group.await` waits for the PTY drain task to exit cleanly.
            group.await(io_mod.getIo()) catch {};
        }

        try seedPrimaryScreenForLeaveTest(alloc, &shell, &metrics, 7);
        switch (owner) {
            .none => {},
            .full_transcript => try openFullTranscript(alloc, &terminal, &shell, &metrics),
            .file_approval => {
                try enterApprovalScreen(&terminal, &shell, &metrics);
                try setApprovalScreenMouseTracking(&terminal, &shell, &metrics, true);
            },
            .catalog_menu => unreachable,
        }

        const suspended = suspendTerminalForJobControlWithInput(&terminal, &shell, &metrics, true);
        try std.testing.expectEqual(owner, suspended.owner);
        try std.testing.expectEqual(shell_runtime.AlternateScreenOwner.none, terminal.alternate_screen_owner);
        try std.testing.expect(!terminal.alternate_mouse_tracking_active);

        // Resize while stopped and arm the DSR reply for row 19 followed by 'z',
        // while keeping an earlier unread held byte 'a' in exact order (RULES D9).
        try native_session.resizeFd(pty.master, .{ .columns = 100, .rows = 30 });
        var launch: LaunchCursor = .{};
        launch.feed('a');
        launch.endDelivery();
        responder.reply_armed.store(true, .release);

        try resumeTerminalAfterJobControl(&terminal, &shell, &metrics, footer_rows, true, suspended, &launch);

        try std.testing.expectEqual(@as(u16, 100), shell.layout.cols);
        try std.testing.expectEqual(@as(u16, 30), shell.layout.rows);
        try std.testing.expect(!shell.terminal_reset_pending);
        try std.testing.expectEqual(@as(u16, 19), shell.owned_top_row);
        try std.testing.expectEqual(@as(u16, 19), shell.cursor_row);
        try std.testing.expectEqual(owner, terminal.alternate_screen_owner);
        try std.testing.expectEqual(owner == .file_approval, terminal.alternate_mouse_tracking_active);
        try std.testing.expectEqualStrings("az", launch.heldBytes());

        if (owner == .full_transcript) {
            try std.testing.expect(shell.fullTranscriptPrimaryRestore() == .changed);
            // A subsequent resize *after* fg while Ctrl+O stays open still reports .resized.
            shell.layout = layoutForShutdownTest(70, 20);
            try std.testing.expect(shell.fullTranscriptPrimaryRestore() == .resized);
        }
    }
}

test "writeLifecycleTerminalBytes returns TerminalHungUp when the terminal hangs up" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    var shell = TranscriptRuntime{ .stdout_file = slave };
    defer shell.deinit(std.testing.allocator);
    var metrics = Metrics{};

    try writeLifecycleTerminalBytes(&shell, &metrics, "abc");

    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expectError(error.TerminalHungUp, writeLifecycleTerminalBytes(&shell, &metrics, "abc"));
}

test "every change of the alternate screen's owner drops a kept paint" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "owner-changes.out", .{ .truncate = true });
    defer out_file.close(io_mod.getIo());
    var shell = TranscriptRuntime{
        .stdout_file = out_file,
        .layout = .{
            .rows = 4,
            .cols = 16,
            .content_bottom = 1,
            .divider_top_row = 1,
            .input_row = 2,
        },
    };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};
    const kept = "\x1b[?25l\x1b[1;1Hrow one";

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try shell.screen_paint_cut.appendSlice(alloc, kept);
    try handoffFullTranscriptToApproval(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);

    try shell.screen_paint_cut.appendSlice(alloc, kept);
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);

    try openFullTranscript(alloc, &terminal, &shell, &metrics);
    try shell.screen_paint_cut.appendSlice(alloc, kept);
    try closeFullTranscript(alloc, &terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);

    try enterCatalogMenuScreen(&terminal, &shell, &metrics);
    try shell.screen_paint_cut.appendSlice(alloc, kept);
    try leaveCatalogMenuScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);
}

test "an owner change that drops a kept paint traces what it dropped and why" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "terminal");

    const out_file = try tmp.dir.createFile(io_mod.getIo(), "owner-trace.out", .{ .truncate = true });
    defer out_file.close(io_mod.getIo());
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    // Nothing kept: the change drops nothing and says nothing.
    try enterApprovalScreen(&terminal, &shell, &metrics);
    try shell.screen_paint_cut.appendSlice(alloc, "\x1b[?25l\x1b[1;1Hrow one");
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try std.testing.expectEqual(@as(usize, 0), shell.screen_paint_cut.items.len);

    const trace = try tmp.dir.readFileAlloc(io_mod.getIo(), "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "screen paint cut dropped"));
    try std.testing.expect(std.mem.find(u8, trace, "screen paint cut dropped bytes=19 reason=alternate_screen_owner_change") != null);
}

test "the exit's line says each group of prompts it drops once, in order, and only what is true for it" {
    var buffer: [exit_prompts_line_max_bytes]u8 = undefined;
    const cases = [_]struct { prompts: ExitPrompts, text: ?[]const u8 }{
        .{ .prompts = .{}, .text = null },
        .{ .prompts = .{ .unsent = 1 }, .text = "1 prompt had not started, so it was not sent.\n" },
        .{ .prompts = .{ .unsent = 2 }, .text = "2 prompts had not started, so they were not sent.\n" },
        .{ .prompts = .{ .unsaved = 1 }, .text = "1 queued prompt was not sent. It was not saved, so it cannot come back.\n" },
        .{ .prompts = .{ .unsaved = 2 }, .text = "2 queued prompts were not sent. They were not saved, so they cannot come back.\n" },
        .{ .prompts = .{ .subagent = 1 }, .text = "1 queued subagent prompt was not sent.\n" },
        .{ .prompts = .{ .subagent = 2 }, .text = "2 queued subagent prompts were not sent.\n" },
        .{ .prompts = .{ .unsent = 1, .unsaved = 1 }, .text = "1 prompt had not started, so it was not sent. 1 queued prompt was not sent. It was not saved, so it cannot come back.\n" },
        .{ .prompts = .{ .unsent = 1, .subagent = 1 }, .text = "1 prompt had not started, so it was not sent. 1 queued subagent prompt was not sent.\n" },
        .{ .prompts = .{ .unsaved = 2, .subagent = 1 }, .text = "2 queued prompts were not sent. They were not saved, so they cannot come back. 1 queued subagent prompt was not sent.\n" },
        .{
            .prompts = .{ .unsent = 2, .unsaved = 3, .subagent = 4 },
            .text = "2 prompts had not started, so they were not sent. 3 queued prompts were not sent. They were not saved, so they cannot come back. 4 queued subagent prompts were not sent.\n",
        },
        .{ .prompts = .{ .unconfirmed = 1 }, .text = "1 prompt may not have reached the model. It was not saved, so it cannot come back.\n" },
        .{ .prompts = .{ .unconfirmed = 2 }, .text = "2 prompts may not have reached the model. They were not saved, so they cannot come back.\n" },
        .{ .prompts = .{ .subagent_unconfirmed = 1 }, .text = "1 subagent prompt may not have reached the model.\n" },
        .{ .prompts = .{ .subagent_unconfirmed = 2 }, .text = "2 subagent prompts may not have reached the model.\n" },
        .{
            .prompts = .{ .unsaved = 1, .unconfirmed = 1, .subagent = 1, .subagent_unconfirmed = 1 },
            .text = "1 queued prompt was not sent. It was not saved, so it cannot come back. 1 prompt may not have reached the model. It was not saved, so it cannot come back. 1 queued subagent prompt was not sent. 1 subagent prompt may not have reached the model.\n",
        },
    };
    for (cases) |case| {
        const line = unsentPromptsLine(&buffer, case.prompts);
        if (case.text) |text| try std.testing.expectEqualStrings(text, line.?) else try std.testing.expect(line == null);
    }
    const max = std.math.maxInt(usize);
    const longest = unsentPromptsLine(&buffer, .{ .unsent = max, .unsaved = max, .subagent = max, .unconfirmed = max, .subagent_unconfirmed = max }).?;
    try std.testing.expect(std.mem.endsWith(u8, longest, " subagent prompts may not have reached the model.\n"));
}

test "each change of the alternate screen's owner owes the terminal its tool images again" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const out_file = try tmp.dir.createFile(io_mod.getIo(), "owner-images.out", .{ .truncate = true });
    defer out_file.close(io_mod.getIo());
    var shell = TranscriptRuntime{ .stdout_file = out_file };
    defer shell.deinit(alloc);
    var metrics = Metrics{};
    var terminal = TerminalState{};

    _ = try shell.inline_images.show(alloc, .{ .path = "/tmp/fx-images-test/a.png", .width_px = 30, .height_px = 20 });
    const image = &shell.inline_images.images.items[0];
    image.owed = false;

    // The alternate screen starts with no image.
    try enterApprovalScreen(&terminal, &shell, &metrics);
    try std.testing.expect(image.owed);
    image.owed = false;
    // The terminal dropped the alternate screen's images; the main screen is owed nothing it lacks, and one more
    // copy is harmless.
    try leaveApprovalScreen(&terminal, &shell, &metrics);
    try std.testing.expect(image.owed);
}

test "the exit's last words are claimed once, by the exit's end or by a cut, and kept ready to write" {
    resetExitLinesForTest();
    defer resetExitLinesForTest();
    // A host that began no exit writes its own words every time.
    try std.testing.expect(claimExitLines());
    try std.testing.expect(claimExitLines());

    exit_began.store(true, .seq_cst);
    noteExitUnsentPrompts(.{ .unsent = 1 });
    try std.testing.expectEqualStrings("1 prompt had not started, so it was not sent.\n", cut_unsent_line[0..cut_unsent_line_len.load(.seq_cst)]);
    noteExitUnsentPrompts(.{ .unsent = 3 });
    try std.testing.expectEqualStrings("3 prompts had not started, so they were not sent.\n", cut_unsent_line[0..cut_unsent_line_len.load(.seq_cst)]);
    noteExitUnsentPrompts(.{ .unsent = 3, .unsaved = 1, .subagent = 2 });
    try std.testing.expectEqualStrings("3 prompts had not started, so they were not sent. 1 queued prompt was not sent. It was not saved, so it cannot come back. 2 queued subagent prompts were not sent.\n", cut_unsent_line[0..cut_unsent_line_len.load(.seq_cst)]);
    keepExitResumeLine("Resume this session with:\nfx --resume session-123\n");
    try std.testing.expectEqualStrings("Resume this session with:\nfx --resume session-123\n", cut_resume_line[0..cut_resume_line_len.load(.seq_cst)]);
    // The exit's own end takes them first: a cut after it writes nothing.
    try std.testing.expect(claimExitLines());
    try std.testing.expect(!claimExitLines());

    // A cut takes them first: the exit's end then leaves them. The test
    // writes no words, since stdout here is the test runner's.
    resetExitLinesForTest();
    exit_began.store(true, .seq_cst);
    noteExitUnsentPrompts(.{});
    try std.testing.expectEqual(@as(usize, 0), cut_unsent_line_len.load(.seq_cst));
    writeExitLines();
    try std.testing.expect(!claimExitLines());
}

/// A closer `Finish` that records its signal and returns, so the test binary
/// goes on.
const CutFinishForTest = struct {
    var signal: std.atomic.Value(i32) = .init(0);
    var replaced: std.atomic.Value(bool) = .init(false);

    fn replace(_: *const DeadlineRestart) void {
        replaced.store(true, .seq_cst);
    }

    const restart: RestartPlan = .{ .ready = .{ .argv = &.{}, .envp = &.{}, .keep_fd = null, .replace = replace } };

    fn finish(sig: std.posix.SIG) callconv(.c) void {
        signal.store(@intCast(@backingInt(sig)), .seq_cst);
    }
};

test "a close signal at once after the exit began still writes the exit's last words, the notices no frame showed first" {
    resetExitLinesForTest();
    closer.resetForTest();
    CutFinishForTest.signal.store(0, .seq_cst);
    CutFinishForTest.replaced.store(false, .seq_cst);
    defer {
        closer.resetForTest();
        close_latch.resetForTest();
        process_group.resetStopForTest();
        resetExitLinesForTest();
        terminal_given_back.store(false, .seq_cst);
    }
    // The exit gave the terminal back, so the cut writes only the words.
    terminal_given_back.store(true, .seq_cst);
    // The words go to a pipe in place of stdout, which here is the test
    // runner's.
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    const stdout_copy = std.c.dup(std.posix.STDOUT_FILENO);
    try std.testing.expect(stdout_copy >= 0);
    defer _ = std.c.close(stdout_copy);
    try std.testing.expect(std.c.dup2(pipe[1], std.posix.STDOUT_FILENO) >= 0);
    _ = std.c.close(pipe[1]);
    defer _ = std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO);

    try std.testing.expect(closer.start(CutFinishForTest.finish));
    beginExit(.{
        .restart = CutFinishForTest.restart,
        .owed_notices = "1 queued prompt was not sent.\n",
        .dropped_prompts = .{ .unsent = 2 },
        .resume_line = "Resume this session with:\nfx --resume session-123\n",
    });
    // A third Ctrl+C, before the exit took any other step.
    closer.handler(.INT);
    while (CutFinishForTest.signal.load(.seq_cst) == 0) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    try std.testing.expect(!CutFinishForTest.replaced.load(.seq_cst));
    // Stdout back, so the pipe's last writer is gone and its read ends.
    try std.testing.expect(std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO) >= 0);
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    while (len < buffer.len) {
        const read = std.c.read(pipe[0], buffer[len..].ptr, buffer.len - len);
        if (read <= 0) break;
        len += @intCast(read);
    }
    try std.testing.expectEqualStrings(
        "1 queued prompt was not sent.\n2 prompts had not started, so they were not sent.\nResume this session with:\nfx --resume session-123\n",
        buffer[0..len],
    );
}

test "a failed save during shutdown prevents an upgrade at the deadline" {
    resetExitLinesForTest();
    defer resetExitLinesForTest();
    terminal_given_back.store(true, .seq_cst);
    defer terminal_given_back.store(false, .seq_cst);
    CutFinishForTest.replaced.store(false, .seq_cst);
    deadline_restart = CutFinishForTest.restart;
    exit_began.store(true, .release);
    noteExitSaveFailure();
    try std.testing.expectEqual(@as(u8, 1), exitCutFinish(.deadline));
    try std.testing.expect(!CutFinishForTest.replaced.load(.seq_cst));
}

test "a cut exit that starts no next fx clears the status record an update restart kept" {
    resetExitLinesForTest();
    defer resetExitLinesForTest();
    terminal_given_back.store(true, .seq_cst);
    defer terminal_given_back.store(false, .seq_cst);
    defer status_record_kept.store(false, .seq_cst);
    // The clear goes to a pipe in place of stdout, which here is the test runner's.
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    const stdout_copy = std.c.dup(std.posix.STDOUT_FILENO);
    try std.testing.expect(stdout_copy >= 0);
    defer _ = std.c.close(stdout_copy);
    try std.testing.expect(std.c.dup2(pipe[1], std.posix.STDOUT_FILENO) >= 0);
    _ = std.c.close(pipe[1]);
    defer _ = std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO);

    // A close signal during the restart's exit quits.
    status_record_kept.store(true, .seq_cst);
    try std.testing.expectEqual(@as(u8, 0), exitCutFinish(.signal));
    try std.testing.expect(!status_record_kept.load(.seq_cst));
    // So does a restart whose exec at the deadline returns.
    resetExitLinesForTest();
    status_record_kept.store(true, .seq_cst);
    CutFinishForTest.replaced.store(false, .seq_cst);
    deadline_restart = CutFinishForTest.restart;
    exit_began.store(true, .release);
    try std.testing.expectEqual(@as(u8, 1), exitCutFinish(.deadline));
    try std.testing.expect(CutFinishForTest.replaced.load(.seq_cst));
    try std.testing.expect(!status_record_kept.load(.seq_cst));

    // Stdout back, so the pipe's last writer is gone and its read ends.
    try std.testing.expect(std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO) >= 0);
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    while (len < buffer.len) {
        const read = std.c.read(pipe[0], buffer[len..].ptr, buffer.len - len);
        if (read <= 0) break;
        len += @intCast(read);
    }
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, buffer[0..len], program_status.clear_sequence));
}

test "owed notices are the ones no frame painted, and the exit counts the ones that did not fit" {
    var owed: OwedNotices = .{};
    owed.note(0, "first");
    owed.painted(0);
    owed.note(0, "second");
    owed.note(0, "");
    owed.note(0, "third");
    try std.testing.expectEqualStrings("second\nthird\n", owed.take());

    owed.painted(0);
    try std.testing.expectEqualStrings("", owed.take());

    // A notice too long for the room left is counted, and so is every one after it, so no later notice is
    // written ahead of one left out.
    owed.note(0, "kept");
    const too_long: [owed_notices_max_bytes]u8 = @splat('x');
    owed.note(0, &too_long);
    owed.note(0, "after");
    try std.testing.expectEqualStrings("kept\n2 more notices were not shown.\n", owed.take());
}

test "a frame of another agent's transcript leaves a notice owed, and the exit writes every owed one in order" {
    var owed: OwedNotices = .{};
    // `/close` writes its notice to main's transcript (screen 0), and `/launch` shows a new agent (screen 3)
    // before a frame: that agent's frame paints only its own transcript.
    owed.note(0, "1 queued prompt was not sent.");
    owed.note(3, "launched");
    owed.note(0, "second on main");
    owed.painted(3);
    try std.testing.expectEqualStrings("1 queued prompt was not sent.\nsecond on main\n", owed.take());

    owed.note(3, "on the new agent");
    owed.painted(0);
    try std.testing.expectEqualStrings("on the new agent\n", owed.take());
}

test "past the entry limit, each screen's left-out notices are counted on their own, so its paint clears exactly them" {
    var owed: OwedNotices = .{};
    for (0..OwedNotices.max_entries) |_| owed.note(5, "tracked");

    // Past the limit on main's transcript: another agent's paint keeps the count, main's clears it.
    owed.note(0, "past the limit on main");
    owed.painted(5);
    owed.painted(3);
    try std.testing.expectEqualStrings("1 more notice was not shown.\n", owed.take());

    for (0..OwedNotices.max_entries) |_| owed.note(5, "tracked");
    owed.note(0, "past the limit on main");
    owed.painted(0);
    const kept = owed.take();
    try std.testing.expectEqual(@as(usize, OwedNotices.max_entries), std.mem.count(u8, kept, "tracked\n"));
    try std.testing.expect(std.mem.find(u8, kept, "not shown") == null);

    // Left out on two screens: each paint clears its own screen's, and the count holds the rest.
    for (0..OwedNotices.max_entries) |_| owed.note(5, "tracked");
    owed.note(0, "past the limit on main");
    owed.note(3, "past the limit on another agent");
    owed.note(3, "more on another agent");
    owed.painted(5);
    owed.painted(0);
    try std.testing.expectEqualStrings("2 more notices were not shown.\n", owed.take());
}

test "past the screen limit, left-out notices are counted until the exit, and a closed screen frees its count's slot" {
    const filler = 1000;
    var owed: OwedNotices = .{};
    for (0..OwedNotices.max_entries) |_| owed.note(filler, "tracked");
    // One screen more than the slots for left-out counts: no paint can clear the last screen's notice.
    for (1..OwedNotices.max_entries + 2) |screen| owed.note(screen, "left out");
    owed.painted(filler);
    for (1..OwedNotices.max_entries + 2) |screen| owed.painted(screen);
    try std.testing.expectEqualStrings("1 more notice was not shown.\n", owed.take());

    // Every slot taken, then a screen closes: its count goes to the exit, and its slot takes the next screen's
    // count, which that screen's paint clears.
    for (0..OwedNotices.max_entries) |_| owed.note(filler, "tracked");
    for (1..OwedNotices.max_entries + 1) |screen| owed.note(screen, "left out");
    owed.closed(3);
    const next_screen = OwedNotices.max_entries + 1;
    owed.note(next_screen, "left out after the close");
    owed.note(next_screen, "more left out after the close");
    owed.painted(filler);
    for (1..OwedNotices.max_entries + 2) |screen| owed.painted(screen);
    try std.testing.expectEqualStrings("1 more notice was not shown.\n", owed.take());
}

test "a notice after a left-out one is counted, never written ahead of it, also once another screen painted" {
    // The review's sequence: past the entry limit main's notice is left out, and a paint of the agent that filled
    // the list empties it, but main's later notice must not be written ahead of its earlier one.
    var owed: OwedNotices = .{};
    for (0..OwedNotices.max_entries) |_| owed.note(5, "tracked");
    owed.note(0, "earlier");
    owed.painted(5);
    owed.note(0, "later");
    try std.testing.expectEqualStrings("2 more notices were not shown.\n", owed.take());
}

test "a closed agent's owed notices stay for the exit, in the order written, and its left-out ones are counted until then" {
    var owed: OwedNotices = .{};
    // The person was looking at the agent on screen 7 when it wrote these, and it closed before a frame showed them.
    owed.note(7, "first on the closed agent");
    owed.note(0, "on main");
    owed.note(7, "second on the closed agent");
    owed.closed(7);
    // No paint shows them now: neither main's nor one for the closed agent's screen.
    owed.painted(7);
    try std.testing.expectEqualStrings("first on the closed agent\non main\nsecond on the closed agent\n", owed.take());

    // Past the entry limit on the agent that then closed: its left-out notice is counted at the exit, and a later
    // notice on main, which main's paint showed, is never written ahead of it.
    for (0..OwedNotices.max_entries) |_| owed.note(7, "tracked");
    owed.note(7, "left out on the closed agent");
    owed.closed(7);
    owed.note(0, "later on main");
    owed.painted(0);
    const kept = owed.take();
    try std.testing.expectEqual(@as(usize, OwedNotices.max_entries), std.mem.count(u8, kept, "tracked\n"));
    try std.testing.expect(std.mem.endsWith(u8, kept, "tracked\n1 more notice was not shown.\n"));
}

test "take returns a copy and starts the list over, so a later notice never writes into the text it returned" {
    var owed: OwedNotices = .{};
    owed.note(0, "first");
    const text = owed.take();
    // A notice after the take with no paint between, as the exit's own steps can write one.
    owed.note(0, "second");
    try std.testing.expectEqualStrings("first\n", text);
    try std.testing.expectEqualStrings("second\n", owed.take());

    // The take also starts the count of left-out notices over.
    const too_long: [owed_notices_max_bytes]u8 = @splat('x');
    owed.note(0, &too_long);
    try std.testing.expectEqualStrings("1 more notice was not shown.\n", owed.take());
    owed.note(0, "after");
    try std.testing.expectEqualStrings("after\n", owed.take());
}

test "an owed notice with a style of its own ends with a reset, so the exit's next line has none" {
    var owed: OwedNotices = .{};
    owed.note(0, "plain");
    owed.note(0, "\x1b[1mbold");
    try std.testing.expectEqualStrings("plain\n\x1b[1mbold\x1b[0m\n", owed.take());
}

pub const CrashRestoreTest = struct {
    pub const normal_sequence = abnormal_exit_restore;

    pub fn arm(found: std.posix.termios, tmux: bool, progress: bool) void {
        if (comptime !builtin.is_test) @compileError("CrashRestoreTest is test-only");
        found_termios = found;
        terminal_given_back.store(false, .seq_cst);
        const mode: RestoreMode = if (tmux) .tmux else if (progress) .progress else .normal;
        restore_mode.store(mode, .seq_cst);
    }

    pub fn reset() void {
        if (comptime !builtin.is_test) @compileError("CrashRestoreTest is test-only");
        restore_mode.store(.disarmed, .seq_cst);
        terminal_given_back.store(false, .seq_cst);
        found_termios = null;
    }

    pub fn openCookedAndRawPty() !struct { pty: test_pty.TestPty, found: std.posix.termios, raw: std.posix.termios } {
        if (comptime !builtin.is_test) @compileError("CrashRestoreTest is test-only");
        const pty = try test_pty.TestPty.open();
        errdefer pty.close();
        var found = try io_mod.tcgetattr(pty.slave);
        found.lflag.ICANON = true;
        found.lflag.ECHO = true;
        found.lflag.ISIG = true;
        found.oflag.ONLCR = false;
        try io_mod.tcsetattr(pty.slave, .NOW, found);
        var raw = found;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        try io_mod.tcsetattr(pty.slave, .NOW, raw);
        return .{ .pty = pty, .found = found, .raw = raw };
    }

    pub fn drainUntilExit(alloc: Allocator, fd: std.posix.fd_t, pid: std.posix.pid_t) !struct { out: []u8, status: u32 } {
        if (comptime !builtin.is_test) @compileError("CrashRestoreTest is test-only");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var chunk: [1024]u8 = undefined;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        var exited = false;
        var status: c_int = 0;
        while (true) {
            fds[0].revents = 0;
            const ready = std.c.poll(&fds, 1, if (exited) 0 else 5);
            if (ready > 0 and (fds[0].revents & std.posix.POLL.IN) != 0) {
                const n = std.c.read(fd, &chunk, chunk.len);
                if (n > 0) {
                    const count: usize = @intCast(n);
                    if (out.items.len < 65536) {
                        try out.appendSlice(alloc, chunk[0..@min(count, 65536 - out.items.len)]);
                    }
                    continue;
                }
            }
            if (!exited) {
                const waited = std.c.waitpid(pid, &status, std.c.W.NOHANG);
                if (waited == pid) {
                    exited = true;
                    continue;
                }
                if (waited < 0 and std.posix.errno(waited) != .INTR) return error.Unexpected;
            } else break;
        }
        return .{ .out = try out.toOwnedSlice(alloc), .status = @bitCast(status) };
    }

    fn drainReady(fd: std.posix.fd_t, buf: []u8) usize {
        if (comptime !builtin.is_test) @compileError("CrashRestoreTest is test-only");
        var len: usize = 0;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        while (len < buf.len) {
            fds[0].revents = 0;
            const ready = std.c.poll(&fds, 1, 0);
            if (ready <= 0 or (fds[0].revents & std.posix.POLL.IN) == 0) break;
            const n = std.c.read(fd, buf[len..].ptr, buf.len - len);
            if (n <= 0) break;
            len += @intCast(n);
        }
        return len;
    }
};

test "restoreTerminalForCrash is a no-op when disarmed" {
    if (comptime !shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    defer CrashRestoreTest.reset();
    CrashRestoreTest.reset();

    const setup = try CrashRestoreTest.openCookedAndRawPty();
    defer setup.pty.close();

    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        _ = std.c.close(setup.pty.master);
        if (std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) < 0) std.c._exit(2);
        if (std.c.dup2(setup.pty.slave, std.posix.STDOUT_FILENO) < 0) std.c._exit(3);
        _ = std.c.close(setup.pty.slave);
        restoreTerminalForCrash();
        std.c._exit(0);
    }

    const res = try CrashRestoreTest.drainUntilExit(std.testing.allocator, setup.pty.master, pid);
    defer std.testing.allocator.free(res.out);
    try std.testing.expect(std.c.W.IFEXITED(res.status));
    try std.testing.expectEqual(@as(u8, 0), std.c.W.EXITSTATUS(res.status));
    try std.testing.expectEqualStrings("", res.out);
    const after = try io_mod.tcgetattr(setup.pty.slave);
    try std.testing.expect(!after.lflag.ICANON);
    try std.testing.expect(!after.lflag.ECHO);
    try std.testing.expect(!after.lflag.ISIG);
}

test "restoreTerminalForCrash restores termios and writes each mode once" {
    if (comptime !shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    defer CrashRestoreTest.reset();

    const cases = [_]struct { tmux: bool, progress: bool, seq: []const u8 }{
        .{ .tmux = false, .progress = false, .seq = abnormal_exit_restore },
        .{ .tmux = false, .progress = true, .seq = progress_abnormal_exit_restore },
        .{ .tmux = true, .progress = false, .seq = tmux_abnormal_exit_restore },
    };

    for (cases) |c| {
        const setup = try CrashRestoreTest.openCookedAndRawPty();
        defer setup.pty.close();
        CrashRestoreTest.arm(setup.found, c.tmux, c.progress);

        const pid = std.c.fork();
        if (pid < 0) return error.Unexpected;
        if (pid == 0) {
            _ = std.c.close(setup.pty.master);
            if (std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) < 0) std.c._exit(2);
            if (std.c.dup2(setup.pty.slave, std.posix.STDOUT_FILENO) < 0) std.c._exit(3);
            _ = std.c.close(setup.pty.slave);
            restoreTerminalForCrash();
            std.c._exit(0);
        }

        const res = try CrashRestoreTest.drainUntilExit(std.testing.allocator, setup.pty.master, pid);
        defer std.testing.allocator.free(res.out);
        try std.testing.expect(std.c.W.IFEXITED(res.status));
        try std.testing.expectEqual(@as(u8, 0), std.c.W.EXITSTATUS(res.status));
        try std.testing.expectEqualStrings(c.seq, res.out);
        const after = try io_mod.tcgetattr(setup.pty.slave);
        try std.testing.expect(after.lflag.ICANON);
        try std.testing.expect(after.lflag.ECHO);
        try std.testing.expect(after.lflag.ISIG);
    }
}

test "restoreTerminalForCrash runs at most once across crash, noteTerminalGivenBack, exitCutFinish, and close handler" {
    if (comptime !shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    defer CrashRestoreTest.reset();
    defer resetExitLinesForTest();

    const Action = enum { double_crash, after_given_back, then_exit_cut, then_close_handler };
    const cases = [_]Action{ .double_crash, .after_given_back, .then_exit_cut, .then_close_handler };

    for (cases) |action| {
        const setup = try CrashRestoreTest.openCookedAndRawPty();
        defer setup.pty.close();
        resetExitLinesForTest();
        CrashRestoreTest.arm(setup.found, false, false);

        const pid = std.c.fork();
        if (pid < 0) return error.Unexpected;
        if (pid == 0) {
            _ = std.c.close(setup.pty.master);
            if (std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) < 0) std.c._exit(2);
            if (std.c.dup2(setup.pty.slave, std.posix.STDOUT_FILENO) < 0) std.c._exit(3);
            _ = std.c.close(setup.pty.slave);
            switch (action) {
                .double_crash => {
                    restoreTerminalForCrash();
                    restoreTerminalForCrash();
                },
                .after_given_back => {
                    noteTerminalGivenBack();
                    restoreTerminalForCrash();
                },
                .then_exit_cut => {
                    restoreTerminalForCrash();
                    _ = exitCutFinish(.signal);
                },
                .then_close_handler => {
                    restoreTerminalForCrash();
                    abnormalExitHandlerWithRestore(abnormal_exit_restore, .TERM);
                },
            }
            std.c._exit(0);
        }

        const res = try CrashRestoreTest.drainUntilExit(std.testing.allocator, setup.pty.master, pid);
        defer std.testing.allocator.free(res.out);
        if (action == .then_close_handler) {
            try std.testing.expect(std.c.W.IFSIGNALED(res.status));
            try std.testing.expectEqual(std.posix.SIG.TERM, std.c.W.TERMSIG(res.status));
        } else {
            try std.testing.expect(std.c.W.IFEXITED(res.status));
            try std.testing.expectEqual(@as(u8, 0), std.c.W.EXITSTATUS(res.status));
        }
        const after = try io_mod.tcgetattr(setup.pty.slave);
        if (action == .after_given_back) {
            try std.testing.expectEqualStrings("", res.out);
            try std.testing.expect(!after.lflag.ICANON);
        } else {
            try std.testing.expectEqualStrings(abnormal_exit_restore, res.out);
            try std.testing.expect(after.lflag.ICANON);
        }
    }
}

test "restoreTerminalForCrash re-arms after noteTerminalGivenBack on install" {
    if (comptime !shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    const saved = startCloseSignalsForTest(at_default_for_test);
    defer restoreCloseSignalsForTest(saved);
    closer.resetForTest();
    defer closer.resetForTest();
    defer CrashRestoreTest.reset();
    defer uninstallAbnormalExitHandlers();
    CrashRestoreTest.reset();

    const setup = try CrashRestoreTest.openCookedAndRawPty();
    defer setup.pty.close();
    var out_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
    defer _ = std.c.close(out_pipe[0]);
    defer _ = std.c.close(out_pipe[1]);

    const stdin_copy = std.c.dup(std.posix.STDIN_FILENO);
    try std.testing.expect(stdin_copy >= 0);
    defer _ = std.c.close(stdin_copy);
    const stdout_copy = std.c.dup(std.posix.STDOUT_FILENO);
    try std.testing.expect(stdout_copy >= 0);
    defer _ = std.c.close(stdout_copy);
    try std.testing.expect(std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) >= 0);
    defer _ = std.c.dup2(stdin_copy, std.posix.STDIN_FILENO);
    try std.testing.expect(std.c.dup2(out_pipe[1], std.posix.STDOUT_FILENO) >= 0);
    defer _ = std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO);

    var buf: [512]u8 = undefined;
    installAbnormalExitHandlersWithProgress(null, false, setup.found);
    noteTerminalGivenBack();
    restoreTerminalForCrash();
    try std.testing.expectEqual(@as(usize, 0), CrashRestoreTest.drainReady(out_pipe[0], &buf));
    try std.testing.expect(!(try io_mod.tcgetattr(setup.pty.slave)).lflag.ICANON);

    installAbnormalExitHandlersWithProgress(null, false, setup.found);
    restoreTerminalForCrash();
    const n = CrashRestoreTest.drainReady(out_pipe[0], &buf);
    try std.testing.expectEqualStrings(abnormal_exit_restore, buf[0..n]);
    const restored = try io_mod.tcgetattr(setup.pty.slave);
    try std.testing.expect(restored.lflag.ICANON and restored.lflag.ECHO and restored.lflag.ISIG);
    restoreTerminalForCrash();
    try std.testing.expectEqual(@as(usize, 0), CrashRestoreTest.drainReady(out_pipe[0], &buf));

    uninstallAbnormalExitHandlers();
    try std.testing.expectEqual(RestoreMode.disarmed, restore_mode.load(.acquire));
    restoreTerminalForCrash();
    try std.testing.expectEqual(@as(usize, 0), CrashRestoreTest.drainReady(out_pipe[0], &buf));
}

test "fuzz crash terminal restore state machine" {
    if (comptime !shell_runtime.supports_resize_signal) return error.SkipZigTest;
    defer CrashRestoreTest.reset();
    defer resetExitLinesForTest();
    resetExitLinesForTest();

    var in_pipe: [2]std.c.fd_t = undefined;
    var out_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&in_pipe));
    defer _ = std.c.close(in_pipe[0]);
    defer _ = std.c.close(in_pipe[1]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
    defer _ = std.c.close(out_pipe[0]);
    defer _ = std.c.close(out_pipe[1]);

    const stdin_copy = std.c.dup(std.posix.STDIN_FILENO);
    const stdout_copy = std.c.dup(std.posix.STDOUT_FILENO);
    try std.testing.expect(stdin_copy >= 0 and stdout_copy >= 0);
    defer _ = std.c.close(stdin_copy);
    defer _ = std.c.close(stdout_copy);
    try std.testing.expect(std.c.dup2(in_pipe[0], std.posix.STDIN_FILENO) >= 0);
    try std.testing.expect(std.c.dup2(out_pipe[1], std.posix.STDOUT_FILENO) >= 0);
    defer _ = std.c.dup2(stdin_copy, std.posix.STDIN_FILENO);
    defer _ = std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO);

    var prng = std.Random.DefaultPrng.init(0x6372_6173_685f_7265);
    const rand = prng.random();
    const zero_termios = std.mem.zeroes(std.posix.termios);
    const modes = [_]RestoreMode{ .normal, .progress, .tmux };
    var buf: [512]u8 = undefined;

    for (0..3000) |_| {
        CrashRestoreTest.reset();
        var model_mode: RestoreMode = .disarmed;
        var model_given_back = false;
        var session_restores: usize = 0;

        const steps = rand.intRangeAtMost(usize, 1, 12);
        for (0..steps) |_| {
            const op = rand.uintLessThan(u8, 6);
            switch (op) {
                0 => {
                    const next_mode = modes[rand.uintLessThan(usize, modes.len)];
                    found_termios = zero_termios;
                    terminal_given_back.store(false, .release);
                    restore_mode.store(next_mode, .release);
                    model_mode = next_mode;
                    model_given_back = false;
                    session_restores = 0;
                    try std.testing.expectEqual(@as(usize, 0), CrashRestoreTest.drainReady(out_pipe[0], &buf));
                },
                1 => {
                    restore_mode.store(.disarmed, .release);
                    model_mode = .disarmed;
                    try std.testing.expectEqual(@as(usize, 0), CrashRestoreTest.drainReady(out_pipe[0], &buf));
                },
                2 => {
                    noteTerminalGivenBack();
                    model_given_back = true;
                    try std.testing.expectEqual(@as(usize, 0), CrashRestoreTest.drainReady(out_pipe[0], &buf));
                },
                3, 4 => {
                    if (op == 3) {
                        restoreTerminalForCrash();
                    } else {
                        try std.testing.expectEqual(@as(u8, 0), exitCutFinish(.signal));
                    }
                    const n = CrashRestoreTest.drainReady(out_pipe[0], &buf);
                    if (model_mode != .disarmed and !model_given_back) {
                        const expected: []const u8 = switch (model_mode) {
                            .disarmed => unreachable,
                            .normal => abnormal_exit_restore,
                            .progress => progress_abnormal_exit_restore,
                            .tmux => tmux_abnormal_exit_restore,
                        };
                        try std.testing.expectEqualStrings(expected, buf[0..n]);
                        model_given_back = true;
                        session_restores += 1;
                    } else {
                        try std.testing.expectEqual(@as(usize, 0), n);
                    }
                },
                5 => {
                    if (model_mode != .disarmed) {
                        const won = !terminal_given_back.swap(true, .acq_rel);
                        try std.testing.expectEqual(!model_given_back, won);
                        if (won) {
                            model_given_back = true;
                            session_restores += 1;
                        }
                    }
                },
                else => unreachable,
            }
            try std.testing.expect(session_restores <= 1);
            try std.testing.expectEqual(model_given_back, terminal_given_back.load(.acquire));
        }
    }
}

test "restoreTerminalForCrash races safely across threads" {
    if (comptime !shell_runtime.supports_resize_signal or !test_pty.supports_test_pty) return error.SkipZigTest;
    defer CrashRestoreTest.reset();
    CrashRestoreTest.reset();

    const setup = try CrashRestoreTest.openCookedAndRawPty();
    defer setup.pty.close();
    var out_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
    defer _ = std.c.close(out_pipe[0]);
    defer _ = std.c.close(out_pipe[1]);

    const stdin_copy = std.c.dup(std.posix.STDIN_FILENO);
    try std.testing.expect(stdin_copy >= 0);
    defer _ = std.c.close(stdin_copy);
    const stdout_copy = std.c.dup(std.posix.STDOUT_FILENO);
    try std.testing.expect(stdout_copy >= 0);
    defer _ = std.c.close(stdout_copy);
    try std.testing.expect(std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) >= 0);
    defer _ = std.c.dup2(stdin_copy, std.posix.STDIN_FILENO);
    try std.testing.expect(std.c.dup2(out_pipe[1], std.posix.STDOUT_FILENO) >= 0);
    defer _ = std.c.dup2(stdout_copy, std.posix.STDOUT_FILENO);

    const Gate = struct {
        ready: std.atomic.Value(u32) = .init(0),
        go: std.atomic.Value(bool) = .init(false),
        fn run(gate: *@This()) void {
            _ = gate.ready.fetchAdd(1, .acq_rel);
            while (!gate.go.load(.acquire)) std.atomic.spinLoopHint();
            restoreTerminalForCrash();
        }
    };

    const modes = [_]struct { mode: RestoreMode, seq: []const u8 }{
        .{ .mode = .normal, .seq = abnormal_exit_restore },
        .{ .mode = .progress, .seq = progress_abnormal_exit_restore },
        .{ .mode = .tmux, .seq = tmux_abnormal_exit_restore },
    };
    var buf: [512]u8 = undefined;
    for (0..200) |round| {
        try io_mod.tcsetattr(std.posix.STDIN_FILENO, .NOW, setup.raw);
        const entry = modes[round % modes.len];
        found_termios = setup.found;
        terminal_given_back.store(false, .release);
        restore_mode.store(entry.mode, .release);

        var gate: Gate = .{};
        const t1 = try std.Thread.spawn(.{}, Gate.run, .{&gate});
        errdefer {
            gate.go.store(true, .release);
            t1.join();
        }
        const t2 = try std.Thread.spawn(.{}, Gate.run, .{&gate});
        while (gate.ready.load(.acquire) < 2) std.atomic.spinLoopHint();
        gate.go.store(true, .release);
        t1.join();
        t2.join();

        const n = CrashRestoreTest.drainReady(out_pipe[0], &buf);
        try std.testing.expectEqualStrings(entry.seq, buf[0..n]);
        try std.testing.expect(terminal_given_back.load(.acquire));
        const after = try io_mod.tcgetattr(std.posix.STDIN_FILENO);
        try std.testing.expect(after.lflag.ICANON and after.lflag.ECHO and after.lflag.ISIG);
    }
}
