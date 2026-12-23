const std = @import("std");
const activity_runtime = @import("../core/output/activity_runtime.zig");
const builtin = @import("builtin");
const clipboard_protocol = @import("terminal/clipboard_protocol.zig");
const image_protocol = @import("terminal/image_protocol.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const test_pty = @import("../core/shared/test_pty.zig");
const child_wait = @import("../core/shared/child_wait.zig");
const poll_once = @import("../core/shared/poll_once.zig");
const terminal_env = @import("../core/shared/terminal_env.zig");
const types = @import("../core/shared/types.zig");
const transcript_runtime = @import("transcript/runtime.zig");
const frame_layout = @import("render_engine/frame_layout.zig");
const cursor_probe = @import("terminal/cursor_probe.zig");
const cooked_typeahead = @import("terminal/cooked_typeahead.zig");
const paste_marks = @import("terminal/paste_marks.zig");
pub const launch_cursor = @import("terminal/launch_cursor.zig");
const ready_read = @import("terminal/ready_read.zig");
const resize_runtime = @import("resize_runtime.zig");
const ui_terminal = @import("terminal/terminal.zig");
const terminal_hangup = @import("../core/shared/terminal_hangup.zig");
const wasm_terminal = if (builtin.target.os.tag == .wasi) @import("terminal/wasm_terminal.zig") else struct {};

const Allocator = std.mem.Allocator;
const Layout = types.Layout;
const Metrics = types.Metrics;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

pub const supports_resize_signal = resize_runtime.supports_resize_signal;
pub const ResizeHandler = if (builtin.target.os.tag == .wasi)
    *const fn () callconv(.c) void
else
    std.posix.Sigaction.handler_fn;
pub const ResizeApprovalInterlock = resize_runtime.ResizeApprovalInterlock;
pub const RedrawMode = resize_runtime.RedrawMode;

var resize_wake_write_fd: if (supports_resize_signal) std.atomic.Value(std.posix.fd_t) else void =
    if (supports_resize_signal) .init(-1) else {};

/// Ends the loop's wait for input from any thread, as a resize does: the loop
/// only drains the pipe, then runs one pass.
pub fn wakeLoop() void {
    notifyResizeWakePipe();
}

/// Called from the SIGWINCH handler, so it only loads an atomic and writes one
/// byte, and it keeps the interrupted code's errno.
pub fn notifyResizeWakePipe() void {
    if (!supports_resize_signal) return;
    const fd = resize_wake_write_fd.load(.acquire);
    if (fd < 0) return;
    const saved_errno = std.c._errno().*;
    defer std.c._errno().* = saved_errno;
    const byte = [_]u8{1};
    while (true) {
        const rc = std.c.write(fd, &byte, 1);
        if (rc >= 0) return;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            .AGAIN => return,
            else => return,
        }
    }
}

fn closeWakePipe(pipe: *[2]std.posix.fd_t) void {
    for (pipe) |*fd| {
        if (fd.* >= 0) {
            _ = std.c.close(fd.*);
            fd.* = -1;
        }
    }
}

/// FIONREAD. Zig's `std.c.T` has no such member on macOS, so it is spelled
/// out there and on the BSDs, as `test_pty.zig` spells out TIOCSWINSZ.
const queued_bytes_request: c_int = switch (builtin.target.os.tag) {
    .linux => @intCast(std.os.linux.T.FIONREAD),
    else => @bitCast(@as(u32, 0x4004667F)),
};

/// How many bytes wait to be read on the tty `fd`.
pub fn queuedInputBytes(fd: std.posix.fd_t) error{QueueUnreadable}!usize {
    var queued: c_int = 0;
    if (std.c.ioctl(fd, queued_bytes_request, &queued) != 0 or queued < 0) return error.QueueUnreadable;
    return @intCast(queued);
}

/// The type-ahead that the tty's queued byte count gives. A count fx could
/// not read converts nothing, and a trace line says so.
fn typeaheadFromQueue(found: cooked_typeahead.FoundMode, queued: error{QueueUnreadable}!usize) cooked_typeahead.Typeahead {
    const count = queued catch |err| {
        debug_trace.logf("input", "event=typeahead_unconverted reason=queue_unreadable err={s}", .{@errorName(err)});
        return .{};
    };
    if (count > 0) debug_trace.logf("input", "event=typeahead_paste bytes={d}", .{count});
    return cooked_typeahead.Typeahead.start(found, count);
}

fn drainNonblockingPipe(fd: std.posix.fd_t) void {
    var buf: [64]u8 = undefined;
    while (true) {
        const rc = std.c.read(fd, &buf, buf.len);
        if (rc > 0) continue;
        if (rc < 0 and std.posix.errno(rc) == .INTR) continue;
        return;
    }
}

fn pollResultFromRevents(revents: i16) PollResult {
    return .{
        .readable = (revents & std.posix.POLL.IN) != 0,
        .hung_up = (revents & std.posix.POLL.HUP) != 0,
        // macOS sets POLLNVAL when session teardown revokes the tty (`tests/tla/terminal_hangup/TerminalHangup.tla` `NoSpin`).
        .has_error = (revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0,
    };
}

pub const PollResult = struct {
    readable: bool = false,
    hung_up: bool = false,
    has_error: bool = false,

    pub fn closed(self: PollResult) bool {
        return self.hung_up or self.has_error;
    }
};

pub const CursorPosition = cursor_probe.Position;

pub const AlternateScreenOwner = enum {
    none,
    file_approval,
    full_transcript,
    catalog_menu,
};

/// The most bytes the cursor probe reads past its deadline, of the bytes
/// that already wait: a reply that came in time is still read late, and
/// input that never stops cannot keep the probe going.
const cursor_probe_late_bytes = 256;
/// Room for the escape sequence the probe reads now, which may be its answer;
/// the longest answer, `ESC [65535;65535R`, is 14 bytes.
const cursor_probe_window_bytes = 32;

pub const TerminalState = struct {
    stdin_fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    original_termios: std.posix.termios = undefined,
    raw_enabled: bool = false,
    alternate_screen_owner: AlternateScreenOwner = .none,
    /// Monotonic count of transitions into a non-`.none` alternate screen
    /// (`app_lifecycle.setAlternateScreenOwner`), so a screen that opens and
    /// closes between two snapshots is still detected.
    alternate_screens_opened: u32 = 0,
    alternate_frame_layout: frame_layout.CommittedLayoutSnapshot = .{},
    alternate_mouse_tracking_active: bool = false,
    alternate_kitty_keyboard_active: bool = false,
    signal_handler_installed: bool = false,
    old_winch_action: ?std.posix.Sigaction = null,
    test_write_sink: if (builtin.is_test) ?*std.Io.Writer else void = if (builtin.is_test) null else {},
    /// Test only: how many of the next reads report `error.WouldBlock`, as a
    /// terminal that reads without waiting can after a poll said it was ready.
    test_would_block_reads: if (builtin.is_test) u8 else void = if (builtin.is_test) 0 else {},
    /// The one tty writer, from the moment the interactive shell exists
    /// until it shuts down (`app_lifecycle.bootstrapInteractiveApp`). The
    /// control writes below go through it, after any bytes a busy terminal
    /// is still owed (`transcript_io.OwedBytes`); without it they write to
    /// stdout themselves.
    tty_writer: ?TtyWriter = null,
    resize_wake_pipe: [2]std.posix.fd_t = .{ -1, -1 },
    /// The keys typed before raw mode turned on that `read` has not
    /// returned yet (`cooked_typeahead.zig`).
    typeahead: cooked_typeahead.Typeahead = .{},
    /// This terminal hands every byte it reads on to its reader for as long as
    /// fx runs, as the shell does, so the type-ahead's paste may read the
    /// bytes that wait in the tty as it ends (`joinTypeahead`). A short probe,
    /// such as `fx ask`'s cursor probe, leaves it off: it drops its terminal
    /// once it has its answer, so it reads only the bytes it asks for, and a
    /// paste after its answer stays whole in the tty for the next reader.
    joins_typeahead_tail: bool = false,
    /// fx ask's paste tracker, which must see every byte fx ask reads from
    /// its terminal, the probe's included: a paste's end marker that a probe
    /// read unseen would leave the paste open.
    paste_seen: ?*paste_marks.Tracker = null,

    const TtyWriter = struct {
        shell: *transcript_runtime.TranscriptRuntime,
        metrics: *types.Metrics,
    };

    pub fn fileApprovalScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .file_approval;
    }

    pub fn fullTranscriptScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .full_transcript;
    }

    pub fn catalogMenuScreenActive(self: TerminalState) bool {
        return self.alternate_screen_owner == .catalog_menu;
    }

    pub fn ensureInteractive(self: TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) return;
        // A terminal that hung up before startup ends the launch quietly
        // (`tests/tla/terminal_hangup/TerminalHangup.tla` `GoneIsQuiet`).
        try terminal_hangup.requireTerminals(self.stdin_fd, std.posix.STDOUT_FILENO);
        // The session draws with cursor movement, which TERM=dumb lacks.
        if (terminal_env.dumbTerminal()) return error.DumbTerminal;
    }

    pub fn captureOriginalTermios(self: *TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) return;
        self.original_termios = try io_mod.tcgetattr(self.stdin_fd);
    }

    pub fn enableRawMode(self: *TerminalState) !void {
        if (comptime builtin.target.os.tag == .wasi) {
            self.raw_enabled = true;
            return;
        }
        var raw = self.original_termios;

        raw.iflag.BRKINT = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INLCR = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        const vmin_idx = vminIndex();
        const vtime_idx = vtimeIndex();
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }

        try io_mod.tcsetattr(self.stdin_fd, .NOW, raw);
        self.raw_enabled = true;
        self.noteTypeahead();
    }

    /// Counts the keys typed before raw mode turned on, which still wait in
    /// the tty as the cooked input of the mode fx found.
    fn noteTypeahead(self: *TerminalState) void {
        const found: cooked_typeahead.FoundMode = .{
            .canonical = self.original_termios.lflag.ICANON,
            .cr_to_nl = self.original_termios.iflag.ICRNL,
        };
        self.typeahead = .{};
        if (!found.canonical or !found.cr_to_nl) return;
        self.typeahead = typeaheadFromQueue(found, queuedInputBytes(self.stdin_fd));
        self.holdTypeahead();
    }

    /// Reads the type-ahead into its hold now, while every byte of it waits
    /// in the tty. A type-ahead that leaves nothing to hand on, such as one
    /// of escape sequences and an Enter, is then done before the first
    /// `read`, which would otherwise wait for the next key with no frame
    /// drawn, as on a resume from a job-control stop.
    fn holdTypeahead(self: *TerminalState) void {
        while (self.typeahead.holding()) {
            const n = self.readTty(self.typeahead.holdSpace()) catch |err| {
                debug_trace.logf("input", "event=typeahead_dropped reason=read_failed err={s} bytes={d}", .{ @errorName(err), self.typeahead.left });
                self.typeahead = .{};
                return;
            };
            if (n == 0) {
                debug_trace.logf("input", "event=typeahead_dropped reason=terminal_gone bytes={d}", .{self.typeahead.left});
                self.typeahead = .{};
                return;
            }
            self.typeahead.took(n);
        }
        self.traceTypeaheadSequences();
    }

    pub fn disableRawMode(self: *TerminalState) void {
        if (!self.raw_enabled) return;
        if (comptime builtin.target.os.tag != .wasi) {
            // Best-effort restore on teardown; a tty that has hung up or been
            // revoked leaves nothing to restore.
            io_mod.setTerminalMode(self.stdin_fd, self.original_termios) catch {};
        }
        self.raw_enabled = false;
    }

    /// `disableRawMode` without dropping unread input: fx ask's probe keeps
    /// what waits for its paste tracker and its prompts, since a paste's
    /// start marker that a drop deleted unseen would leave the paste's rest
    /// unmarked.
    pub fn disableRawModeKeepingInput(self: *TerminalState) void {
        if (!self.raw_enabled) return;
        if (comptime builtin.target.os.tag != .wasi) {
            // A terminal that takes no mode back has hung up or gone; the
            // close or the next read finds that.
            io_mod.tcsetattr(self.stdin_fd, .NOW, self.original_termios) catch |err| {
                debug_trace.logf("terminal", "terminal mode not put back after the probe err={s}", .{@errorName(err)});
            };
        }
        self.raw_enabled = false;
    }

    pub fn installResizeSignal(self: *TerminalState, handler: ResizeHandler) void {
        if (!supports_resize_signal) return;

        if (self.resize_wake_pipe[0] < 0) {
            self.resize_wake_pipe = std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }) catch |err| blk: {
                debug_trace.logf("resize", "resize_wake_pipe_failed err={s} fallback=poll_timeout", .{@errorName(err)});
                break :blk .{ -1, -1 };
            };
        }
        if (self.resize_wake_pipe[1] >= 0) {
            resize_wake_write_fd.store(self.resize_wake_pipe[1], .release);
        }

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };

        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.WINCH, &act, &old);
        self.old_winch_action = old;
        self.signal_handler_installed = true;
    }

    pub fn uninstallResizeSignal(self: *TerminalState) void {
        if (!supports_resize_signal) return;
        if (self.signal_handler_installed) {
            if (self.old_winch_action) |old| {
                std.posix.sigaction(std.posix.SIG.WINCH, &old, null);
            }
            self.signal_handler_installed = false;
        }
        resize_wake_write_fd.store(-1, .release);
        // The wake pipe stays open: a handler already running on another
        // thread may have loaded its fd, and closing it here would let that
        // write land in a reused descriptor. The next install reuses it, and
        // it closes when the process exits.
    }

    pub fn queryLayout(self: TerminalState, footer_rows: u16) !Layout {
        return if (comptime builtin.target.os.tag == .wasi)
            wasm_terminal.queryLayout(footer_rows)
        else
            ui_terminal.queryLayout(self.stdin_fd, footer_rows);
    }

    /// Where the cursor is, for `fx ask`'s output, which waits for the
    /// answer at most 100 ms after the query. The interactive launch asks
    /// with `askLaunchCursor` instead.
    pub fn queryCursorPosition(self: *TerminalState) !CursorPosition {
        if (comptime builtin.target.os.tag == .wasi) {
            // JavaScript hosts provide a fresh terminal surface rather than an
            // existing shell viewport, so there are no launch rows to preserve.
            return .{ .row = 1, .col = 1 };
        }
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), "\x1b[6n");
        return self.readCursorPositionUntilDeadline(io_mod.milliTimestamp() + 100);
    }

    /// Sends the launch cursor query (`launch_cursor.zig`) through the one
    /// tty writer. A JavaScript host shows a fresh terminal with no rows of
    /// its own above fx, so fx starts at the top without asking.
    pub fn askLaunchCursor(self: TerminalState, launch: *launch_cursor.LaunchCursor) !void {
        if (comptime builtin.target.os.tag == .wasi) return launch.noteFreshSurface();
        const query = self.cursorQueryBytes(.ansi_tagged);
        if (self.writeThroughShell(query)) |written| {
            try written;
        } else {
            var stdout_file = std.Io.File.stdout();
            try stdout_file.writeStreamingAll(io_mod.getIo(), query);
        }
        launch.noteAsked(io_mod.milliTimestamp());
    }

    /// Reads the launch cursor answer until it comes whole or its deadline
    /// passes. Past the deadline, bytes that already wait are still read: an
    /// answer that came in time was only read late. A resize wake does not
    /// end the wait. When no byte waits, the bytes read so far end a
    /// delivery (`LaunchCursor.endDelivery`), as in the input loop. The
    /// answer ends the wait but no delivery, since a paste can hold bytes
    /// that look like it: fx holds the bytes still ready
    /// after it, and the delivery ends where none are
    /// (`readLaunchBytesWhileReady`).
    pub fn awaitLaunchCursorAnswer(self: *TerminalState, launch: *launch_cursor.LaunchCursor) void {
        // The theme probe may have read the answer already; then its own read decided.
        if (!launch.waiting()) return;
        defer if (launch.position != null) self.readLaunchBytesWhileReady(launch);
        while (launch.waiting()) {
            if (!launch.canTakeByte()) {
                launch.giveUp(.hold_full);
                // Bytes still ready may be the rest of the last held delivery.
                const after = self.pollInput(0) catch return;
                if (after.readable) launch.continuesInTerminal();
                return;
            }
            const ready = self.pollInput(0) catch return launch.giveUp(.terminal_closed);
            if (!ready.readable and !ready.closed()) launch.endDelivery();
            const remaining_ms = launch.remainingMs(io_mod.milliTimestamp());
            const poll = if (ready.readable or ready.closed()) ready else self.pollInput(remaining_ms) catch return launch.giveUp(.terminal_closed);
            if (poll.closed()) return launch.giveUp(.terminal_closed);
            if (!poll.readable) {
                if (remaining_ms == 0) return launch.giveUp(.no_answer);
                continue;
            }
            var byte: [1]u8 = undefined;
            switch (ready_read.afterReady(self.read(&byte))) {
                .bytes => {
                    launch.feed(byte[0]);
                    if (self.takeTypeaheadEnd() and self.nothingWaits()) launch.endDelivery();
                },
                // Past the deadline, nothing waits after all.
                .again => if (remaining_ms == 0) return launch.giveUp(.no_answer),
                .ended, .failed => return launch.giveUp(.terminal_closed),
            }
        }
    }

    /// After a launch read stopped at an answer, a fence, or the end of its
    /// buffer, which the bytes decided and not the terminal: holds every byte
    /// the terminal has ready, so the held delivery ends where the terminal
    /// had none (`LaunchCursor.endDelivery`). Bytes in the same write as a
    /// paste's end then stay that paste's suffix, also after bytes shaped
    /// like a reply, and a key typed later is a delivery
    /// of its own. It never waits. A hold that fills leaves the rest of the
    /// delivery in the terminal (`LaunchCursor.continuesInTerminal`).
    pub fn readLaunchBytesWhileReady(self: *TerminalState, launch: *launch_cursor.LaunchCursor) void {
        while (true) {
            const ready = self.pollInput(0) catch return;
            if (ready.closed()) return;
            if (!ready.readable) return launch.endDelivery();
            if (!launch.canTakeByte()) return launch.continuesInTerminal();
            var byte: [1]u8 = undefined;
            const n = self.read(&byte) catch return;
            if (n == 0) return;
            launch.feed(byte[0]);
            if (self.takeTypeaheadEnd() and self.nothingWaits()) launch.endDelivery();
        }
    }

    fn readCursorPositionUntilDeadline(self: *TerminalState, deadline_ms: i64) !CursorPosition {
        // The answer starts at an escape, so only the bytes from the last
        // escape on can be part of it. Keys typed before the answer and
        // replies that came late ahead of it, however many, never cut it
        // The probe reads one byte at a
        // time, so the bytes after the answer stay for their reader.
        var window: [cursor_probe_window_bytes]u8 = undefined;
        var len: usize = 0;
        var late_bytes: usize = 0;

        while (true) {
            // Past the deadline, bytes that already wait are still read, up
            // to a bound: a reply that came in time was only read late. The
            // loop ends when none wait.
            const now_ms = io_mod.milliTimestamp();
            const remaining_ms: i32 = if (now_ms >= deadline_ms) 0 else @intCast(deadline_ms - now_ms);
            if (remaining_ms == 0 and late_bytes == cursor_probe_late_bytes) break;
            const poll = try self.pollInput(remaining_ms);
            if (poll.closed()) break;
            if (!poll.readable) {
                if (remaining_ms == 0) break;
                continue;
            }

            var byte: [1]u8 = undefined;
            switch (ready_read.afterReady(self.read(&byte))) {
                .bytes => {},
                // Past the deadline, nothing waits after all.
                .again => if (remaining_ms == 0) break else continue,
                .ended => break,
                .failed => |err| return err,
            }
            if (remaining_ms == 0) late_bytes += 1;
            // A sequence longer than any answer is no answer.
            if (byte[0] == 0x1b or len == window.len) len = 0;
            window[len] = byte[0];
            len += 1;
            if (cursor_probe.findPositionResponse(window[0..len]) != null) break;
        }

        return cursor_probe.parsePositionResponse(window[0..len]);
    }

    /// Writes `bytes` through the one tty writer, or null when there is none
    /// yet and the caller writes them itself.
    fn writeThroughShell(self: TerminalState, bytes: []const u8) ?anyerror!void {
        const writer = self.tty_writer orelse return null;
        return writer.shell.writeTerminalBytes(writer.metrics, bytes);
    }

    pub fn requestResizeCursorPosition(
        self: TerminalState,
        protocol: cursor_probe.Protocol,
    ) !void {
        const query = self.cursorQueryBytes(protocol);
        if (self.writeThroughShell(query)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), query);
    }

    /// The cursor query, inside a synchronized update only when the frames
    /// use one: the shell's `sync_updates_enabled`, or the same environment
    /// rule before there is a shell.
    fn cursorQueryBytes(self: TerminalState, protocol: cursor_probe.Protocol) []const u8 {
        const synchronized = if (self.tty_writer) |writer|
            writer.shell.sync_updates_enabled
        else
            syncUpdatesEnabledForValues(io_mod.getenv("FX_SYNC_UPDATES"), io_mod.getenv("TERM"));
        return cursor_probe.queryBytes(protocol, synchronized);
    }

    pub fn enableBracketedPaste(self: TerminalState, paste_events_enabled: bool) !void {
        const seq = ui_terminal.bracketedPasteRearmSequence(
            io_mod.getenv("TMUX"),
            paste_events_enabled,
        );
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(seq);
                return;
            }
        }
        if (self.writeThroughShell(seq)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), seq);
    }

    pub fn enableThemeNotifications(self: TerminalState) !void {
        if (self.writeThroughShell(ui_terminal.theme_notification_enable_sequence)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_notification_enable_sequence);
    }

    pub fn requestThemeColorScheme(self: TerminalState) !void {
        if (self.writeThroughShell(ui_terminal.theme_color_scheme_query)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_color_scheme_query);
    }

    /// Asks the terminal whether it draws images (`image_protocol.query`).
    pub fn requestImageSupport(self: TerminalState) !void {
        if (self.writeThroughShell(image_protocol.query)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), image_protocol.query);
    }

    pub fn requestThemeResponseFence(self: TerminalState) !void {
        if (self.writeThroughShell(ui_terminal.theme_response_fence_query)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_response_fence_query);
    }

    pub fn requestThemeBackground(self: TerminalState) !void {
        if (self.writeThroughShell(ui_terminal.theme_background_query_with_fence)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.theme_background_query_with_fence);
    }

    /// Asks the terminal for the clipboard image (`clipboard_protocol`).
    pub fn requestClipboardImage(self: TerminalState) !void {
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(clipboard_protocol.image_read_request);
                return;
            }
        }
        if (self.writeThroughShell(clipboard_protocol.image_read_request)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), clipboard_protocol.image_read_request);
    }

    /// Writes an encoded OSC 5522 paste-event follow-up read request.
    pub fn requestClipboardPasteRead(self: TerminalState, request_bytes: []const u8) !void {
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(request_bytes);
                return;
            }
        }
        if (self.writeThroughShell(request_bytes)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), request_bytes);
    }

    /// Turns off kitty paste events (DEC mode 5522) for the rest of the session.
    pub fn disablePasteEvents(self: TerminalState) !void {
        if (comptime builtin.is_test) {
            if (self.test_write_sink) |sink| {
                try sink.writeAll(ui_terminal.paste_events_disable_sequence);
                return;
            }
        }
        if (self.writeThroughShell(ui_terminal.paste_events_disable_sequence)) |written| return written;
        var stdout_file = std.Io.File.stdout();
        try stdout_file.writeStreamingAll(io_mod.getIo(), ui_terminal.paste_events_disable_sequence);
    }

    pub fn read(self: *TerminalState, out: []u8) !usize {
        if (comptime builtin.target.os.tag == .wasi) {
            return std.Io.File.stdin().readStreaming(io_mod.getIo(), &.{out});
        }
        if (comptime builtin.is_test) {
            if (self.test_would_block_reads > 0) {
                self.test_would_block_reads -= 1;
                return error.WouldBlock;
            }
        }
        // Cooked type-ahead goes on as one paste of its text, without its
        // escape sequences (`cooked_typeahead.zig`): its markers and held
        // bytes wait in fx, the rest in the tty.
        while (true) {
            if (self.joins_typeahead_tail and self.typeahead.ending()) self.joinTypeahead();
            if (self.typeahead.waiting()) return self.typeahead.handOn(out);
            if (self.typeahead.holding()) {
                const n = try self.readTty(self.typeahead.holdSpace());
                if (n == 0) return 0;
                self.typeahead.took(n);
                self.traceTypeaheadSequences();
                continue;
            }
            const n = try self.readTty(out[0..self.typeahead.readLimit(out.len)]);
            if (n == 0) return 0;
            const kept = self.typeahead.take(out[0..n]);
            self.traceTypeaheadSequences();
            // Type-ahead that kept nothing, such as its final line feed,
            // hands on nothing: its end marker or the next bytes follow.
            if (kept > 0) return kept;
        }
    }

    /// Right before the type-ahead's paste ends, reads the bytes that wait in
    /// the tty now: they came while it was read, with no pause, and their
    /// text joins the paste (`Typeahead.join`). A key typed right after raw
    /// mode is then no suffix of the paste, which drops it, and a tail of a
    /// paste that raw mode cut sends nothing (`RULES.md` R3.8). A tty whose
    /// queue can't be read joins nothing.
    fn joinTypeahead(self: *TerminalState) void {
        const space = self.typeahead.joinSpace();
        const queued = queuedInputBytes(self.stdin_fd) catch {
            self.typeahead.join(0, false);
            return;
        };
        if (queued == 0) return self.typeahead.join(0, true);
        const n = self.readTty(space[0..@min(space.len, queued)]) catch 0;
        self.typeahead.join(n, n == queued);
    }

    /// True once, right after a read handed on the end marker of a type-ahead
    /// paste whose end may be a delivery's: nothing waited in the tty but its
    /// text (`Typeahead.takeEnd`). Its reader ends the delivery there only
    /// when nothing waits right after that read either, so a key typed later
    /// is a delivery of its own, never the paste's suffix, which would drop it
    /// (`RULES.md` R3.8), and a byte that already waits stays the suffix.
    pub fn takeTypeaheadEnd(self: *TerminalState) bool {
        return self.typeahead.takeEnd();
    }

    /// Says, once the type-ahead was read, how many escape sequences it
    /// dropped, terminal replies among them, by count and never by content.
    fn traceTypeaheadSequences(self: *TerminalState) void {
        const dropped = self.typeahead.report() orelse return;
        if (dropped == 0) return;
        debug_trace.logf("input", "event=typeahead_sequences_dropped count={d}", .{dropped});
    }

    fn readTty(self: TerminalState, out: []u8) !usize {
        const n = std.posix.read(self.stdin_fd, out) catch |err| {
            if (terminal_hangup.terminalGone(self.stdin_fd, err)) return 0;
            return err;
        };
        if (self.paste_seen) |marks| _ = marks.feedAll(out[0..n]);
        return n;
    }

    /// Whether terminal bytes wait to be read now (`peekInput`).
    pub fn inputWaiting(self: TerminalState) bool {
        const state = self.peekInput() catch return false;
        return state.readable;
    }

    /// Whether no terminal byte waits now, as far as fx can tell: a peek that
    /// fails says a byte may wait.
    pub fn nothingWaits(self: TerminalState) bool {
        const state = self.peekInput() catch return false;
        return !state.readable;
    }

    /// What stdin holds now, without waiting. It polls stdin alone, so a
    /// look from outside the event loop leaves the resize wake pipe for the
    /// loop's `pollInput`, and the loop still redraws after a resize.
    pub fn peekInput(self: TerminalState) !PollResult {
        if (comptime builtin.target.os.tag == .wasi) return wasmPollResult(0);
        if (self.typeahead.waiting()) return .{ .readable = true };
        return self.pollStdin(0);
    }

    /// Waits at most `timeout_ms` for input. A signal ends the wait with
    /// nothing to read, so a caller with a deadline, such as the theme
    /// query, works out the time left again.
    pub fn pollInput(self: TerminalState, timeout_ms: i32) !PollResult {
        if (comptime builtin.target.os.tag == .wasi) return wasmPollResult(timeout_ms);
        // Type-ahead bytes that wait in fx, not in the tty, are input too.
        if (self.typeahead.waiting()) return .{ .readable = true };
        const wake_fd = self.resize_wake_pipe[0];
        if (wake_fd < 0) return self.pollStdin(timeout_ms);

        var fds = [_]std.posix.pollfd{
            .{
                .fd = self.stdin_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
            .{
                .fd = wake_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };
        if (try poll_once.pollOnce(&fds, timeout_ms) == .interrupted) return .{};
        if ((fds[1].revents & std.posix.POLL.IN) != 0) {
            drainNonblockingPipe(wake_fd);
        }
        // Hangup and error state must come only from stdin (`TerminalHangup.tla` `NoSpin`).
        return pollResultFromRevents(fds[0].revents);
    }

    /// Waits as `pollInput` does, and also wakes when `output`, a terminal
    /// that held back owed bytes, has room again, or when `extra_read` (such
    /// as the intercom doorbell socket) becomes readable. Pass `-1` for an
    /// unused descriptor. The loop asks `output` only while bytes are owed, so
    /// it never spins on a terminal that is always writable.
    pub fn pollInputOrWritable(self: TerminalState, timeout_ms: i32, output: std.posix.fd_t, extra_read: std.posix.fd_t) !PollResult {
        if (comptime builtin.target.os.tag == .wasi) return wasmPollResult(timeout_ms);
        if (self.typeahead.waiting()) return .{ .readable = true };
        const wake_fd = self.resize_wake_pipe[0];
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.stdin_fd, .events = std.posix.POLL.IN, .revents = 0 },
            // poll skips a negative descriptor.
            .{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = output, .events = std.posix.POLL.OUT, .revents = 0 },
            .{ .fd = extra_read, .events = std.posix.POLL.IN, .revents = 0 },
        };
        if (try poll_once.pollOnce(&fds, timeout_ms) == .interrupted) return .{};
        if (wake_fd >= 0 and (fds[1].revents & std.posix.POLL.IN) != 0) {
            drainNonblockingPipe(wake_fd);
        }
        // Hangup, readability, and error state must come only from stdin
        // (`TerminalHangup.tla` `NoSpin`). Wakes for room or `extra_read` need
        // no flag: the loop drains owed bytes and collects facts on the next pass.
        return pollResultFromRevents(fds[0].revents);
    }

    fn pollStdin(self: TerminalState, timeout_ms: i32) !PollResult {
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stdin_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        if (try poll_once.pollOnce(&fds, timeout_ms) == .interrupted) return .{};
        return pollResultFromRevents(fds[0].revents);
    }

    fn wasmPollResult(timeout_ms: i32) PollResult {
        return switch (wasm_terminal.pollInput(timeout_ms)) {
            1 => .{ .readable = true },
            -1 => .{ .hung_up = true },
            else => .{},
        };
    }
};

pub fn detectSyncUpdatesEnabled(_: Allocator) bool {
    return syncUpdatesEnabledForValues(io_mod.getenv("FX_SYNC_UPDATES"), io_mod.getenv("TERM"));
}

pub fn detectHistoryResetUsesRis(_: Allocator) bool {
    return historyResetUsesRisForValues(
        io_mod.getenv("TERM_PROGRAM"),
        io_mod.getenv("TMUX"),
    );
}

pub fn applyToolLifecycle(
    alloc: Allocator,
    shell: anytype,
    event: types.ToolLifecycleEvent,
) !?types.ToolActivityKind {
    return shell.applyToolLifecycle(alloc, event);
}

pub fn applyToolLifecyclePreservingNormalBufferAnchor(
    alloc: Allocator,
    shell: anytype,
    event: types.ToolLifecycleEvent,
) !?types.ToolActivityKind {
    const Shell = @TypeOf(shell.*);
    if (comptime @hasDecl(Shell, "applyToolLifecyclePreservingNormalBufferAnchor")) {
        return shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event);
    }
    return shell.applyToolLifecycle(alloc, event);
}

pub fn finishLifecycleBatch(
    alloc: Allocator,
    shell: anytype,
) !void {
    return shell.finishLifecycleBatch(alloc);
}

pub fn activityProjection(
    shell: anytype,
) activity_runtime.ActivityProjection {
    return shell.activityProjection();
}

pub fn focusedToolEntryId(shell: anytype) ?u32 {
    return shell.focusedToolEntryId();
}

pub fn focusedToolActivityKind(
    shell: anytype,
) ?types.ToolActivityKind {
    return shell.focusedToolActivityKind();
}

pub fn activeToolActivityCount(shell: anytype) usize {
    return shell.activeToolActivityCount();
}

pub fn presentActiveToolCancellation(
    alloc: Allocator,
    shell: anytype,
) !bool {
    const Shell = @TypeOf(shell.*);
    if (comptime !@hasDecl(Shell, "presentActiveToolCancellation")) {
        return false;
    }
    return shell.presentActiveToolCancellation(alloc);
}

pub fn presentActiveToolCancelling(alloc: Allocator, shell: anytype) !bool {
    if (comptime !@hasDecl(@TypeOf(shell.*), "presentActiveToolCancelling")) return false;
    return shell.presentActiveToolCancelling(alloc);
}

pub const CancelQuestion = transcript_runtime.CancelQuestion;

/// The entry id of the "Cancelling…" line, or 0 when the shell writes none.
pub fn writeTurnCancelling(alloc: Allocator, shell: anytype, metrics: *Metrics, question: CancelQuestion) !u32 {
    if (comptime !@hasDecl(@TypeOf(shell.*), "writeTurnCancelling")) return 0;
    return shell.writeTurnCancelling(alloc, metrics, question);
}

pub fn writeTurnCancellation(
    alloc: Allocator,
    shell: anytype,
    metrics: *Metrics,
    record: bool,
    question: CancelQuestion,
) !void {
    const Shell = @TypeOf(shell.*);
    if (comptime !@hasDecl(Shell, "writeTurnCancellation")) return;
    try shell.writeTurnCancellation(alloc, metrics, record, question);
}

pub fn writeTurnCancellationReturningEntryId(
    alloc: Allocator,
    shell: anytype,
    metrics: *Metrics,
    record: bool,
    question: CancelQuestion,
) !u32 {
    const Shell = @TypeOf(shell.*);
    if (comptime @hasDecl(Shell, "writeTurnCancellationReturningEntryId")) {
        return shell.writeTurnCancellationReturningEntryId(alloc, metrics, record, question);
    }
    if (comptime @hasDecl(Shell, "writeTurnCancellation")) {
        try shell.writeTurnCancellation(alloc, metrics, record, question);
    }
    return 0;
}

pub fn requestRedraw(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    mode: RedrawMode,
) !void {
    return resize_runtime.requestRedraw(shell, metrics, mode);
}

pub fn collectResizeFacts(
    terminal: TerminalState,
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    probe: *cursor_probe.Parser,
    resize_interlock: *ResizeApprovalInterlock,
    footer_rows: u16,
    debounce_ms: i64,
    cursor_probe_allowed: bool,
) !void {
    return resize_runtime.collectResizeFacts(
        terminal,
        shell,
        metrics,
        probe,
        resize_interlock,
        footer_rows,
        debounce_ms,
        cursor_probe_allowed,
    );
}

pub fn admitResizeSignal(
    shell: *TranscriptRuntime,
    resize_interlock: *ResizeApprovalInterlock,
    now_ms: i64,
    debounce_ms: i64,
    source: []const u8,
) bool {
    return resize_runtime.admitResizeSignal(
        shell,
        resize_interlock,
        now_ms,
        debounce_ms,
        source,
    );
}

pub fn resizeLifecycleIdle(shell: anytype) bool {
    return resize_runtime.lifecycleIdle(shell);
}

pub fn resizeBlocksFrameCommit(shell: anytype) bool {
    return resize_runtime.blocksFrameCommit(shell);
}

pub const ResizeFrameCommit = resize_runtime.FrameCommit;

pub fn pendingResizeFrameCommit(shell: anytype, resize_reason: bool) ResizeFrameCommit {
    return resize_runtime.pendingFrameCommit(shell, resize_reason);
}

pub fn acknowledgeResizeFrameCommit(shell: anytype, commit: ResizeFrameCommit) void {
    resize_runtime.acknowledgeFrameCommit(shell, commit);
}

pub fn completeResizeCursorProbe(
    shell: *TranscriptRuntime,
    position: CursorPosition,
) void {
    resize_runtime.completeResizeCursorProbe(shell, position);
}

pub fn suspendResizeCursorProbeForPaste(probe: *cursor_probe.Parser) void {
    return resize_runtime.suspendResizeCursorProbeForPaste(probe);
}

pub fn resumeResizeCursorProbeAfterPaste(probe: *cursor_probe.Parser, now_ms: i64) void {
    return resize_runtime.resumeResizeCursorProbeAfterPaste(probe, now_ms);
}

pub fn applyResizeWithLayout(
    shell: *TranscriptRuntime,
    metrics: *Metrics,
    new_layout: Layout,
    settled: bool,
) !void {
    return resize_runtime.applyResizeWithLayout(shell, metrics, new_layout, settled);
}

pub fn normalizeStartCursor(layout: Layout, position: CursorPosition) CursorPosition {
    if (layout.rows == 0) return .{ .row = 1, .col = 1 };
    var row = @min(@max(position.row, 1), layout.rows);
    const col = if (layout.cols == 0) 1 else @min(@max(position.col, 1), layout.cols);
    if (col > 1 and row < layout.rows) row += 1;
    return .{ .row = row, .col = 1 };
}

fn syncUpdatesEnabledForValues(override: ?[]const u8, term: ?[]const u8) bool {
    if (override) |value| {
        if (std.ascii.eqlIgnoreCase(value, "0") or
            std.ascii.eqlIgnoreCase(value, "false") or
            std.ascii.eqlIgnoreCase(value, "off"))
        {
            return false;
        }
        if (std.ascii.eqlIgnoreCase(value, "1") or
            std.ascii.eqlIgnoreCase(value, "true") or
            std.ascii.eqlIgnoreCase(value, "on"))
        {
            return true;
        }
    }

    if (term) |value| {
        if (std.mem.eql(u8, value, "dumb")) return false;
    }

    return true;
}

fn historyResetUsesRisForValues(term_program: ?[]const u8, tmux: ?[]const u8) bool {
    return tmux == null and
        term_program != null and
        std.mem.eql(u8, term_program.?, "Apple_Terminal");
}

fn vminIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 6,
        .macos, .ios, .tvos, .watchos, .visionos => 16,
        .freebsd, .netbsd, .dragonfly, .openbsd => 16,
        else => 16,
    };
}

fn vtimeIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 5,
        .macos, .ios, .tvos, .watchos, .visionos => 17,
        .freebsd, .netbsd, .dragonfly, .openbsd => 17,
        else => 17,
    };
}

test "sync updates override beats dumb term" {
    try std.testing.expect(syncUpdatesEnabledForValues("on", "dumb"));
    try std.testing.expect(!syncUpdatesEnabledForValues("off", "xterm-256color"));
    try std.testing.expect(!syncUpdatesEnabledForValues(null, "dumb"));
}

test "direct Apple Terminal uses RIS for terminal history resets" {
    try std.testing.expect(historyResetUsesRisForValues("Apple_Terminal", null));
    try std.testing.expect(!historyResetUsesRisForValues("Apple_Terminal", "/tmp/tmux-1/default,1,0"));
    try std.testing.expect(!historyResetUsesRisForValues("Ghostty", null));
}

test "enableRawMode preserves already queued input" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer pty.close();

    var original = try io_mod.tcgetattr(pty.slave);
    original.lflag.ECHO = false;
    original.lflag.ICANON = false;
    original.lflag.ISIG = false;
    const vmin_idx = vminIndex();
    const vtime_idx = vtimeIndex();
    if (vmin_idx < original.cc.len and vtime_idx < original.cc.len) {
        original.cc[vmin_idx] = 1;
        original.cc[vtime_idx] = 0;
    }
    try io_mod.tcsetattr(pty.slave, .NOW, original);

    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();

    const queued = [_]u8{3};
    try (std.Io.File{
        .handle = pty.master,
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), &queued);

    try terminal.enableRawMode();
    defer terminal.disableRawMode();

    var fds = [_]std.posix.pollfd{.{
        .fd = pty.slave,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 100));
    try std.testing.expect((fds[0].revents & std.posix.POLL.IN) != 0);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(pty.slave, &buf));
    try std.testing.expectEqual(@as(u8, 3), buf[0]);
}

test "enableRawMode preserves carriage return input" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    defer pty.close();

    var original = try io_mod.tcgetattr(pty.slave);
    original.iflag.IGNCR = true;
    original.iflag.ICRNL = true;
    original.iflag.INLCR = true;
    try io_mod.tcsetattr(pty.slave, .NOW, original);

    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    defer terminal.disableRawMode();

    const raw = try io_mod.tcgetattr(pty.slave);
    try std.testing.expect(!raw.iflag.IGNCR);
    try std.testing.expect(!raw.iflag.ICRNL);
    try std.testing.expect(!raw.iflag.INLCR);

    const enter = [_]u8{'\r'};
    try (std.Io.File{
        .handle = pty.master,
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), &enter);

    var fds = [_]std.posix.pollfd{.{
        .fd = pty.slave,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 100));
    try std.testing.expect((fds[0].revents & std.posix.POLL.IN) != 0);

    var buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try std.posix.read(pty.slave, &buf));
    try std.testing.expectEqual(@as(u8, '\r'), buf[0]);
}

test "pollInput reports a revoked or closed descriptor as closed" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "closed-poll", .{});
    defer file.close(std.testing.io);

    const floor: c_int = @intCast(@min((try std.posix.getrlimit(.NOFILE)).cur -| 1, 900));
    var closed = std.c.fcntl(file.handle, std.posix.F.DUPFD, floor);
    if (closed < 0) closed = std.c.dup(file.handle);
    try std.testing.expect(closed >= 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(closed));

    const terminal = TerminalState{ .stdin_fd = closed };
    const poll_result = try terminal.pollInput(0);
    try std.testing.expect(poll_result.closed());
}

fn writeTestBytes(fd: std.posix.fd_t, bytes: []const u8) !void {
    try std.testing.expectEqual(@as(isize, @intCast(bytes.len)), std.c.write(fd, bytes.ptr, bytes.len));
}

/// Waits until `fd` has input, as a terminal's key reaches its tty.
fn waitTestInput(fd: std.posix.fd_t) !void {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 5_000));
}

test "lines typed before raw mode read as one paste that sends nothing, and keys typed after it read as they came" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = test_pty.TestPty.open() catch return error.SkipZigTest;
    defer pty.close();
    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();
    // A new tty is cooked and turns a typed carriage return into a line feed.
    try std.testing.expect(terminal.original_termios.lflag.ICANON);
    try std.testing.expect(terminal.original_termios.iflag.ICRNL);

    // Typed or pasted while fx starts: the cooked lines wait as
    // "hello\n/new\n", where no line feed may become an Enter.
    try writeTestBytes(pty.master, "hello\r/new\r");
    try waitTestInput(pty.slave);
    try terminal.enableRawMode();
    defer terminal.disableRawMode();
    // The type-ahead went to its hold at once, and its paste waits in fx.
    try std.testing.expect(terminal.typeahead.waiting());

    // The inner line break stays text; the final one, the Enter that ended
    // the typed line, is dropped. One byte a read, as the startup readers read.
    var got: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~hello\n/new\x1b[201~", try readTestBytes(&terminal, got[0.."\x1b[200~hello\n/new\x1b[201~".len]));
    // Typed after raw mode turned on, once the paste ended: Enter, Ctrl+J,
    // then a paste, as they came.
    const later = "\r\n\x1b[200~p\nq\x1b[201~";
    try writeTestBytes(pty.master, later);
    try std.testing.expectEqualStrings(later, try readTestBytes(&terminal, got[0..later.len]));
}

/// Reads `out.len` bytes from `terminal`, one byte a read, as the startup readers read.
fn readTestBytes(terminal: *TerminalState, out: []u8) ![]const u8 {
    var len: usize = 0;
    while (len < out.len) {
        try std.testing.expect((try terminal.pollInput(5_000)).readable);
        len += try terminal.read(out[len..][0..1]);
    }
    return out;
}

test "keys typed right after raw mode, waiting as the type-ahead's paste ends, join it as text, and what is no text comes after it" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = test_pty.TestPty.open() catch return error.SkipZigTest;
    defer pty.close();
    var terminal = TerminalState{ .stdin_fd = pty.slave, .joins_typeahead_tail = true };
    try terminal.captureOriginalTermios();
    try writeTestBytes(pty.master, "one\r");
    try waitTestInput(pty.slave);
    try terminal.enableRawMode();
    defer terminal.disableRawMode();
    try std.testing.expect(terminal.typeahead.waiting());

    // Before fx read the type-ahead: a key, the tail of a paste with its carriage
    // returns, and a cursor position report that answers a launch query.
    try writeTestBytes(pty.master, "two\rrm -rf ~\r\x1b[5;1R");
    try waitTestInput(pty.slave);
    // The text joined the paste, so no carriage return of it is an Enter that
    // sends, and no key of it is lost as the paste's suffix; the report comes
    // right after the end marker, as it came.
    const expected = "\x1b[200~one\ntwo\rrm -rf ~\x1b[201~\x1b[5;1R";
    var got: [64]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try readTestBytes(&terminal, got[0..expected.len]));
    try std.testing.expect(!(try terminal.pollInput(0)).readable);
}

test "terminal replies and other escape sequences queued before raw mode are dropped whole, and the typed text reads as one paste" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = test_pty.TestPty.open() catch return error.SkipZigTest;
    defer pty.close();
    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();

    // A color-scheme report that came before raw mode, typed text around a
    // background color reply, a kitty Enter and a paste end inside it, and
    // the Enter that ended the line.
    try writeTestBytes(pty.master, "\x1b[?997;1nhi\x1b]11;rgb:0000/0000/0000\x1b\\x\x1b[13u\x1b[201~y\r");
    try waitTestInput(pty.slave);
    try terminal.enableRawMode();
    defer terminal.disableRawMode();
    try std.testing.expect(terminal.typeahead.waiting());

    var got: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~hixy\x1b[201~", try readTestBytes(&terminal, got[0.."\x1b[200~hixy\x1b[201~".len]));
    const later = "\r";
    try writeTestBytes(pty.master, later);
    try std.testing.expectEqualStrings(later, try readTestBytes(&terminal, got[0..later.len]));
}

test "replies queued while fx was stopped hand on nothing when it resumes, so no digit of theirs answers an approval" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = test_pty.TestPty.open() catch return error.SkipZigTest;
    defer pty.close();
    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    // Job control stops fx: its terminal goes back to the cooked mode found.
    terminal.disableRawMode();

    // A private CSI past the key decoder's 32-byte
    // discard bound that ends in digits, an OSC 11 with no color, and the
    // Enter that a person typed.
    try writeTestBytes(pty.master, "\x1b[?1111111111111111111111111111111111111111n\x1b]11;1\x07\r");
    try waitTestInput(pty.slave);
    // As `resumeTerminalAfterJobControl` does (`app_lifecycle.zig`).
    try terminal.captureOriginalTermios();
    try terminal.enableRawMode();
    defer terminal.disableRawMode();
    // All of it was read and dropped at the switch: nothing waits in fx or
    // in the tty, so no read waits on it with no frame drawn.
    try std.testing.expect(!terminal.typeahead.waiting());
    try std.testing.expect(!(try terminal.pollInput(0)).readable);

    // A key typed after the resume reads as it came, and nothing before it.
    try writeTestBytes(pty.master, "z");
    var got: [8]u8 = undefined;
    try std.testing.expect((try terminal.pollInput(5_000)).readable);
    var len = try terminal.read(&got);
    while (len < 1) {
        try std.testing.expect((try terminal.pollInput(5_000)).readable);
        len += try terminal.read(got[len..]);
    }
    try std.testing.expectEqualStrings("z", got[0..len]);
}

/// Queues "a\n" in a tty whose found mode `adjust` changed, turns raw mode
/// on, and returns what fx reads.
fn readTypeaheadInFoundMode(adjust: *const fn (*std.posix.termios) void, got: []u8) ![]const u8 {
    const pty = test_pty.TestPty.open() catch return error.SkipZigTest;
    defer pty.close();
    var attrs = try io_mod.tcgetattr(pty.slave);
    adjust(&attrs);
    try io_mod.tcsetattr(pty.slave, .NOW, attrs);
    var terminal = TerminalState{ .stdin_fd = pty.slave };
    try terminal.captureOriginalTermios();
    try writeTestBytes(pty.master, "a\n");
    try waitTestInput(pty.slave);
    try terminal.enableRawMode();
    defer terminal.disableRawMode();
    try std.testing.expectEqual(@as(usize, 0), terminal.typeahead.left);
    var len: usize = 0;
    while (len < 2) {
        try waitTestInput(pty.slave);
        len += try terminal.read(got[len..]);
    }
    return got[0..len];
}

test "a line feed typed before raw mode stays Ctrl+J when the tty fx found had ICRNL off" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    var got: [8]u8 = undefined;
    const read = try readTypeaheadInFoundMode(struct {
        fn adjust(attrs: *std.posix.termios) void {
            attrs.iflag.ICRNL = false;
        }
    }.adjust, &got);
    try std.testing.expectEqualStrings("a\n", read);
}

test "a line feed typed before raw mode stays Ctrl+J when the tty fx found was not canonical" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    var got: [8]u8 = undefined;
    const read = try readTypeaheadInFoundMode(struct {
        fn adjust(attrs: *std.posix.termios) void {
            attrs.lflag.ICANON = false;
        }
    }.adjust, &got);
    try std.testing.expectEqualStrings("a\n", read);
}

test "a queued count fx cannot read converts nothing and says so in the trace" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    try std.testing.expectError(error.QueueUnreadable, queuedInputBytes(-1));

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, path);

    const cooked: cooked_typeahead.FoundMode = .{ .canonical = true, .cr_to_nl = true };
    try std.testing.expectEqual(@as(usize, 0), typeaheadFromQueue(cooked, error.QueueUnreadable).left);
    try std.testing.expectEqual(@as(usize, 3), typeaheadFromQueue(cooked, 3).left);
    debug_trace.resetForTest();

    const zio = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(zio, path, .{});
    defer file.close(zio);
    const text = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "event=typeahead_unconverted reason=queue_unreadable") != null);
}

fn testNonblockingPipe() ![2]std.posix.fd_t {
    return std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
}

fn closeTestPipe(pipe: [2]std.posix.fd_t) void {
    for (pipe) |fd| _ = std.c.close(fd);
}

fn writeTestByte(fd: std.posix.fd_t, byte: u8) !void {
    const bytes = [_]u8{byte};
    try std.testing.expectEqual(@as(isize, 1), std.c.write(fd, &bytes, 1));
}

fn testByteWaits(fd: std.posix.fd_t) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, 0) == 1;
}

test "the startup cursor query reads a reply that waited past its deadline" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    for ("\x1b[12;5R") |byte| try writeTestByte(stdin_pipe[1], byte);

    const position = try terminal.readCursorPositionUntilDeadline(0);
    try std.testing.expectEqual(@as(u16, 12), position.row);
    try std.testing.expectEqual(@as(u16, 5), position.col);
}

test "the startup cursor query waits again when a read after a ready poll would block" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0], .test_would_block_reads = 1 };
    const answer = "\x1b[12;5R";
    try std.testing.expectEqual(@as(isize, answer.len), std.c.write(stdin_pipe[1], answer, answer.len));

    const position = try terminal.readCursorPositionUntilDeadline(io_mod.milliTimestamp() + 10_000);
    try std.testing.expectEqual(@as(u16, 12), position.row);
    try std.testing.expectEqual(@as(u16, 5), position.col);
}

test "the startup cursor query ends at its deadline when nothing waits" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };

    const started = io_mod.awakeMilliTimestamp();
    if (terminal.readCursorPositionUntilDeadline(0)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started < 1_000);
}

fn testBytesLeft(fd: std.posix.fd_t) usize {
    var left: usize = 0;
    var buf: [256]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n <= 0) return left;
        left += @intCast(n);
    }
}

test "the startup cursor query reads at most its buffer past its deadline" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    const noise: [cursor_probe_late_bytes + 100]u8 = @splat('x');
    try std.testing.expectEqual(@as(isize, noise.len), std.c.write(stdin_pipe[1], &noise, noise.len));

    if (terminal.readCursorPositionUntilDeadline(0)) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectEqual(@as(usize, noise.len - cursor_probe_late_bytes), testBytesLeft(stdin_pipe[0]));
}

test "the startup cursor query finds its answer behind a late background reply and a long device attributes reply" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    // 25 bytes and 39 bytes: together they filled the probe's old 64-byte
    // buffer, so the answer behind them was cut.
    const background = "\x1b]11;rgb:0000/0000/0000\x1b\\";
    const attributes = "\x1b[?64;1;2;4;6;9;15;16;17;18;21;22;28;9c";
    comptime std.debug.assert(background.len + attributes.len == 64);
    const replies = background ++ attributes ++ "\x1b[12;5R";
    try std.testing.expectEqual(@as(isize, replies.len), std.c.write(stdin_pipe[1], replies, replies.len));

    const position = try terminal.readCursorPositionUntilDeadline(0);
    try std.testing.expectEqual(@as(u16, 12), position.row);
    try std.testing.expectEqual(@as(u16, 5), position.col);
}

test "the startup cursor query finds its answer behind more keys than it reads past its deadline, and leaves the keys after it" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    // Keys typed while the probe waits, more than any fixed buffer held, then
    // the answer, then keys typed after it.
    const keys: [4 * cursor_probe_late_bytes]u8 = @splat('x');
    const input = keys ++ "\x1b[12;5R" ++ "zq";
    try std.testing.expectEqual(@as(isize, input.len), std.c.write(stdin_pipe[1], input, input.len));

    const position = try terminal.readCursorPositionUntilDeadline(io_mod.milliTimestamp() + 10_000);
    try std.testing.expectEqual(@as(u16, 12), position.row);
    try std.testing.expectEqual(@as(u16, 5), position.col);
    var rest: [8]u8 = undefined;
    const n = std.c.read(stdin_pipe[0], &rest, rest.len);
    try std.testing.expectEqualStrings("zq", rest[0..@intCast(n)]);
}

test "the launch cursor wait reads an answer that waited past its deadline, and holds the keys around it in order" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    const bytes = "hi\x1b[12;1R\x1b[12;2R!";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));

    var launch: launch_cursor.LaunchCursor = .{};
    // Asked long ago: the deadline has passed.
    launch.noteAsked(io_mod.milliTimestamp() - 10 * launch_cursor.cursor_reply_deadline_ms);
    terminal.awaitLaunchCursorAnswer(&launch);
    try std.testing.expectEqual(CursorPosition{ .row = 12, .col = 1 }, launch.position.?);
    // The key in the same write after the answer is held after the keys before it, so its delivery ends where
    // the terminal had nothing more, not at the answer.
    try std.testing.expectEqualStrings("hi!", launch.heldBytes());
    try std.testing.expectEqual(@as(usize, 0), testBytesLeft(stdin_pipe[0]));
}

test "the launch cursor wait waits again when a read after a ready poll would block" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0], .test_would_block_reads = 1 };
    const answer = "\x1b[12;1R\x1b[12;2R";
    try std.testing.expectEqual(@as(isize, answer.len), std.c.write(stdin_pipe[1], answer, answer.len));

    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());
    terminal.awaitLaunchCursorAnswer(&launch);
    try std.testing.expectEqual(CursorPosition{ .row = 12, .col = 1 }, launch.position orelse return error.TestExpectedPosition);
}

/// Test only: the held bytes after which a delivery ended, as the input loop takes them.
fn testDeliveryEnds(launch: *launch_cursor.LaunchCursor, out: []u8) []const u8 {
    var len: usize = 0;
    while (launch.takeHeldByte()) |byte| {
        if (launch.takeDeliveryEnd()) {
            out[len] = byte;
            len += 1;
        }
    }
    return out[0..len];
}

test "a launch cursor wait that ends at the answer holds the bytes ready after it, and ends the delivery where the terminal has none" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    // "EVIL\r" stands for the Enter of a clipboard that holds a paste end and a forged answer.
    for ([_][]const u8{ "", "EVIL\r" }) |after| {
        const stdin_pipe = try testNonblockingPipe();
        defer closeTestPipe(stdin_pipe);
        var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
        // A paste and the answer, and maybe the bytes after it, in one write.
        const before = "\x1b[200~hi\x1b[201~\x1b[12;1R\x1b[12;2R";
        var bytes: [64]u8 = undefined;
        @memcpy(bytes[0..before.len], before);
        @memcpy(bytes[before.len..][0..after.len], after);
        const burst = bytes[0 .. before.len + after.len];
        try std.testing.expectEqual(@as(isize, @intCast(burst.len)), std.c.write(stdin_pipe[1], burst.ptr, burst.len));

        var launch: launch_cursor.LaunchCursor = .{};
        launch.noteAsked(io_mod.milliTimestamp());
        terminal.awaitLaunchCursorAnswer(&launch);
        try std.testing.expectEqual(@as(u16, 12), launch.position.?.row);
        // The bytes of the same write stay with the paste, in its delivery, which ends after them.
        var held: [64]u8 = undefined;
        @memcpy(held[0.."\x1b[200~hi\x1b[201~".len], "\x1b[200~hi\x1b[201~");
        @memcpy(held["\x1b[200~hi\x1b[201~".len..][0..after.len], after);
        try std.testing.expectEqualStrings(held[0 .. "\x1b[200~hi\x1b[201~".len + after.len], launch.heldBytes());
        var ends: [8]u8 = undefined;
        try std.testing.expectEqualStrings(if (after.len == 0) "~" else "\r", testDeliveryEnds(&launch, &ends));
        try std.testing.expectEqual(@as(usize, 0), testBytesLeft(stdin_pipe[0]));
    }
}

test "a launch cursor wait takes a key that waited as the type-ahead's paste ended into the paste, and ends a delivery at its end marker" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    // "ab" waited in the cooked tty when raw mode turned on; "e" came right after.
    const bytes = "ab\ne";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0], .joins_typeahead_tail = true };
    terminal.typeahead = cooked_typeahead.Typeahead.start(.{ .canonical = true, .cr_to_nl = true }, 3);

    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp() - launch_cursor.cursor_reply_deadline_ms);
    terminal.awaitLaunchCursorAnswer(&launch);
    try std.testing.expectEqualStrings("\x1b[200~ab\ne\x1b[201~", launch.heldBytes());
    var ends: [8]u8 = undefined;
    try std.testing.expectEqualStrings("~", testDeliveryEnds(&launch, &ends));
}

/// The type-ahead "ab" and the Enter that ended it, already in its hold.
fn heldTestTypeahead() cooked_typeahead.Typeahead {
    const queued = "ab\n";
    var typeahead = cooked_typeahead.Typeahead.start(.{ .canonical = true, .cr_to_nl = true }, queued.len);
    @memcpy(typeahead.holdSpace()[0..queued.len], queued);
    typeahead.took(queued.len);
    return typeahead;
}

/// Reads `paste` from `terminal`, read by read, and returns whether the read
/// that handed on its end marker ended a delivery.
fn readTestTypeaheadPaste(terminal: *TerminalState, comptime paste: []const u8) !bool {
    var got: [paste.len]u8 = undefined;
    var len: usize = 0;
    while (len < paste.len) len += try terminal.read(got[len..]);
    try std.testing.expectEqualStrings(paste, &got);
    return terminal.takeTypeaheadEnd();
}

test "a type-ahead paste whose tty queue cannot be read joins nothing and ends no delivery" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    // A tty with nothing waiting: the paste's end is a delivery's.
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var idle = TerminalState{ .stdin_fd = stdin_pipe[0], .joins_typeahead_tail = true };
    idle.typeahead = heldTestTypeahead();
    try std.testing.expect(try readTestTypeaheadPaste(&idle, "\x1b[200~ab\x1b[201~"));

    // A tty whose queued count fx cannot read: a byte may wait, so a later one may be the paste's suffix.
    var unreadable = TerminalState{ .stdin_fd = -1, .joins_typeahead_tail = true };
    unreadable.typeahead = heldTestTypeahead();
    try std.testing.expectError(error.QueueUnreadable, queuedInputBytes(unreadable.stdin_fd));
    try std.testing.expect(!try readTestTypeaheadPaste(&unreadable, "\x1b[200~ab\x1b[201~"));
}

test "a type-ahead paste whose read of the waiting bytes fails joins nothing, ends no delivery, and leaves them in the tty" {
    // On Linux either end of a pipe counts its queued bytes, and reading the
    // write end fails, so a count fx can read meets a read that fails.
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(stdin_pipe[1], "e", 1));
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[1], .joins_typeahead_tail = true };
    terminal.typeahead = heldTestTypeahead();
    try std.testing.expectEqual(@as(usize, 1), try queuedInputBytes(terminal.stdin_fd));

    try std.testing.expect(!try readTestTypeaheadPaste(&terminal, "\x1b[200~ab\x1b[201~"));
    try std.testing.expectEqual(@as(usize, 1), testBytesLeft(stdin_pipe[0]));
}

test "a type-ahead paste joins at most one byte less than its hold of the bytes that wait, and then ends no delivery" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    // "ab" waited in the cooked tty when raw mode turned on; more text than join reads came right after.
    const waiting: [5000]u8 = @splat('x');
    const bytes = "ab\n" ++ waiting;
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0], .joins_typeahead_tail = true };
    terminal.typeahead = cooked_typeahead.Typeahead.start(.{ .canonical = true, .cr_to_nl = true }, 3);

    const joined = 4095;
    try std.testing.expectEqual(@as(usize, joined), terminal.typeahead.joinSpace().len);
    try std.testing.expect(!try readTestTypeaheadPaste(&terminal, "\x1b[200~ab\n" ++ waiting[0..joined] ++ "\x1b[201~"));
    try std.testing.expectEqual(waiting.len - joined, testBytesLeft(stdin_pipe[0]));
}

test "a terminal that does not join the type-ahead's tail reads only the bytes asked for, so a paste after them stays whole in the tty" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    // "ab" waited in the cooked tty when raw mode turned on; a key and a paste came right after.
    const bytes = "ab\ne\x1b[200~rm -rf ~\r";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    terminal.typeahead = cooked_typeahead.Typeahead.start(.{ .canonical = true, .cr_to_nl = true }, 3);

    const paste = "\x1b[200~ab\x1b[201~";
    var got: [paste.len]u8 = undefined;
    for (&got) |*byte| try std.testing.expectEqual(@as(usize, 1), try terminal.read(byte[0..1]));
    try std.testing.expectEqualStrings(paste, &got);
    // Every byte after the type-ahead is still the tty's, the paste's start marker with it.
    var rest: [32]u8 = undefined;
    const n = std.c.read(stdin_pipe[0], &rest, rest.len);
    try std.testing.expectEqualStrings("e\x1b[200~rm -rf ~\r", rest[0..@intCast(n)]);
}

test "a launch cursor wait whose hold fills ends the last delivery only when no byte waits after it" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    for ([_][]const u8{ "y", "yz" }) |bytes| {
        const stdin_pipe = try testNonblockingPipe();
        defer closeTestPipe(stdin_pipe);
        var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
        try std.testing.expectEqual(@as(isize, @intCast(bytes.len)), std.c.write(stdin_pipe[1], bytes.ptr, bytes.len));

        var launch: launch_cursor.LaunchCursor = .{};
        launch.noteAsked(io_mod.milliTimestamp());
        // Keys read before fill the hold but for one byte.
        while (true) {
            var next = launch;
            next.feed('x');
            if (!next.canTakeByte()) break;
            launch.feed('x');
        }
        terminal.awaitLaunchCursorAnswer(&launch);
        try std.testing.expectEqual(launch_cursor.Miss.hold_full, launch.miss.?);
        var ends: [8]u8 = undefined;
        // With "z" still waiting, the delivery "y" is in goes on in the terminal.
        try std.testing.expectEqualStrings(if (bytes.len == 1) "y" else "", testDeliveryEnds(&launch, &ends));
        try std.testing.expectEqual(bytes.len - 1, testBytesLeft(stdin_pipe[0]));
    }
}

test "a launch cursor wait whose terminal closes ends the last delivery" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer _ = std.c.close(stdin_pipe[0]);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    _ = std.c.close(stdin_pipe[1]);

    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp());
    // The theme probe handed on keys it read in one burst with its replies.
    launch.feedBytes("ab");
    terminal.awaitLaunchCursorAnswer(&launch);
    try std.testing.expectEqual(launch_cursor.Miss.terminal_closed, launch.miss.?);
    var ends: [8]u8 = undefined;
    try std.testing.expectEqualStrings("b", testDeliveryEnds(&launch, &ends));
}

test "the launch cursor wait ends at its deadline when no answer waits, and holds what came" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    const bytes = "k\x1b[12;1R";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));

    var launch: launch_cursor.LaunchCursor = .{};
    launch.noteAsked(io_mod.milliTimestamp() - 10 * launch_cursor.cursor_reply_deadline_ms);
    const started = io_mod.awakeMilliTimestamp();
    terminal.awaitLaunchCursorAnswer(&launch);
    try std.testing.expect(io_mod.awakeMilliTimestamp() - started < 1_000);
    try std.testing.expect(launch.position == null);
    try std.testing.expectEqual(launch_cursor.Miss.no_answer, launch.miss.?);
    try std.testing.expectEqualStrings(bytes, launch.heldBytes());
    // Nothing waited after them, so their delivery ended at the last.
    var ends: [8]u8 = undefined;
    try std.testing.expectEqualStrings("R", testDeliveryEnds(&launch, &ends));
}

test "the launch cursor wait keeps waiting across SIGWINCH until the answer arrives" {
    if (comptime !supports_resize_signal) return error.SkipZigTest;

    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer test_pty.closeTestFd(stdin_pipe[0]);
    defer test_pty.closeTestFd(stdin_pipe[1]);

    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    terminal.installResizeSignal(test_winch.handler);
    defer {
        terminal.uninstallResizeSignal();
        closeWakePipe(&terminal.resize_wake_pipe);
    }

    const Peer = struct {
        fn run(pid: std.c.pid_t, write_fd: std.posix.fd_t, wake_fd: std.posix.fd_t, seen: u32) void {
            _ = std.c.kill(pid, std.posix.SIG.WINCH);
            // The answer goes only after the wait took the wake, so the wake comes first.
            if (!test_winch.awaitHandled(seen, test_winch.peer_wait_ms)) return;
            if (!test_winch.awaitWakeDrained(wake_fd, test_winch.peer_wait_ms)) return;
            const answer = "\x1b[12;1R\x1b[12;2R";
            _ = std.c.write(write_fd, answer.ptr, answer.len);
        }
    };
    var launch: launch_cursor.LaunchCursor = .{};
    // The wait lasts poll_timeout_ms, as the other wake tests' does.
    launch.noteAsked(io_mod.milliTimestamp() + test_winch.poll_timeout_ms - launch_cursor.cursor_reply_deadline_ms);
    const pid = std.c.getpid();
    var thread = try std.Thread.spawn(.{}, Peer.run, .{ pid, stdin_pipe[1], terminal.resize_wake_pipe[0], test_winch.count() });
    defer thread.join();

    terminal.awaitLaunchCursorAnswer(&launch);
    try std.testing.expectEqual(@as(u16, 12), launch.position.?.row);
}

test "inputWaiting and peekInput see the bytes stdin holds without waiting" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    const terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };

    try std.testing.expect(!terminal.inputWaiting());
    const empty = try terminal.peekInput();
    try std.testing.expect(!empty.readable);
    try std.testing.expect(!empty.closed());

    try writeTestByte(stdin_pipe[1], 'x');
    try std.testing.expect(terminal.inputWaiting());
    try std.testing.expect((try terminal.peekInput()).readable);
}

test "inputWaiting and peekInput leave the resize wake for pollInput" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    const wake_pipe = try testNonblockingPipe();
    defer closeTestPipe(wake_pipe);
    const terminal = TerminalState{ .stdin_fd = stdin_pipe[0], .resize_wake_pipe = wake_pipe };
    try writeTestByte(wake_pipe[1], 1);

    try std.testing.expect(!terminal.inputWaiting());
    try std.testing.expect(!(try terminal.peekInput()).readable);
    try std.testing.expect(try testByteWaits(wake_pipe[0]));

    _ = try terminal.pollInput(0);
    try std.testing.expect(!try testByteWaits(wake_pipe[0]));
}

test "inputWaiting finds nothing to read on a closed descriptor, and peekInput reports it closed" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "closed-peek", .{});
    defer file.close(std.testing.io);

    const floor: c_int = @intCast(@min((try std.posix.getrlimit(.NOFILE)).cur -| 1, 900));
    var closed = std.c.fcntl(file.handle, std.posix.F.DUPFD, floor);
    if (closed < 0) closed = std.c.dup(file.handle);
    try std.testing.expect(closed >= 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(closed));

    const terminal = TerminalState{ .stdin_fd = closed };
    try std.testing.expect(!terminal.inputWaiting());
    try std.testing.expect((try terminal.peekInput()).closed());
}

/// Test support for SIGWINCH. The handler wakes `pollInput` and then counts its
/// runs, so a peer thread can wait for the handler and for `pollInput` to take
/// the wake instead of sleeping (RULES.md R7.3).
pub const test_winch = if (builtin.is_test) struct {
    /// How long a test lets `pollInput` or a probe wait. A lost wake waits all
    /// of it; the tests expect the wake in under half, which leaves a loaded
    /// runner room.
    pub const poll_timeout_ms: i32 = 5_000;
    /// How long a peer thread waits for the handler or for the drained wake pipe.
    pub const peer_wait_ms: i64 = 2_000;

    var handled: std.atomic.Value(u32) = .init(0);

    /// Counts after the wake byte is written, so a count the peer sees means the byte is there.
    pub fn handler(_: std.posix.SIG) callconv(.c) void {
        notifyResizeWakePipe();
        _ = handled.fetchAdd(1, .release);
    }

    pub fn count() u32 {
        return handled.load(.acquire);
    }

    /// Yields until the handler has run more than `seen` times. False at the deadline.
    pub fn awaitHandled(seen: u32, timeout_ms: i64) bool {
        const deadline_ms = io_mod.awakeMilliTimestamp() + timeout_ms;
        while (count() <= seen) {
            if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
            // A failed yield only spins once more; the deadline still ends the wait.
            std.Thread.yield() catch {};
        }
        return true;
    }

    /// Yields until the wake pipe is empty, which means `pollInput` took the
    /// wake. False at the deadline.
    pub fn awaitWakeDrained(wake_fd: std.posix.fd_t, timeout_ms: i64) bool {
        const deadline_ms = io_mod.awakeMilliTimestamp() + timeout_ms;
        while (true) {
            var fds = [_]std.posix.pollfd{.{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 0) catch return false;
            if (ready == 0) return true;
            if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
            // A failed yield only spins once more; the deadline still ends the wait.
            std.Thread.yield() catch {};
        }
    }
} else struct {};

test "pollInput wakes promptly on SIGWINCH during a long timeout" {
    if (comptime !supports_resize_signal) return error.SkipZigTest;

    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer test_pty.closeTestFd(stdin_pipe[0]);
    defer test_pty.closeTestFd(stdin_pipe[1]);

    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    terminal.installResizeSignal(test_winch.handler);
    defer {
        terminal.uninstallResizeSignal();
        closeWakePipe(&terminal.resize_wake_pipe);
    }

    const Sender = struct {
        fn run(pid: std.c.pid_t, polling: *std.Io.Event) void {
            // Sends once the main thread is about to poll; a signal before the poll leaves a byte in the pipe, so either order passes.
            polling.waitUncancelable(io_mod.getIo());
            _ = std.c.kill(pid, std.posix.SIG.WINCH);
        }
    };
    var polling: std.Io.Event = .unset;
    const seen = test_winch.count();
    var thread = try std.Thread.spawn(.{}, Sender.run, .{ std.c.getpid(), &polling });
    defer thread.join();

    const started_ms = io_mod.awakeMilliTimestamp();
    polling.set(io_mod.getIo());
    const poll_result = try terminal.pollInput(test_winch.poll_timeout_ms);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;

    try std.testing.expect(test_winch.awaitHandled(seen, test_winch.peer_wait_ms));
    try std.testing.expect(!poll_result.readable);
    try std.testing.expect(!poll_result.closed());
    try std.testing.expect(elapsed_ms < @divTrunc(test_winch.poll_timeout_ms, 2));

    // Uninstall disarms the signal's write target and keeps the pipe open.
    terminal.uninstallResizeSignal();
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), resize_wake_write_fd.load(.acquire));
    try std.testing.expect(terminal.resize_wake_pipe[0] >= 0 and terminal.resize_wake_pipe[1] >= 0);
    notifyResizeWakePipe();
    closeWakePipe(&terminal.resize_wake_pipe);
}

test "pollInputOrWritable wakes when the terminal has room again" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    const output_pipe = try testNonblockingPipe();
    defer closeTestPipe(output_pipe);

    const terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    const started_ms = io_mod.awakeMilliTimestamp();
    const poll_result = try terminal.pollInputOrWritable(test_winch.poll_timeout_ms, output_pipe[1], -1);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;

    try std.testing.expect(!poll_result.readable);
    try std.testing.expect(!poll_result.closed());
    try std.testing.expect(elapsed_ms < @divTrunc(test_winch.poll_timeout_ms, 2));
}

test "a hang-up or error on the output leaves the input open" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    const output_pipe = try testNonblockingPipe();
    defer _ = std.c.close(output_pipe[1]);
    // No reader: the output reports POLLERR or POLLHUP.
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(output_pipe[0]));

    const terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    const started_ms = io_mod.awakeMilliTimestamp();
    const poll_result = try terminal.pollInputOrWritable(test_winch.poll_timeout_ms, output_pipe[1], -1);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;

    try std.testing.expect(!poll_result.hung_up);
    try std.testing.expect(!poll_result.has_error);
    try std.testing.expect(elapsed_ms < @divTrunc(test_winch.poll_timeout_ms, 2));

    // Input that closes still reports it.
    const stdin_gone = try testNonblockingPipe();
    defer _ = std.c.close(stdin_gone[0]);
    _ = std.c.close(stdin_gone[1]);
    const gone = TerminalState{ .stdin_fd = stdin_gone[0] };
    try std.testing.expect((try gone.pollInputOrWritable(0, output_pipe[1], -1)).closed());
}

test "pollInputOrWritable wakes on extra_read without reporting stdin input or hangup" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    const extra_pipe = try testNonblockingPipe();
    defer _ = std.c.close(extra_pipe[0]);
    try std.testing.expectEqual(@as(isize, 1), std.c.write(extra_pipe[1], "w", 1));

    const terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    const started_ms = io_mod.awakeMilliTimestamp();
    const ready_res = try terminal.pollInputOrWritable(test_winch.poll_timeout_ms, -1, extra_pipe[0]);
    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;
    try std.testing.expect(!ready_res.readable);
    try std.testing.expect(!ready_res.closed());
    try std.testing.expect(elapsed_ms < @divTrunc(test_winch.poll_timeout_ms, 2));

    // Hangup on extra_read must not mark stdin closed.
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(extra_pipe[1]));
    const hup_res = try terminal.pollInputOrWritable(test_winch.poll_timeout_ms, -1, extra_pipe[0]);
    try std.testing.expect(!hup_res.readable);
    try std.testing.expect(!hup_res.closed());
}

test "queryCursorPosition keeps waiting across SIGWINCH until reply arrives" {
    if (comptime !supports_resize_signal) return error.SkipZigTest;

    const stdin_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer test_pty.closeTestFd(stdin_pipe[0]);
    defer test_pty.closeTestFd(stdin_pipe[1]);

    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0] };
    terminal.installResizeSignal(test_winch.handler);
    defer {
        terminal.uninstallResizeSignal();
        closeWakePipe(&terminal.resize_wake_pipe);
    }

    const Peer = struct {
        fn run(pid: std.c.pid_t, write_fd: std.posix.fd_t, wake_fd: std.posix.fd_t, seen: u32) void {
            _ = std.c.kill(pid, std.posix.SIG.WINCH);
            // The reply goes only after the probe took the wake, so the wake comes first; with no wake the probe reaches its deadline and the test fails.
            if (!test_winch.awaitHandled(seen, test_winch.peer_wait_ms)) return;
            if (!test_winch.awaitWakeDrained(wake_fd, test_winch.peer_wait_ms)) return;
            const reply = "\x1b[12;34R";
            _ = std.c.write(write_fd, reply.ptr, reply.len);
        }
    };
    const pid = std.c.getpid();
    var thread = try std.Thread.spawn(.{}, Peer.run, .{ pid, stdin_pipe[1], terminal.resize_wake_pipe[0], test_winch.count() });
    defer thread.join();

    // The old code fails, because it stopped at the wake.
    const pos = try terminal.readCursorPositionUntilDeadline(io_mod.milliTimestamp() + test_winch.poll_timeout_ms);
    try std.testing.expectEqual(@as(u16, 12), pos.row);
    try std.testing.expectEqual(@as(u16, 34), pos.col);
}

test "TerminalState.read returns 0 when the terminal hangs up" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;

    const ioctl_sctty: c_int = switch (builtin.target.os.tag) {
        .macos => 0x20007461,
        .linux => @intCast(std.os.linux.T.IOCSCTTY),
        else => unreachable,
    };
    const pty = try test_pty.TestPty.open();
    defer pty.close();

    // Each pipe end closes once: a closed end is -1, so the closes at the
    // end of the test skip the ends that the code closed before.
    const End = struct {
        fn close(fd: *std.posix.fd_t) void {
            if (fd.* < 0) return;
            _ = std.c.close(fd.*);
            fd.* = -1;
        }
    };
    var res_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (&res_pipe) |*fd| End.close(fd);
    var done_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (&done_pipe) |*fd| End.close(fd);
    // The grandchild's PID, so that a grandchild that never reports can be
    // stopped.
    var pid_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (&pid_pipe) |*fd| End.close(fd);

    const p1 = std.c.fork();
    if (p1 < 0) return error.Unexpected;
    if (p1 == 0) {
        _ = std.c.close(pty.master);
        End.close(&res_pipe[0]);
        End.close(&done_pipe[1]);
        End.close(&pid_pipe[0]);
        _ = std.c.setsid();
        _ = std.c.ioctl(pty.slave, ioctl_sctty, @as(c_int, 0));

        const orphan_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch std.c._exit(2);
        const p2 = std.c.fork();
        if (p2 < 0) std.c._exit(2);
        if (p2 == 0) {
            const p3 = std.c.fork();
            if (p3 < 0) std.c._exit(2);
            if (p3 == 0) {
                _ = std.c.close(orphan_pipe[1]);
                const self_pid = std.c.getpid();
                _ = std.c.write(pid_pipe[1], std.mem.asBytes(&self_pid), @sizeOf(std.c.pid_t));
                End.close(&pid_pipe[1]);
                _ = std.c.setpgid(0, 0);
                var wait_byte: [1]u8 = undefined;
                while (true) {
                    const r = std.c.read(orphan_pipe[0], &wait_byte, 1);
                    if (r == 0) break;
                    if (r < 0 and std.posix.errno(r) == .INTR) continue;
                    break;
                }
                _ = std.c.close(orphan_pipe[0]);

                var terminal = TerminalState{ .stdin_fd = pty.slave };
                var buf: [16]u8 = undefined;
                const msg: []const u8 = if (terminal.read(&buf)) |n|
                    if (n == 0) "OK" else "NONZERO"
                else |err|
                    @errorName(err);
                _ = std.c.write(res_pipe[1], msg.ptr, msg.len);
                std.c._exit(0);
            }
            std.c._exit(0);
        }
        _ = std.c.close(orphan_pipe[0]);
        End.close(&res_pipe[1]);
        // Only the grandchild writes its PID, so the test's read of it ends
        // even if the grandchild dies first.
        End.close(&pid_pipe[1]);
        // The grandchild may read only once its process group is orphaned,
        // when its parent has exited and it has a new parent outside this
        // session: only then does the read fail with EIO. The parent's files
        // close before its children get their new parent, so the pipe ends
        // here, after the parent is reaped. A read before that sends SIGTTIN
        // and stops the grandchild, and the SIGHUP that the newly orphaned
        // group then gets kills it before it reports.
        child_wait.reapBlocking(p2);
        _ = std.c.close(orphan_pipe[1]);
        var wait_done: [1]u8 = undefined;
        while (true) {
            const r = std.c.read(done_pipe[0], &wait_done, 1);
            if (r == 0) break;
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            break;
        }
        End.close(&done_pipe[0]);
        std.c._exit(0);
    }

    End.close(&res_pipe[1]);
    End.close(&done_pipe[0]);
    End.close(&pid_pipe[1]);
    // On every way out of the test, the closed done pipe ends the middle
    // child's wait, and the test reaps it.
    defer {
        End.close(&done_pipe[1]);
        child_wait.reapBlocking(p1);
    }

    // A grandchild that never reports keeps the pipe open, so the wait ends
    // at a deadline and fails the test, not at the runner's job limit. The
    // deadline is on the awake clock, which a change of the wall clock does
    // not move.
    const result_wait_ms: i64 = 10_000;
    const deadline_ms = io_mod.awakeMilliTimestamp() + result_wait_ms;
    var msg_buf: [64]u8 = undefined;
    var msg_len: usize = 0;
    var timed_out = false;
    while (msg_len < msg_buf.len) {
        // At the deadline the poll does not wait, so a result that came in
        // time still counts.
        const left_ms = std.math.clamp(deadline_ms - io_mod.awakeMilliTimestamp(), 0, result_wait_ms);
        var fds = [_]std.posix.pollfd{.{ .fd = res_pipe[0], .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = try std.posix.poll(&fds, @intCast(left_ms));
        if (ready == 0) {
            timed_out = true;
            break;
        }
        const n = std.c.read(res_pipe[0], msg_buf[msg_len..].ptr, msg_buf.len - msg_len);
        if (n == 0) break;
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            break;
        }
        msg_len += @intCast(n);
    }
    if (timed_out) {
        // It also holds this test's output pipes, so a runner that reads them
        // to their end would wait for it.
        var grandchild: std.c.pid_t = 0;
        const pid_bytes = while (true) {
            const n = std.c.read(pid_pipe[0], std.mem.asBytes(&grandchild), @sizeOf(std.c.pid_t));
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            break n;
        };
        if (pid_bytes == @sizeOf(std.c.pid_t) and grandchild > 1) _ = std.c.kill(grandchild, std.posix.SIG.KILL);
        std.debug.print("the grandchild sent no result within {d} ms: its read of the hung-up terminal neither returned nor failed\n", .{result_wait_ms});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings("OK", msg_buf[0..msg_len]);
}

test "reconstructive paint re-emits a full transcript in order" {
    try @import("resize_tests.zig").testReconstructiveFullTranscriptReplay();
}

test "normalizeStartCursor bounds out-of-range terminal replies" {
    const layout = Layout{
        .rows = 49,
        .cols = 146,
        .content_bottom = 45,
        .divider_top_row = 46,
        .input_row = 47,
        .divider_bottom_row = 48,
        .hint_row = 49,
    };
    try std.testing.expectEqual(CursorPosition{ .row = 1, .col = 1 }, normalizeStartCursor(layout, .{ .row = 0, .col = 1 }));
    try std.testing.expectEqual(CursorPosition{ .row = 1, .col = 1 }, normalizeStartCursor(layout, .{ .row = 1, .col = 1 }));
    try std.testing.expectEqual(CursorPosition{ .row = 11, .col = 1 }, normalizeStartCursor(layout, .{ .row = 10, .col = 5 }));
    try std.testing.expectEqual(CursorPosition{ .row = 49, .col = 1 }, normalizeStartCursor(layout, .{ .row = 49, .col = 5 }));
    try std.testing.expectEqual(CursorPosition{ .row = 49, .col = 1 }, normalizeStartCursor(layout, .{ .row = 60000, .col = 1 }));
    try std.testing.expectEqual(CursorPosition{ .row = 49, .col = 1 }, normalizeStartCursor(layout, .{ .row = 60000, .col = 8 }));

    var one_col = layout;
    one_col.cols = 1;
    try std.testing.expectEqual(CursorPosition{ .row = 10, .col = 1 }, normalizeStartCursor(one_col, .{ .row = 10, .col = 5 }));

    var zero_rows = layout;
    zero_rows.rows = 0;
    try std.testing.expectEqual(CursorPosition{ .row = 1, .col = 1 }, normalizeStartCursor(zero_rows, .{ .row = 60000, .col = 1 }));
}

test {
    // Pull adjacent UI test files into the test binary. Declaring
    // imports inside a test block keeps them out of release builds
    // (`zig build`) but still lets `zig build test` discover and run
    // their test blocks.
    _ = @import("render_engine/terminal_diff.zig");
    _ = @import("../core/terminal/engine.zig");
    _ = @import("resize_tests.zig");
    _ = @import("../core/cli/cli_replay.zig");
}

test "terminal queries and modes on a busy terminal go out after the bytes it still owes, in order" {
    const transcript_io = @import("transcript/io.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var shell = transcript_runtime.TranscriptRuntime{ .stdout_file = file };
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file, .budget = 0 };
    shell.test_tty = &tty;
    // A cut frame's cleanup the busy terminal has not taken yet.
    try std.testing.expect(shell.terminal_owed.append(.event, "\x18\x1b[0m"));
    var metrics: types.Metrics = .{};
    var terminal = TerminalState{ .tty_writer = .{ .shell = &shell, .metrics = &metrics } };

    try terminal.requestThemeBackground();
    try terminal.requestResizeCursorPosition(.ansi_tagged);
    try terminal.disablePasteEvents();
    try std.testing.expect(shell.terminal_owed.len > 0);

    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(transcript_io.writeFrameBytes(&shell, &metrics, "") == .complete);
    const len = try file.length(std.testing.io);
    const wire = try alloc.alloc(u8, @intCast(len));
    defer alloc.free(wire);
    _ = try file.readPositionalAll(std.testing.io, wire, 0);
    const expected = try std.mem.concat(alloc, u8, &.{ "\x18\x1b[0m", ui_terminal.theme_background_query_with_fence, cursor_probe.queryBytes(.ansi_tagged, true), ui_terminal.paste_events_disable_sequence });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, wire);
}

test "the launch and resize cursor queries follow the shell's synchronized update setting" {
    const transcript_io = @import("transcript/io.zig");
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |synchronized| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
        defer file.close(io_mod.getIo());
        var shell = transcript_runtime.TranscriptRuntime{ .stdout_file = file, .sync_updates_enabled = synchronized };
        defer shell.deinit(alloc);
        var tty = transcript_io.TestTty{ .file = file };
        shell.test_tty = &tty;
        var metrics: types.Metrics = .{};
        var terminal = TerminalState{ .tty_writer = .{ .shell = &shell, .metrics = &metrics } };
        var launch: launch_cursor.LaunchCursor = .{};

        try terminal.askLaunchCursor(&launch);
        try terminal.requestResizeCursorPosition(.ansi_tagged);

        const len = try file.length(std.testing.io);
        const wire = try alloc.alloc(u8, @intCast(len));
        defer alloc.free(wire);
        _ = try file.readPositionalAll(std.testing.io, wire, 0);
        const query = cursor_probe.queryBytes(.ansi_tagged, synchronized);
        const expected = try std.mem.concat(alloc, u8, &.{ query, query });
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, wire);
        try std.testing.expectEqual(synchronized, std.mem.find(u8, wire, "\x1b[?2026h") != null);
    }
}

test "a terminal title a busy terminal cannot take gives way to the newer one" {
    const transcript_io = @import("transcript/io.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "tty.log", .{ .read = true });
    defer file.close(io_mod.getIo());

    var shell = transcript_runtime.TranscriptRuntime{ .stdout_file = file };
    defer shell.deinit(alloc);
    var tty = transcript_io.TestTty{ .file = file, .budget = 0 };
    shell.test_tty = &tty;
    var metrics: types.Metrics = .{};
    // The session title changes many times while nothing reads.
    for (0..3600) |second| {
        var label: [32]u8 = undefined;
        shell.writeTerminalTitle(&metrics, try std.mem.print(&label, "\x1b]0;{d} fx\x1b\\", .{second}));
    }
    try std.testing.expectEqual(@as(usize, 1), shell.terminal_owed.count(.terminal_title));
    tty.budget = std.math.maxInt(usize);
    try std.testing.expect(transcript_io.writeFrameBytes(&shell, &metrics, "") == .complete);
    var wire: [32]u8 = undefined;
    const n = try file.readPositionalAll(std.testing.io, &wire, 0);
    try std.testing.expectEqualStrings("\x1b]0;3599 fx\x1b\\", wire[0..n]);
}

test "every byte read from the terminal reaches fx ask's paste tracker, a probe's read included" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const stdin_pipe = try testNonblockingPipe();
    defer closeTestPipe(stdin_pipe);
    var marks: paste_marks.Tracker = .{};
    var terminal = TerminalState{ .stdin_fd = stdin_pipe[0], .paste_seen = &marks };
    const bytes = "\x1b[200~ab\x1b[201~";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(stdin_pipe[1], bytes, bytes.len));
    var out: [64]u8 = undefined;
    var read: usize = 0;
    while (read < bytes.len) read += try terminal.read(out[read..]);
    try std.testing.expectEqual(@as(usize, 2), marks.markers);
    try std.testing.expect(!marks.inside);
}
