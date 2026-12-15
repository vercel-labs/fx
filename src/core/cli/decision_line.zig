//! A decision that fx reads from the terminal as one line, such as a
//! `[y/N]` answer. Only a line the person types after the prompt is on
//! screen, outside every paste, decides: what waited before the prompt is
//! dropped, bracketed paste mode marks every paste while the prompt waits,
//! and a line that holds a paste marker, a line that its buffer cut, or
//! bytes read past the line answer no (vercel-labs/fx#6281 review F1,
//! vercel-labs/fx#5971 review F1). fx ask's prompts use `dropWaiting` and
//! `takeLine` with fx ask's own paste tracker; every other `[y/N]` prompt
//! uses `OneShot`.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const signal_disposition = @import("../shared/signal_disposition.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const ask_presentation = @import("../../ui/ask_presentation.zig");

pub const paste_marks = ask_presentation.paste_marks;

const has_terminal = switch (builtin.target.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

/// The most bytes one drop of a decision's waiting input reads, so input
/// that never stops cannot hold the prompt.
const drop_max_bytes = 64 * 1024;

/// The line a `OneShot` prompt writes when input came before it.
const one_shot_tainted_notice = "Input came before the question showed, so this counts as no.\n";

/// `one_shot_tainted_notice` when that input left a line open: fx reads the
/// rest of the line before it goes on.
const one_shot_open_line_notice = "Input came before the question showed, so this counts as no. Press Enter to go on.\n";

/// The line a decision prompt writes when its drop was tainted.
pub const tainted_notice = "Input from a paste was still arriving, so this counts as no.\n";

pub const Drop = struct {
    /// Dropped bytes that were no paste marker.
    text_bytes: usize = 0,
    /// The input may still hold a paste's rest: the drop stopped at its cap
    /// with input still waiting, or it read a paste marker
    /// (vercel-labs/fx/175, vercel-labs/fx/187). Then the decision takes no
    /// line from the terminal: it counts as the default, and the next prompt
    /// drops again.
    tainted: bool = false,
    /// The dropped bytes left a line open (`paste_marks.feedLineByte`): the
    /// last byte that was no marker ended no line, a paste's end marker came
    /// after the last line end, or the drop ended in a marker half read. Its
    /// rest may still come, such as an unmarked paste's (vercel-labs/fx/206),
    /// or a paste's behind a forged end marker (vercel-labs/fx/250).
    ends_open_line: bool = false,
};

/// Drops the input that waits on terminal `fd` when a decision prompt shows,
/// or after a line from a paste, reading it through the paste tracker
/// `marks`. Input that waits came before the person saw the prompt
/// (vercel-labs/fx/160), or it is the rest of a paste, which may leave the
/// paste open across prompts: then the tracker keeps it open, and its later
/// lines decide nothing however long it pauses (vercel-labs/fx/166). It reads
/// with line editing off, so a line the input left unfinished is read too,
/// and it never waits, so no timer decides anything: input that comes later
/// is a delivery of its own. `read_cut`, when given, says whether the drop
/// stopped at its cap with input left. A terminal that hung up ends it at
/// once: a poll that reports a hang-up or an error with no input, a read of
/// nothing, and a failed read all end it (vercel-labs/fx#5971 review B3).
/// The terminal's mode goes back on every path. Never its bytes in the trace.
pub fn dropWaiting(fd: std.posix.fd_t, marks: *paste_marks.Tracker, read_cut: ?*std.atomic.Value(bool), reason: []const u8) Drop {
    if (comptime !has_terminal) return .{};
    if (terminal_hangup.terminalHungUp(fd)) return .{};
    const own = io_mod.tcgetattr(fd) catch return .{};
    var reading = own;
    reading.lflag.ICANON = false;
    reading.lflag.ECHO = false;
    reading.cc[@backingInt(std.posix.V.MIN)] = 0;
    reading.cc[@backingInt(std.posix.V.TIME)] = 0;
    io_mod.tcsetattr(fd, .NOW, reading) catch return .{};
    defer io_mod.tcsetattr(fd, .NOW, own) catch |err| {
        debug_trace.logf("decision", "terminal mode not put back after a decision's input drop err={s}", .{@errorName(err)});
    };
    const markers_before = marks.markers;
    var dropped: usize = 0;
    var result: Drop = .{};
    while (true) {
        if (dropped >= drop_max_bytes) {
            // Input that never stops: it may be a paste whose rest is still
            // in transit (vercel-labs/fx/175).
            if (inputWaits(fd)) {
                result.tainted = true;
                if (read_cut) |cut| cut.store(true, .release);
            }
            break;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 0) catch break;
        if (ready == 0) {
            // Everything that waited is read: no cut paste is left behind.
            if (read_cut) |cut| cut.store(false, .release);
            break;
        }
        if (fds[0].revents & std.posix.POLL.IN == 0) break;
        var bytes: [4096]u8 = undefined;
        const n = std.posix.read(fd, &bytes) catch break;
        if (n == 0) break;
        for (bytes[0..n]) |byte| {
            if (paste_marks.feedLineByte(marks, byte, &result.ends_open_line) != .marker) result.text_bytes += 1;
        }
        dropped += n;
    }
    // Any paste marker in what waited, an end marker that was the last byte
    // included, means a paste came before the prompt, and its rest may still
    // be in transit behind a forged end marker: the decision counts as the
    // default (vercel-labs/fx/187). The tracker keeps its state for the next
    // read.
    if (marks.markers != markers_before) result.tainted = true;
    // A marker half read: its rest, or what the escape starts, may still come.
    if (marks.matched > 0) result.ends_open_line = true;
    if (dropped > 0) debug_trace.logf("decision", "decision input dropped bytes={d} reason={s} tainted={}", .{ dropped, reason, result.tainted });
    if (marks.inside) debug_trace.logf("decision", "a paste is still open: its lines decide nothing until its end marker", .{});
    return result;
}

fn inputWaits(fd: std.posix.fd_t) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return false;
    return ready > 0 and fds[0].revents & std.posix.POLL.IN != 0;
}

/// One line from `reader`, which reads terminal or pipe `fd`. A line its
/// buffer cut, or bytes it read past the line, never answer anything: they
/// go through the paste tracker `marks`, the rest of the line is dropped
/// through it too, and the read reports `error.LineCut`, which counts as no
/// answer (vercel-labs/fx#6281 review B1). Then a paste's start marker in
/// the cut part still opens the paste. A line it returns has not gone
/// through `marks`: the caller feeds it with `feedTakenLine`. `line_open` says whether the bytes
/// it read left a line open, whose rest may still come: false after a whole
/// line, and from the bytes it dropped after a cut one.
pub fn takeLine(
    reader: *std.Io.File.Reader,
    fd: std.posix.fd_t,
    marks: *paste_marks.Tracker,
    read_cut: ?*std.atomic.Value(bool),
    line_open: *bool,
) anyerror!?[]const u8 {
    const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => {
            const cut = reader.interface.buffered();
            line_open.* = paste_marks.feedLine(marks, cut, line_open.*);
            const rest = dropWaiting(fd, marks, read_cut, "rest of a cut line");
            if (rest.text_bytes > 0 or rest.ends_open_line) line_open.* = rest.ends_open_line;
            // Never its bytes: they may be a secret someone pasted.
            debug_trace.logf("decision", "line cut by its buffer: bytes={d} rest_bytes={d} counts as no answer", .{ cut.len, rest.text_bytes });
            return error.LineCut;
        },
        else => {
            if (terminal_hangup.lineReadGone(fd, err, reader.err)) return error.TerminalHungUp;
            return err;
        },
    };
    const past = reader.interface.buffered();
    if (line != null and past.len > 0) {
        _ = feedTakenLine(marks, line.?);
        line_open.* = paste_marks.feedLine(marks, past, false) or marks.matched > 0;
        debug_trace.logf("decision", "bytes read past a line: bytes={d} counts as no answer", .{past.len});
        return error.LineCut;
    }
    if (line != null) line_open.* = false;
    return line;
}

/// Feeds a line that `takeLine` returned to `marks`, with the line end the
/// read took off it, and returns whether it came from a paste or held a
/// whole marker. Without its line end, a marker half read at the line's end
/// would take the next line's first bytes as its own, and a line that a
/// paste's text left open would look closed.
pub fn feedTakenLine(marks: *paste_marks.Tracker, line: []const u8) bool {
    const pasted = marks.feedAll(line);
    return marks.feedAll("\n") or pasted;
}

/// The terminal to turn bracketed paste mode on for while a prompt reads
/// stdin: stderr when it is a terminal, else stdout; null when stdin or both
/// are not terminals.
pub fn pasteModeTerminal() ?std.posix.fd_t {
    if (comptime !has_terminal) return null;
    const io = io_mod.getIo();
    if (!(std.Io.File.stdin().isTty(io) catch false)) return null;
    if (std.Io.File.stderr().isTty(io) catch false) return std.posix.STDERR_FILENO;
    if (std.Io.File.stdout().isTty(io) catch false) return std.posix.STDOUT_FILENO;
    return null;
}

/// One `[y/N]` decision outside fx ask, such as `fx mod add`'s install
/// question. Call `begin` before the prompt is written, `readYes` after,
/// and `end` on every path. On a terminal, `begin` drops what waited and
/// turns bracketed paste mode on, with Ctrl+Z and the close signals turning
/// it off again (`ask_presentation.beginPasteMode`); on a pipe it does
/// nothing, so a scripted answer still answers.
///
/// A command that prepares before it asks, such as `fx mod add` with its
/// fetch, calls `beginSpan` when it starts and `endSpan` on every path:
/// paste mode is on for the whole time input can come before the question,
/// so a paste in that time has markers, and each question's `begin` only
/// drops (vercel-labs/fx/206).
///
/// The rule: fx reads stdin only for a decision; whatever it reads, it
/// finishes to a line or paste end before it gives the terminal back. The
/// question's read does it first, and `end` and `endSpan` do it again for
/// every other way out (`settle`).
pub const OneShot = struct {
    marks: paste_marks.Tracker = .{},
    /// Whether any byte waited before the prompt. Outside a span, paste mode
    /// was off then, so a paste came with no markers, and any byte may be
    /// its start: the decision counts as no (vercel-labs/fx/201).
    tainted: bool = false,
    /// Whether that input left a line open, whose rest may still come.
    open_line: bool = false,
    /// Whether that input carried a paste marker, so it came from a paste.
    from_paste: bool = false,
    /// Whether a paste that input started has not ended yet.
    open_paste: bool = false,
    /// Whether a read took part of a line whose rest no read took yet,
    /// wherever its bytes came from: a paste's end marker does not end its
    /// line, since a forged one can close the tracker while the paste's line
    /// goes on (vercel-labs/fx/228). The question's read and `settle` read
    /// it to its end, after the paste's end when one is open.
    line_open: bool = false,
    /// The terminal the prompt reads.
    fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    /// Whether `beginSpan` ran, so `endSpan` must run on every path; a test
    /// fails when one does not (`test_open_spans`).
    span_begun: bool = false,
    /// Whether `beginSpan` holds paste mode until `endSpan`.
    span: bool = false,
    /// Whether this prompt turned paste mode on, and so turns it off.
    owns_paste_mode: bool = false,
    on_terminal: bool = false,

    pub fn begin(self: *OneShot) void {
        if (comptime !has_terminal) return;
        if (self.span) return self.beginInSpan();
        if (!self.readsTerminal()) return;
        self.on_terminal = true;
        const drop = dropWaiting(self.fd, &self.marks, null, "before a [y/N] prompt");
        self.takeDrop(drop);
        self.turnPasteModeOn();
    }

    /// Turns paste mode on for a whole command on a terminal, before it
    /// prepares what it asks about. It reads nothing: what waits stays for
    /// the question's drop, which counts it as no, and a command that ends
    /// without a question leaves it whole for the shell, a paste with its
    /// markers, as before (vercel-labs/fx/214). With no terminal, or one
    /// that hung up, it does nothing, and each `begin` works alone.
    pub fn beginSpan(self: *OneShot) void {
        if (builtin.is_test and !self.span_begun) {
            test_open_spans += 1;
            test_spans_begun += 1;
        }
        self.span_begun = true;
        if (comptime !has_terminal) return;
        if (!self.readsTerminal()) return;
        if (terminal_hangup.terminalHungUp(self.fd)) return;
        self.on_terminal = true;
        self.span = true;
        self.turnPasteModeOn();
    }

    /// Notes bytes another reader in the span took from the terminal, such
    /// as a sign-in's pasted callback URL: the span's end then finishes a
    /// paste they opened, or a typed line they read part of (`settle`).
    pub fn noteRead(self: *OneShot, bytes: []const u8) void {
        self.line_open = paste_marks.feedLine(&self.marks, bytes, self.line_open);
    }

    /// Whether the prompt's input, `fd`, is a terminal.
    fn readsTerminal(self: *const OneShot) bool {
        const input: std.Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        return input.isTty(io_mod.getIo()) catch false;
    }

    fn beginInSpan(self: *OneShot) void {
        const drop = dropWaiting(self.fd, &self.marks, null, "before a [y/N] prompt in a command's paste mode");
        self.takeDrop(drop);
    }

    fn takeDrop(self: *OneShot, drop: Drop) void {
        self.from_paste = drop.tainted or self.marks.inside;
        self.open_paste = self.marks.inside;
        self.tainted = self.from_paste or drop.text_bytes > 0;
        self.open_line = drop.ends_open_line;
        self.line_open = drop.ends_open_line;
    }

    fn turnPasteModeOn(self: *OneShot) void {
        if (ask_presentation.pasteModeHeld()) return;
        const terminal = pasteModeTerminal() orelse return;
        close_signals.install();
        ask_presentation.beginPasteMode(terminal);
        self.owns_paste_mode = true;
    }

    /// The line to write after the prompt when the decision already counts
    /// as no, or null.
    pub fn notice(self: *const OneShot) ?[]const u8 {
        if (!self.tainted) return null;
        // A line the input left open is read to its end first; an open
        // paste is read to its end before that, and says so.
        if (self.line_open and !self.open_paste) return one_shot_open_line_notice;
        return if (self.from_paste) tainted_notice else one_shot_tainted_notice;
    }

    /// Whether the person typed one of `yes_words`, any case, as the whole
    /// line. A line from a paste, a cut line, the end of input, and a drop
    /// that found a paste are all no. A terminal that hung up is
    /// `error.TerminalHungUp`.
    pub fn readYes(self: *OneShot, file: std.Io.File, yes_words: []const []const u8) anyerror!bool {
        if (self.tainted) {
            debug_trace.logf("decision", "[y/N] counts as no: input came before the prompt from_paste={} open_paste={} open_line={}", .{ self.from_paste, self.open_paste, self.open_line });
            // The answer stays no, but a paste or a line the input left
            // open is read and dropped to its end first, with no timer, so
            // its rest never reaches the shell after fx (vercel-labs/fx/206,
            // vercel-labs/fx/228). A Ctrl+C or a hang-up ends the wait.
            return self.finishRead(file.handle);
        }
        var read_buf: [256]u8 = undefined;
        var reader = file.reader(io_mod.getIo(), &read_buf);
        const line = takeLine(&reader, file.handle, &self.marks, null, &self.line_open) catch |err| switch (err) {
            error.TerminalHungUp => return err,
            // A cut line answers nothing; what it left open is read to its end.
            else => return self.finishRead(file.handle),
        };
        if (line == null and terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
        const text = line orelse return false;
        if (feedTakenLine(&self.marks, text)) {
            // A paste never decides by itself. Never its bytes: they may be
            // a secret someone pasted. Its rest is read to its end.
            debug_trace.logf("decision", "[y/N] line came in a paste: bytes={d} counts as no", .{text.len});
            if (!self.on_terminal) return false;
            return self.readOpenPaste(file.handle);
        }
        const answer = std.mem.trim(u8, text, " \t\r\n");
        for (yes_words) |word| {
            if (std.ascii.eqlIgnoreCase(answer, word)) return true;
        }
        return false;
    }

    /// Answers no, after reading what the reads so far left unfinished to
    /// its end on a terminal.
    fn finishRead(self: *OneShot, fd: std.posix.fd_t) anyerror!bool {
        if (!self.on_terminal) return false;
        if (!paste_marks.leftUnfinished(&self.marks, self.line_open)) return false;
        return self.readOpenPaste(fd);
    }

    /// Reads and drops what waits and what the reads so far left open, a
    /// paste to its end marker and a line to its end, then answers no. A
    /// hang-up is `error.TerminalHungUp`.
    fn readOpenPaste(self: *OneShot, fd: std.posix.fd_t) anyerror!bool {
        close_signals.drops_input.store(true, .release);
        defer close_signals.drops_input.store(false, .release);
        const end_of_read = ask_presentation.readPromptPasteToEnd(fd, &self.marks, self.line_open);
        self.line_open = false;
        if (end_of_read == .input_gone and terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
        return false;
    }

    /// Finishes what a drop read part of before the terminal goes back: a
    /// paste to its end marker, or a line to its end, with no timer, so the
    /// shell never gets a paste's tail without its start marker
    /// (vercel-labs/fx/214). The question's read does it first; this is the
    /// net for every other way out, such as an error after the drop. A
    /// Ctrl+C, a close signal, a hang-up, or the end of input ends it.
    fn settle(self: *OneShot) void {
        if (!self.on_terminal) return;
        if (!paste_marks.leftUnfinished(&self.marks, self.line_open)) return;
        debug_trace.logf("decision", "input is still open as a [y/N] prompt ends: read to its end paste={} line={}", .{ self.marks.inside, self.line_open });
        _ = self.readOpenPaste(self.fd) catch |err| debug_trace.logf("decision", "open input at the end of a prompt not read: {s}", .{@errorName(err)});
    }

    /// Ends the question. Inside a span, paste mode stays on until `endSpan`.
    pub fn end(self: *OneShot) void {
        if (self.span) return;
        self.settle();
        self.endPasteMode();
    }

    /// Ends the span `beginSpan` began, and turns paste mode off.
    pub fn endSpan(self: *OneShot) void {
        if (builtin.is_test and self.span_begun) test_open_spans -= 1;
        self.span_begun = false;
        self.span = false;
        self.settle();
        self.endPasteMode();
    }

    fn endPasteMode(self: *OneShot) void {
        if (!self.owns_paste_mode) return;
        self.owns_paste_mode = false;
        ask_presentation.endPasteMode();
        close_signals.uninstall();
    }
};

/// Spans that began and have not ended, in a test: a way out of a command
/// that skips `endSpan` leaves it above 0.
pub var test_open_spans: usize = 0;
/// Spans that began, in a test.
pub var test_spans_begun: usize = 0;

/// While a `OneShot` holds paste mode, a close signal or Ctrl+C turns it off
/// before the signal does what it did before. One prompt at a time holds it.
const close_signals = if (has_terminal) struct {
    const signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
    var old: [signals.len]?std.posix.Sigaction = @splat(null);
    /// Set while a prompt reads an open paste to its end: a close signal
    /// does not wait for it (R2.5) and drops its queued rest, so the shell
    /// runs none of it. A Ctrl+C's own flush drops it too.
    var drops_input: std.atomic.Value(bool) = .init(false);

    fn install() void {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        for (signals, &old) |sig, *saved| saved.* = signal_disposition.installUnlessIgnored(sig, &action);
    }

    fn uninstall() void {
        for (signals, &old) |sig, *saved| {
            const previous = saved.* orelse continue;
            std.posix.sigaction(sig, &previous, null);
            saved.* = null;
        }
    }

    /// Turns paste mode off, puts the signal's earlier action back, and
    /// sends the signal again, which that action takes once this returns.
    /// A span holds the handler while a fetch runs git: a run passes a
    /// signal at its default on to its group, but this handler replaces the
    /// default, so it stops those groups first (`process_group.zig`
    /// `killLive`), as `exit_signals.exitBySignal` does.
    /// Async-signal-safe: atomic loads, kill(2), tcflush(3), tcsetattr(3),
    /// write(2), sigaction(2), raise(3).
    fn handle(sig: std.posix.SIG) callconv(.c) void {
        process_group.killLive();
        if (drops_input.load(.acquire)) _ = io_mod.dropQueuedInput(std.posix.STDIN_FILENO);
        ask_presentation.giveBackTerminal();
        for (signals, old) |each, saved| {
            if (each != sig) continue;
            const previous = saved orelse return;
            std.posix.sigaction(sig, &previous, null);
        }
        _ = std.c.raise(sig);
    }
} else struct {
    var drops_input: std.atomic.Value(bool) = .init(false);
    fn install() void {}
    fn uninstall() void {}
};

fn readYesFromPipe(text: []const u8, yes_words: []const []const u8) !bool {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader_end.close(io_mod.getIo());
    const writer_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    try writer_end.writeStreamingAll(io_mod.getIo(), text);
    writer_end.close(io_mod.getIo());
    var prompt: OneShot = .{};
    return prompt.readYes(reader_end, yes_words);
}

test "a [y/N] line from a pipe: a yes word answers yes, a pasted or cut line answers no" {
    const yes = &[_][]const u8{ "y", "yes" };
    try std.testing.expect(try readYesFromPipe("y\n", yes));
    try std.testing.expect(try readYesFromPipe("YES\r\n", yes));
    try std.testing.expect(!try readYesFromPipe("no\n", yes));
    try std.testing.expect(!try readYesFromPipe("", yes));
    try std.testing.expect(!try readYesFromPipe("\x1b[200~y\n", yes));
    try std.testing.expect(!try readYesFromPipe("\x1b[200~\x1b[201~y\n", yes));
    try std.testing.expect(!try readYesFromPipe("y" ++ @as([300]u8, @splat(' ')) ++ "\n", yes));
}

test "a line longer than its read buffer answers nothing, and its cut part still goes through the paste tracker" {
    // The approval prompt's 256-byte read and an MCP answer's 64 KiB read
    // share this step (vercel-labs/fx#6281 review B1, vercel-labs/fx#5971
    // review B1); a 16-byte buffer stands for either.
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer {
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
    }
    const bytes = "\x1b[200~" ++ "aaaaaaaaaaaaaaaaaaaa" ++ "\n";
    try std.testing.expectEqual(@as(isize, bytes.len), std.c.write(pipe[1], bytes, bytes.len));
    var buffer: [16]u8 = undefined;
    const file: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    var reader = file.reader(io_mod.getIo(), &buffer);
    var marks: paste_marks.Tracker = .{};
    var line_open = false;
    try std.testing.expectError(error.LineCut, takeLine(&reader, pipe[0], &marks, null, &line_open));
    try std.testing.expect(marks.inside);
    try std.testing.expect(line_open);
}

test "a decision's drop of waiting input ends at once on a terminal that hung up, with no spin" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer _ = std.c.close(pty.slave);
    const waiting = "\x1b[200~no\r";
    try std.testing.expectEqual(@as(isize, waiting.len), std.c.write(pty.master, waiting, waiting.len));
    // The terminal hangs up with input still waiting.
    _ = std.c.close(pty.master);
    var marks: paste_marks.Tracker = .{};
    const started = io_mod.milliTimestamp();
    // Whether the bytes written before the hang-up can still be read
    // differs by system; the drop ends at once either way.
    _ = dropWaiting(pty.slave, &marks, null, "test");
    try std.testing.expect(io_mod.milliTimestamp() - started < 1_000);
}

test "a paste marker in what waited before a decision taints it, also an end marker that is the last byte" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    const waiting = "no thanks\x1b[201~";
    try std.testing.expectEqual(@as(isize, waiting.len), std.c.write(pty.master, waiting, waiting.len));
    var marks: paste_marks.Tracker = .{ .inside = true };
    const drop = dropWaiting(pty.slave, &marks, null, "test");
    try std.testing.expect(drop.tainted);
    try std.testing.expect(!marks.inside);
}

test "a drop of a start marker and an end marker with no text leaves the line open, so the question reads it to its end (vercel-labs/fx/250)" {
    const test_pty = @import("../shared/test_pty.zig");
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    // The terminal's start marker, then an end marker forged in the pasted
    // text, and the paste pauses before its line.
    const waiting = "\x1b[200~\x1b[201~";
    try std.testing.expectEqual(@as(isize, waiting.len), std.c.write(pty.master, waiting, waiting.len));
    var question: OneShot = .{ .span = true };
    const drop = dropWaiting(pty.slave, &question.marks, null, "test");
    try std.testing.expect(drop.tainted);
    try std.testing.expect(drop.ends_open_line);
    question.takeDrop(drop);
    try std.testing.expect(!question.open_paste);
    try std.testing.expect(question.line_open);
    try std.testing.expectEqualStrings(one_shot_open_line_notice, question.notice().?);
}

test "a taken line's end ends a marker half read at it, so the next line's text still leaves its line open" {
    var marks: paste_marks.Tracker = .{};
    try std.testing.expect(feedTakenLine(&marks, "\x1b[200~ a\x1b[20"));
    try std.testing.expect(marks.inside);
    try std.testing.expectEqual(@as(u8, 0), marks.matched);
    // The next line's `1` is pasted text, not the end marker's digit.
    try std.testing.expect(paste_marks.feedLine(&marks, "1\x1b[201~", false));
    try std.testing.expect(!marks.inside);
}

test "an empty line inside a paste counts as pasted" {
    var marks: paste_marks.Tracker = .{ .inside = true };
    try std.testing.expect(feedTakenLine(&marks, ""));
}

test "in a command's paste mode, a paste still open at the question counts as no, is read to its end, and says it came from a paste" {
    var question: OneShot = .{ .span = true };
    _ = question.marks.feedAll("\x1b[200~line one\nline tw");
    question.takeDrop(.{ .text_bytes = 16, .ends_open_line = true });
    try std.testing.expect(question.tainted);
    try std.testing.expect(question.from_paste);
    try std.testing.expect(question.open_paste);
    try std.testing.expect(question.line_open);
    try std.testing.expectEqualStrings(tainted_notice, question.notice().?);
}

test "in a command's paste mode, a paste closed by a forged end marker with its line still open counts as no, and its line is read to its end (vercel-labs/fx/228)" {
    var question: OneShot = .{ .span = true };
    _ = question.marks.feedAll("\x1b[200~nope\x1b[201~");
    question.takeDrop(.{ .text_bytes = 4, .tainted = true, .ends_open_line = true });
    try std.testing.expect(question.tainted);
    try std.testing.expect(!question.open_paste);
    try std.testing.expect(question.line_open);
    try std.testing.expectEqualStrings(one_shot_open_line_notice, question.notice().?);
}

test "in a command's paste mode, a whole paste before the question counts as no, and the line after its end marker is read to its end" {
    var question: OneShot = .{ .span = true };
    // Its end marker may be forged, so the line it leaves is open
    // (vercel-labs/fx/250).
    try std.testing.expect(paste_marks.feedLine(&question.marks, "\x1b[200~y\n\x1b[201~", false));
    question.takeDrop(.{ .text_bytes = 2, .tainted = true, .ends_open_line = true });
    try std.testing.expect(question.tainted);
    try std.testing.expect(question.from_paste);
    try std.testing.expect(!question.open_paste);
    try std.testing.expect(question.line_open);
    try std.testing.expectEqualStrings(one_shot_open_line_notice, question.notice().?);
}

test "in a command's paste mode, unmarked input that left a line open counts as no, and the next question starts clean" {
    var question: OneShot = .{ .span = true };
    question.takeDrop(.{ .text_bytes = 4, .ends_open_line = true });
    try std.testing.expect(question.tainted);
    try std.testing.expect(!question.from_paste);
    try std.testing.expectEqualStrings(one_shot_open_line_notice, question.notice().?);
    question.takeDrop(.{});
    try std.testing.expect(!question.tainted);
    try std.testing.expect(question.notice() == null);
}

test "a span that ends while a paste a drop read is still open reads it to its end marker before the terminal goes back" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    // The question's drop took the paste's start; an error ended the
    // command before its read, and the rest comes after (vercel-labs/fx/214).
    var question: OneShot = .{ .span = true, .on_terminal = true, .fd = pty.slave };
    _ = question.marks.feedAll("\x1b[200~echo A\n");
    // The end marker may be forged, so the line after it is read to its
    // end too (vercel-labs/fx/250).
    const rest = "echo PWNED\n\x1b[201~\r";
    try std.testing.expectEqual(@as(isize, rest.len), std.c.write(pty.master, rest, rest.len));
    question.endSpan();
    try std.testing.expect(!question.marks.inside);
    try std.testing.expect(!inputWaits(pty.slave));
}

test "a question that ends with a line a drop read part of reads the rest of that line before the terminal goes back" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    var question: OneShot = .{ .on_terminal = true, .fd = pty.slave, .line_open = true };
    const rest = "; echo PWNED\n";
    try std.testing.expectEqual(@as(isize, rest.len), std.c.write(pty.master, rest, rest.len));
    question.end();
    try std.testing.expect(!question.line_open);
    try std.testing.expect(!inputWaits(pty.slave));
}

test "bytes another reader in the span took count for its end: a paste start opens a paste, a typed part opens a line" {
    var span: OneShot = .{ .span = true };
    span.noteRead("\x1b[200~echo A\n");
    try std.testing.expect(span.marks.inside);
    try std.testing.expect(!span.line_open);
    // A forged end marker closes the tracker; the line it left open is
    // still open (vercel-labs/fx/228).
    var forged: OneShot = .{ .span = true };
    forged.noteRead("\x1b[200~nope\x1b[201~");
    try std.testing.expect(!forged.marks.inside);
    try std.testing.expect(forged.line_open);
    span.noteRead("echo PWNED\n\x1b[201~");
    try std.testing.expect(!span.marks.inside);
    span.noteRead("ab");
    try std.testing.expect(span.line_open);
    span.noteRead("c\n");
    try std.testing.expect(!span.line_open);
}

test "a span counts as open from beginSpan to endSpan, also with no terminal" {
    const before = test_open_spans;
    var question: OneShot = .{};
    question.beginSpan();
    try std.testing.expectEqual(before + 1, test_open_spans);
    question.endSpan();
    try std.testing.expectEqual(before, test_open_spans);
}

test "inside a span, a question's end keeps paste mode, and only the span's end turns it off" {
    var question: OneShot = .{ .span = true };
    question.end();
    try std.testing.expect(question.span);
    question.endSpan();
    try std.testing.expect(!question.span);
}
