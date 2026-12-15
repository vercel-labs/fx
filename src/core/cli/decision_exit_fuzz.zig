//! Fuzz target `decision_exits` (`tests/fuzz/targets.json`). One input is a
//! stream of typed lines and pastes, with forged and cut markers inside the
//! pastes, cut into deliveries that come before the command starts, before
//! its question, at once, or only when fx waits for input. It goes through a
//! real terminal into the reads, drops and settles of a decision: `fx mod add`
//! and `update` with their question, an early exit and an error after the
//! drop; a `[y/N]` question with no span; `fx login google`'s reader and retry
//! question; and fx ask's approval and exit. After fx gives the terminal back,
//! what is still queued is what the shell gets, and fx must have read whole
//! units: the bytes it read end at a paste's real end marker or at a typed
//! line's end. Whether a marker is real or forged comes from how the stream
//! was made, which fx cannot see, so a forged end marker never counts as an
//! end. A run where fx still waits after the last delivery ends with a
//! hang-up, and the shell then gets nothing.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const decision_line = @import("decision_line.zig");
const cli_ask = @import("cli_ask.zig");
const ask_presentation = @import("../../ui/ask_presentation.zig");
const io_mod = @import("../shared/io.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const test_pty = @import("../shared/test_pty.zig");

const paste_marks = decision_line.paste_marks;
const OneShot = decision_line.OneShot;

/// The most bytes of an input that a case reads. A saved input past it
/// reads as empty.
const max_input_bytes = 256;
const max_stream_bytes = 1024;
const max_chunks = 8;

const start_marker = "\x1b[200~";
const end_marker = "\x1b[201~";

/// The bytes the test writes after fx gave the terminal back: the shell's
/// read ends at them. No stream holds a `#`.
const shell_read_end = "#fx-end#";
/// The deadline for `shell_read_end` to come through the terminal.
const shell_read_deadline_ms = 5_000;

const Path = enum {
    mods_question,
    mods_early_exit,
    mods_error_after_drop,
    plain_question,
    sign_in,
    fx_ask,
};

/// When a delivery comes.
const Slot = enum {
    /// Before the command starts, with paste mode still off.
    before_command,
    /// While the command prepares, before its question's drop; with no
    /// span, after the question showed and before its read.
    before_question,
    /// Only when fx waits for input, or after it gave the terminal back.
    on_wait,
    /// Right after the delivery before it, racing fx.
    at_once,

    fn late(self: Slot) bool {
        return self == .on_wait or self == .at_once;
    }
};

const Case = struct {
    path: Path = .mods_question,
    stream: [max_stream_bytes]u8 = undefined,
    len: usize = 0,
    /// `clean[i]`: the first `i` bytes end at a real end marker or a typed
    /// line's end, so the shell gets whole units after them.
    clean: [max_stream_bytes + 1]bool = @splat(false),
    /// `forged[i]`: the `i`th byte is inside a real paste, after a forged
    /// end marker in it. Then fx cannot tell the paste goes on.
    forged: [max_stream_bytes + 1]bool = @splat(false),
    chunk_ends: [max_chunks]usize = undefined,
    chunk_slots: [max_chunks]Slot = undefined,
    chunks: usize = 0,
    /// fx ask's approval prompts in the run.
    prompts: usize = 1,
    /// Whether the sign-in asks its retry question.
    sign_in_asks: bool = false,

    fn put(self: *Case, bytes: []const u8) void {
        const n = @min(bytes.len, max_stream_bytes - self.len);
        @memcpy(self.stream[self.len..][0..n], bytes[0..n]);
        self.len += n;
    }

    fn room(self: *const Case, bytes: usize) bool {
        return self.len + bytes <= max_stream_bytes;
    }
};

/// Choices read from the input bytes; 0 once they run out.
const Choices = struct {
    bytes: []const u8,
    at: usize = 0,

    fn below(self: *Choices, n: usize) usize {
        if (self.at >= self.bytes.len) return 0;
        defer self.at += 1;
        return self.bytes[self.at] % n;
    }
};

const typed_tokens = [_][]const u8{ "a", "y", "1", " ", "\r", "\r", "\x1b[A", "\x1b[20x" };
const pasted_tokens = [_][]const u8{ "a", "y", "1", " ", "\n", "\r", start_marker, end_marker, "\x1b[20", "\x1b[A" };

/// The case `input` describes.
fn decode(input: []const u8) Case {
    var choices: Choices = .{ .bytes = input };
    var case: Case = .{};
    case.path = @fromBackingInt(@intCast(choices.below(@typeInfo(Path).@"enum".field_names.len)));
    case.prompts = 1 + choices.below(2);
    case.sign_in_asks = choices.below(2) == 1;
    case.clean[0] = true;
    var first_paste: ?usize = null;
    const segments = 1 + choices.below(5);
    for (0..segments) |_| {
        if (choices.below(2) == 0) {
            const tokens = 1 + choices.below(10);
            for (0..tokens) |_| {
                const token = typed_tokens[choices.below(typed_tokens.len)];
                if (!case.room(token.len)) break;
                case.put(token);
                if (token[0] == '\r') case.clean[case.len] = true;
            }
        } else {
            if (!case.room(2 * start_marker.len)) break;
            if (first_paste == null) first_paste = case.len;
            case.put(start_marker);
            const tokens = choices.below(12);
            var after_forged_end = false;
            for (0..tokens) |_| {
                const token = pasted_tokens[choices.below(pasted_tokens.len)];
                if (!case.room(token.len + end_marker.len)) break;
                const at = case.len;
                case.put(token);
                if (after_forged_end) @memset(case.forged[at + 1 .. case.len + 1], true);
                if (std.mem.eql(u8, token, end_marker)) {
                    after_forged_end = true;
                    case.forged[case.len] = true;
                }
            }
            const at = case.len;
            case.put(end_marker);
            // The real end marker's own bytes, but its last, still cut the paste.
            if (after_forged_end) @memset(case.forged[at + 1 .. case.len], true);
            case.clean[case.len] = true;
        }
    }
    // The person presses Enter at the end.
    if (choices.below(2) == 1 and case.room(1)) {
        case.put("\r");
        case.clean[case.len] = true;
    }

    var cuts: [max_chunks]usize = undefined;
    var cut_count: usize = 0;
    for (0..choices.below(max_chunks)) |_| {
        cuts[cut_count] = choices.below(case.len + 1);
        cut_count += 1;
    }
    sort_utils.sort(usize, cuts[0..cut_count], {}, std.sort.asc(usize));
    var previous: usize = 0;
    var rank: u2 = 0;
    for (cuts[0..cut_count]) |cut| {
        if (cut <= previous or cut >= case.len) continue;
        addChunk(&case, &choices, cut, first_paste, &rank);
        previous = cut;
    }
    if (case.len > 0) addChunk(&case, &choices, case.len, first_paste, &rank);
    return case;
}

fn addChunk(case: *Case, choices: *Choices, end: usize, first_paste: ?usize, rank: *u2) void {
    var slot: Slot = @fromBackingInt(@intCast(choices.below(4)));
    // Deliveries come in order.
    if (rank.* >= 1 and slot == .before_command) slot = .before_question;
    if (rank.* >= 2 and !slot.late()) slot = .on_wait;
    // A paste needs paste mode, which is off before the command starts and,
    // with no span, until the question shows.
    if (first_paste) |at| if (end > at and slot == .before_command) {
        slot = .before_question;
    };
    rank.* = switch (slot) {
        .before_command => 0,
        .before_question => 1,
        .on_wait, .at_once => 2,
    };
    case.chunk_ends[case.chunks] = end;
    case.chunk_slots[case.chunks] = slot;
    case.chunks += 1;
}

const Outcome = enum {
    /// fx gave the terminal back after whole units.
    clean,
    /// fx gave it back inside a paste behind a forged end marker followed by
    /// what looked like its whole last line: the stated limit, as nothing
    /// fx can read tells it the paste goes on.
    forged_end,
    /// fx still waited for input after the last delivery; the hang-up ended it.
    waited,
    /// The test could not open a terminal.
    no_terminal,
};

/// What the feeder task and the fx side share for one case.
const Shared = struct {
    case: *const Case,
    master: std.posix.fd_t,
    /// The chunks written so far.
    written: std.atomic.Value(usize) = .init(0),
    /// fx wrote its early deliveries, so the late ones may follow.
    early_done: std.Io.Event = .unset,
    /// fx gave the terminal back.
    done: std.Io.Event = .unset,
    hung_up: std.atomic.Value(bool) = .init(false),
    /// The thread fx runs on, to tell when it waits (Linux).
    fx_tid: i32 = 0,

    fn chunkStart(self: *const Shared, index: usize) usize {
        return if (index == 0) 0 else self.case.chunk_ends[index - 1];
    }

    fn writeChunk(self: *Shared, index: usize) void {
        const bytes = self.case.stream[self.chunkStart(index)..self.case.chunk_ends[index]];
        var at: usize = 0;
        while (at < bytes.len) {
            const n = std.c.write(self.master, bytes[at..].ptr, bytes.len - at);
            if (n <= 0) return;
            at += @intCast(n);
        }
        self.written.store(index + 1, .release);
    }

    /// Writes the chunks of `slot` that are next, from the fx side, and
    /// pauses so the terminal takes them in before fx reads, as a person's
    /// earlier typing is. No signal tells that the terminal's line
    /// discipline took them in, and a pause too short only makes them a
    /// later delivery, which the fact also covers.
    fn writeFromFx(self: *Shared, slot: Slot) void {
        var wrote = false;
        while (true) {
            const index = self.written.load(.acquire);
            if (index >= self.case.chunks or self.case.chunk_slots[index] != slot) break;
            self.writeChunk(index);
            wrote = true;
        }
        if (wrote) io_mod.sleep(500 * std.time.ns_per_us);
        if (slot == .before_question) self.early_done.set(io_mod.getIo());
    }

    /// Whether fx sleeps in a read or a poll (Linux), read from
    /// /proc/self/task/<tid>/stat.
    fn fxWaits(self: *const Shared) bool {
        if (comptime builtin.target.os.tag != .linux) return false;
        var path_buf: [64]u8 = undefined;
        const path = std.mem.printSentinel(&path_buf, "/proc/self/task/{d}/stat", .{self.fx_tid}, 0) catch return false;
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return false;
        defer _ = std.c.close(fd);
        var stat: [512]u8 = undefined;
        const n = std.c.read(fd, &stat, stat.len);
        if (n <= 0) return false;
        const text = stat[0..@intCast(n)];
        const paren = std.mem.findScalarLast(u8, text, ')') orelse return false;
        return paren + 2 < text.len and text[paren + 2] == 'S';
    }

    /// Returns once fx waits for input or gave the terminal back. Off
    /// Linux, after a short pause: any moment is one a person could pick.
    /// Nothing signals that a thread sleeps in a read, so on Linux it polls
    /// the thread's state.
    fn awaitWaitOrDone(self: *const Shared) void {
        const started = io_mod.milliTimestamp();
        var waits_seen: u8 = 0;
        while (!self.done.isSet()) {
            if (comptime builtin.target.os.tag != .linux) {
                io_mod.sleep(3 * std.time.ns_per_ms);
                return;
            }
            waits_seen = if (self.fxWaits()) waits_seen + 1 else 0;
            if (waits_seen >= 3) return;
            if (io_mod.milliTimestamp() - started > 2_000) return;
            io_mod.sleep(100 * std.time.ns_per_us);
        }
    }

    fn feed(self: *Shared) void {
        self.early_done.waitUncancelable(io_mod.getIo());
        var index = self.written.load(.acquire);
        while (index < self.case.chunks) : (index += 1) {
            if (self.case.chunk_slots[index] == .on_wait) self.awaitWaitOrDone();
            self.writeChunk(index);
        }
        // fx may wait for the end of a line or a paste that never comes: no
        // timer ends that wait, so a hang-up does, once fx has slept in a
        // read for a while (`awaitWaitOrDone`).
        const started = io_mod.milliTimestamp();
        var waits_seen: u16 = 0;
        while (!self.done.isSet()) {
            const linux = comptime builtin.target.os.tag == .linux;
            waits_seen = if (!linux or self.fxWaits()) waits_seen + 1 else 0;
            const waited_long = if (linux) waits_seen >= 200 else io_mod.milliTimestamp() - started > 300;
            if (waited_long) {
                self.hung_up.store(true, .release);
                _ = std.c.close(self.master);
                break;
            }
            io_mod.sleep(100 * std.time.ns_per_us);
        }
        self.done.waitUncancelable(io_mod.getIo());
    }
};

const yes_words = &[_][]const u8{ "y", "yes" };

/// Runs the case's path on terminal `fd`, as the command does.
fn runPath(shared: *Shared, fd: std.posix.fd_t) void {
    const case = shared.case;
    const input: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    var question: OneShot = .{ .fd = fd };
    shared.writeFromFx(.before_command);
    switch (case.path) {
        .mods_question => {
            question.beginSpan();
            shared.writeFromFx(.before_question);
            question.begin();
            _ = question.readYes(input, yes_words) catch false;
            question.end();
            question.endSpan();
        },
        .mods_early_exit => {
            question.beginSpan();
            shared.writeFromFx(.before_question);
            question.endSpan();
        },
        .mods_error_after_drop => {
            question.beginSpan();
            shared.writeFromFx(.before_question);
            question.begin();
            question.endSpan();
        },
        .plain_question => {
            question.begin();
            shared.writeFromFx(.before_question);
            _ = question.readYes(input, yes_words) catch false;
            question.end();
        },
        .sign_in => {
            question.beginSpan();
            shared.writeFromFx(.before_question);
            signInReader(&question, fd);
            if (case.sign_in_asks) {
                question.begin();
                _ = question.readYes(input, yes_words) catch false;
                question.end();
            }
            question.endSpan();
        },
        .fx_ask => {
            paste_marks.resetForRun();
            shared.writeFromFx(.before_question);
            for (0..case.prompts) |_| {
                // `promptPermissionApproval`'s reads: the drop, then the line
                // unless the drop counts as no.
                const before = cli_ask.dropWaitingDecisionInputFrom(fd, "fuzzed approval");
                if (before.tainted) continue;
                var buffer: [256]u8 = undefined;
                const line = cli_ask.readApprovalLineFrom(fd, &buffer) catch break;
                if (line == null) break;
            }
            ask_presentation.settleOpenPasteAtExitOn(fd);
            paste_marks.resetForRun();
        },
    }
}

/// `fx login google`'s wait for a pasted callback URL: it polls the
/// terminal while the browser may answer instead, takes one line, and
/// reports what it read to the span (`login_flow.stdin_watch`).
fn signInReader(question: *OneShot, fd: std.posix.fd_t) void {
    for (0..3) |_| {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 20) catch return;
        if (ready == 0) continue;
        if (fds[0].revents & std.posix.POLL.IN == 0) return;
        var chunk: [512]u8 = undefined;
        const n = std.posix.read(fd, &chunk) catch return;
        if (n == 0) return;
        question.noteRead(chunk[0..n]);
        return;
    }
}

/// What the terminal `fd` still holds for the shell, read with line
/// editing off so a line fx left open is read too. The read ends at
/// `shell_read_end`, which it writes through `master` behind the rest.
fn readForShell(fd: std.posix.fd_t, master: std.posix.fd_t, out: []u8) !usize {
    var mode = try io_mod.tcgetattr(fd);
    mode.lflag.ICANON = false;
    mode.cc[@backingInt(std.posix.V.MIN)] = 1;
    mode.cc[@backingInt(std.posix.V.TIME)] = 0;
    try io_mod.tcsetattr(fd, .NOW, mode);
    if (std.c.write(master, shell_read_end.ptr, shell_read_end.len) != shell_read_end.len) return error.ShellReadEndNotWritten;
    var buffer: [max_stream_bytes + shell_read_end.len]u8 = undefined;
    var len: usize = 0;
    while (!std.mem.endsWith(u8, buffer[0..len], shell_read_end)) {
        if (len == buffer.len) return error.ShellGotBytesNeverSent;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, shell_read_deadline_ms) == 0) return error.ShellReadEndNeverCame;
        const n = try std.posix.read(fd, buffer[len..]);
        if (n == 0) return error.ShellReadEndNeverCame;
        len += n;
    }
    const got = len - shell_read_end.len;
    if (got > out.len) return error.ShellGotBytesNeverSent;
    @memcpy(out[0..got], buffer[0..got]);
    return got;
}

/// The terminal turns a typed or pasted carriage return into a newline.
fn sameAfterTerminal(sent: []const u8, got: []const u8) bool {
    if (sent.len != got.len) return false;
    for (sent, got) |s, g| {
        const expected: u8 = if (s == '\r') '\n' else s;
        if (expected != g) return false;
    }
    return true;
}

/// Runs `case` and checks the fact. `left` takes what the shell got.
fn check(case: *const Case, left: *[max_stream_bytes]u8, left_len: *usize) !Outcome {
    if (comptime !test_pty.supports_test_pty) return .no_terminal;
    const pty = test_pty.TestPty.open() catch return .no_terminal;
    defer _ = std.c.close(pty.slave);
    var shared: Shared = .{ .case = case, .master = pty.master };
    defer if (!shared.hung_up.load(.acquire)) {
        _ = std.c.close(pty.master);
    };
    // The terminal echoes nothing, so nothing waits to be read on its other side.
    var mode = try io_mod.tcgetattr(pty.slave);
    mode.lflag.ECHO = false;
    try io_mod.tcsetattr(pty.slave, .NOW, mode);

    // fx holds paste mode, as on a terminal; its notices go nowhere.
    const notices = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
    if (notices < 0) return error.NoNullDevice;
    defer _ = std.c.close(notices);
    ask_presentation.beginPasteMode(notices);
    defer ask_presentation.endPasteMode();

    if (comptime builtin.target.os.tag == .linux) shared.fx_tid = std.os.linux.gettid();
    var feeder = try std.Io.concurrent(io_mod.getIo(), Shared.feed, .{&shared});
    runPath(&shared, pty.slave);
    shared.early_done.set(io_mod.getIo());
    shared.done.set(io_mod.getIo());
    feeder.await(io_mod.getIo());
    if (shared.hung_up.load(.acquire)) return .waited;

    left_len.* = try readForShell(pty.slave, pty.master, left);
    if (left_len.* > case.len) return error.ShellGotBytesNeverSent;
    const consumed = case.len - left_len.*;
    if (!sameAfterTerminal(case.stream[consumed..case.len], left[0..left_len.*])) return error.ShellGotOtherBytes;
    // What fx could know: after the bytes it read, no paste is open, no
    // marker is half read, and no line is open.
    var view: paste_marks.Tracker = .{};
    const line_open = viewLeavesLineOpen(&view, case.stream[0..consumed]);
    if (paste_marks.leftUnfinished(&view, line_open)) return error.FxGaveBackPartOfAUnit;
    if (case.clean[consumed]) return .clean;
    if (case.forged[consumed]) return .forged_end;
    return error.FxGaveBackPartOfAUnit;
}

/// Whether `bytes`, fed to `view`, leave a line open, by the test's own copy
/// of the rule, so a bug in fx's (`paste_marks.feedLineByte`) cannot hide
/// itself: a byte that is no marker leaves a line open unless it ends one,
/// and a whole end marker leaves one open, since it may be forged
/// (vercel-labs/fx/250).
fn viewLeavesLineOpen(view: *paste_marks.Tracker, bytes: []const u8) bool {
    var open = false;
    for (bytes) |byte| {
        const markers = view.markers;
        if (view.feed(byte) != .marker) {
            open = byte != '\n' and byte != '\r';
        } else if (view.markers != markers and !view.inside) {
            open = true;
        }
    }
    return open;
}

fn printCase(case: *const Case, left: []const u8) void {
    std.debug.print("path={s} prompts={d} sign_in_asks={} stream={f}\n", .{ @tagName(case.path), case.prompts, case.sign_in_asks, std.ascii.hexEscape(case.stream[0..case.len], .lower) });
    for (0..case.chunks) |i| {
        const start = if (i == 0) 0 else case.chunk_ends[i - 1];
        std.debug.print("  chunk {d} {s}: {f}\n", .{ i, @tagName(case.chunk_slots[i]), std.ascii.hexEscape(case.stream[start..case.chunk_ends[i]], .lower) });
    }
    std.debug.print("  shell got: {f}\n", .{std.ascii.hexEscape(left, .lower)});
}

fn checkInput(input: []const u8) !Outcome {
    const case = decode(input);
    var left: [max_stream_bytes]u8 = undefined;
    var left_len: usize = 0;
    return check(&case, &left, &left_len) catch |err| {
        std.debug.print("decision exits: {s}\n", .{@errorName(err)});
        printCase(&case, left[0..left_len]);
        return err;
    };
}

fn fuzzDecisionExits(_: void, smith: *testing.Smith) !void {
    var input: [max_input_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    _ = try checkInput(input[0..len]);
}

test "every byte a decision read is finished to a line end or a paste end before the terminal goes back, on fuzzed input" {
    try testing.fuzz({}, fuzzDecisionExits, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
        }) ++ @import("fuzz_corpus").decision_exits.*),
    });
}

test "every saved input of the decision_exits fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").decision_exits, max_input_bytes);
}

test "decision reads keep the fact on seeded random input" {
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init((try envNumber("FX_TEST_DECISION_SEED")) orelse 0x6400);
    const random = prng.random();
    var input: [max_input_bytes]u8 = undefined;
    var counts: [@typeInfo(Outcome).@"enum".field_names.len]usize = @splat(0);
    for (0..(try envNumber("FX_TEST_DECISION_RUNS")) orelse seeded_runs) |run| {
        const len = random.intRangeAtMost(usize, 8, 96);
        random.bytes(input[0..len]);
        errdefer std.debug.print("decision exits: run {d} failed, input {f}\n", .{ run, std.ascii.hexEscape(input[0..len], .lower) });
        const outcome = try checkInput(input[0..len]);
        counts[@backingInt(outcome)] += 1;
    }
    std.debug.print("decision exits: clean={d} forged_end={d} waited={d}\n", .{ counts[@backingInt(Outcome.clean)], counts[@backingInt(Outcome.forged_end)], counts[@backingInt(Outcome.waited)] });
    try testing.expectEqual(@as(usize, 0), counts[@backingInt(Outcome.no_terminal)]);
}

/// Seeded runs in each unit test run; the nightly fuzz run goes further.
const seeded_runs = 300;

/// Tests read the process environment from `std.testing.environ`, since
/// fx's own environment is never set up in them.
fn envNumber(name: []const u8) !?u64 {
    var environ = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer environ.deinit();
    const text = environ.get(name) orelse return null;
    return std.fmt.parseInt(u64, text, 0) catch null;
}
