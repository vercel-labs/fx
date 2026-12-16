const std = @import("std");
const Allocator = std.mem.Allocator;

const debug_trace = @import("../../core/shared/debug_trace.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const theme_retint = @import("../../core/shared/theme_retint.zig");
const types = @import("../../core/shared/types.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const io_mod = @import("../../core/shared/io.zig");
const HistoryTurn = types.HistoryTurn;
const FinishedPrompt = types.FinishedPrompt;

pub const EmitFn = *const fn (*anyopaque, []const u8) anyerror!void;
pub const FinishResult = union(enum) {
    committed,
    presentation_failed: anyerror,
};

pub const DeferredPresentation = struct {
    summary: ?types.TurnSummary = null,
    save_failure: ?anyerror = null,
    terminal_outcome: ?types.TurnPresentationOutcome = null,
    is_assistant: bool = false,
    turn_started_ms: ?i64 = null,
    token_progress: ?types.TurnTokenProgress = null,

    pub fn fromFinishedPrompt(finished: FinishedPrompt) DeferredPresentation {
        return .{
            .summary = finished.summary,
            .terminal_outcome = finished.terminal_outcome,
            .is_assistant = finished.turn == .assistant,
            .token_progress = if (finished.summary) |s| s.token_progress else null,
        };
    }
};

pub const FinishFn = *const fn (*anyopaque, DeferredPresentation) anyerror!FinishResult;

const FlushResult = enum {
    drained,
    blocked,
};

pub const TickCallbacks = struct {
    emit_ctx: *anyopaque,
    emit_fn: EmitFn,
    finish_ctx: *anyopaque,
    finish_fn: FinishFn,
    /// Writes the Ctrl+O line of a call held until its text was shown
    /// (`holdModelCall`), with `emit_ctx`.
    model_call_fn: ?*const fn (*anyopaque, types.ModelCallRecord) anyerror!void = null,
    /// Reports that the tail with this id is due. The caller applies it, with `emit_ctx`.
    tail_due_fn: ?*const fn (*anyopaque, u64) anyerror!void = null,
    /// Shows the first word pieces of the tail with this id while it reveals,
    /// with `emit_ctx`; 0 words clears the tail.
    tail_cut_fn: ?*const fn (*anyopaque, u64, usize) anyerror!void = null,
    /// The screen's rows and columns. With 0 rows every backlog is paced; with
    /// 0 columns a line counts as one row.
    screen_rows: usize = 0,
    screen_cols: usize = 0,
};

/// Whether the text waiting to show needs more rows than the screen shows,
/// counted after wrapping at the screen's width. Its first rows would scroll
/// off during a paced reveal, where nobody can read them move, so pacing it
/// would only delay the reply (`tests/tla/assistant_stream/StreamTail.tla`
/// BurstShowsAtOnce).
fn backlogOverflowsScreen(waiting: []const u8, screen_rows: usize, screen_cols: usize) bool {
    if (screen_rows == 0) return false;
    var rows: usize = 0;
    var lines = std.mem.splitScalar(u8, waiting, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        const width = display_width.visibleWidthIgnoringAnsi(line);
        rows += if (screen_cols == 0 or width == 0) 1 else @divCeil(width, screen_cols);
        if (rows > screen_rows) return true;
    }
    return false;
}

/// One word step of a model chunk. Its text ends at `released_target`, and
/// the screen then shows the first `cut_words` word pieces of the chunk's
/// tail, staged under `id`, or the whole tail when it is null. `chunk_words`
/// is the whole tail's count.
const TailSlot = struct {
    id: u64,
    released_target: u64,
    arrived_ns: ?i128 = null,
    cut_words: ?usize = null,
    chunk_words: usize = 0,
};

/// What a model chunk's tail shows: its word pieces
/// (`assistant_presentation.wordCount`) and the bytes of its text.
pub const TailShape = struct {
    words: usize,
    bytes: usize = 0,
};

/// A chunk splits into at most this many steps, its words in even groups.
const max_steps_per_chunk: usize = 32;
/// A tail this long shows whole, since each cut copies it.
const max_cut_tail_bytes: usize = 8 * 1024;

const max_tail_slots: usize = 4096;
pub const reveal_frame_ns: i128 = 16 * std.time.ns_per_ms;
const reveal_max_tick_elapsed_ns: i128 = 1 * std.time.ns_per_s;
const reveal_drain_window_ns: i128 = 100 * std.time.ns_per_ms;
const reveal_rate_window_ns: i128 = 100 * std.time.ns_per_ms;
const reveal_finish_window_ns: i128 = 100 * std.time.ns_per_ms;
const max_rate_samples: usize = 64;
/// The frames that start inside the drain window: W in
/// `tests/tla/assistant_stream/StreamTail.tla`, whose trace check sets it
/// the same way.
const reveal_window_frames: i128 = @divCeil(reveal_drain_window_ns, reveal_frame_ns);
/// How long a queued step, a tail slot or a word with none, waits before
/// it shows. StreamTail.tla shows a step that waited W - 1 reveals on the
/// next one (`ExpiredPrefixLen`, `BoundedStall`), and a tick reveals at most
/// once a frame, so such a step waited at least this long; at one reveal a
/// frame it is that same reveal.
const reveal_age_cap_ns: i128 = (reveal_window_frames - 1) * reveal_frame_ns;
const max_word_arrivals: usize = 64;

/// Words of the backlog with no tail slot that arrived on one tick.
const WordArrival = struct {
    words: usize,
    at_ns: i128,
};

const RateSample = struct {
    at_ns: i128,
    arrived: usize,
};

fn windowRate(entries: []const RateSample, now_ns: i128) f64 {
    const cutoff_ns = now_ns - reveal_rate_window_ns;
    var total_arrived: usize = 0;
    for (entries) |entry| {
        if (entry.at_ns > cutoff_ns and entry.at_ns <= now_ns) {
            total_arrived +|= entry.arrived;
        }
    }
    if (total_arrived == 0) return 0.0;
    const window_s: f64 = @as(f64, @floatFromInt(reveal_rate_window_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
    return @as(f64, @floatFromInt(total_arrived)) / window_s;
}

const RevealPlan = struct {
    steps: usize,
    rate_steps: usize,
    window_steps: usize,
    finish_steps: usize,
};

fn revealPlan(
    backlog: usize,
    rate_steps_per_s: f64,
    tick_elapsed_ns: i128,
    finish_remaining_ns: ?i128,
    age_steps: usize,
) RevealPlan {
    if (backlog == 0) return .{ .steps = 0, .rate_steps = 0, .window_steps = 0, .finish_steps = 0 };
    const clamped_elapsed_ns: i128 = std.math.clamp(tick_elapsed_ns, reveal_frame_ns, reveal_max_tick_elapsed_ns);
    const backlog_u128: u128 = @intCast(backlog);
    const elapsed_u128: u128 = @intCast(clamped_elapsed_ns);
    const window_u128: u128 = @intCast(reveal_drain_window_ns);
    const window_steps: usize = @intCast(@min(backlog_u128, @divCeil(backlog_u128 *| elapsed_u128, window_u128)));

    const rate_steps: usize = if (!std.math.isFinite(rate_steps_per_s) or rate_steps_per_s <= 0.0)
        0
    else blk: {
        const elapsed_s: f64 = @as(f64, @floatFromInt(clamped_elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
        const scaled = @ceil(rate_steps_per_s * elapsed_s);
        if (scaled >= @as(f64, @floatFromInt(backlog))) break :blk backlog;
        if (scaled <= 0.0) break :blk 0;
        break :blk @intFromFloat(scaled);
    };

    const finish_steps: usize = if (finish_remaining_ns) |rem_ns| blk: {
        if (rem_ns <= 0) break :blk backlog;
        const frames_left_i128 = @max(@as(i128, 1), @divFloor(rem_ns, reveal_frame_ns));
        const frames_left_u128: u128 = @intCast(frames_left_i128);
        break :blk @intCast(@min(backlog_u128, @divCeil(backlog_u128, frames_left_u128)));
    } else 0;

    return .{
        .steps = std.math.clamp(@max(@max(rate_steps, window_steps), @max(finish_steps, age_steps)), @as(usize, 1), backlog),
        .rate_steps = rate_steps,
        .window_steps = window_steps,
        .finish_steps = finish_steps,
    };
}

fn revealSteps(
    backlog: usize,
    rate_steps_per_s: f64,
    tick_elapsed_ns: i128,
    finish_remaining_ns: ?i128,
) usize {
    return revealPlan(backlog, rate_steps_per_s, tick_elapsed_ns, finish_remaining_ns, 0).steps;
}

/// Whether `bytes` shows anything other than blanks and line breaks,
/// skipping escape sequences.
fn holdsVisibleText(bytes: []const u8) bool {
    var index: usize = 0;
    while (index < bytes.len) {
        if (bytes[index] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, index);
            index = if (end > index) end else index + 1;
            continue;
        }
        switch (bytes[index]) {
            ' ', '\t', '\r', '\n' => index += 1,
            else => return true,
        }
    }
    return false;
}

/// An SGR parameter's value, as a terminal reads it: no digits read as 0,
/// and a value too large for a parameter read as the largest, which no code
/// uses. A parameter with colon subparameters reads whole
/// (`SgrState.applySubparameters`).
fn sgrParameterValue(param: []const u8) u16 {
    if (param.len == 0) return 0;
    return std.fmt.parseUnsigned(u16, param, 10) catch std.math.maxInt(u16);
}

pub const SgrState = struct {
    /// The tracked foreground open. Theme-owned slots re-resolve at restore
    /// time so live theme flips retint mid-stream; anything else restores
    /// its own color parameters.
    const Foreground = enum { none, inline_code, link, other };

    /// One flag for each attribute of `attribute_opens`.
    const Attributes = struct {
        bold: bool = false,
        dim: bool = false,
        italic: bool = false,
        underline: bool = false,
        blink: bool = false,
        reverse: bool = false,
        conceal: bool = false,
        strike: bool = false,
    };

    const attribute_opens = .{
        .{ "bold", "\x1b[1m" },
        .{ "dim", "\x1b[2m" },
        .{ "italic", "\x1b[3m" },
        .{ "underline", "\x1b[4m" },
        .{ "blink", "\x1b[5m" },
        .{ "reverse", "\x1b[7m" },
        .{ "conceal", "\x1b[8m" },
        .{ "strike", "\x1b[9m" },
    };

    /// The most bytes `writeOpens` writes.
    pub const max_opens_bytes: usize = blk: {
        var total: usize = 2 * shared_theme.max_restorable_open_bytes;
        for (attribute_opens) |attribute| total += attribute[1].len;
        break :blk total;
    };

    /// A color the text set: the open of its own parameters, which a restore
    /// writes so that an attribute the same SGR set never comes back with
    /// it, and that SGR when it fits a theme slot, which a live flip looks
    /// up in its map (`retint`).
    const Color = struct {
        open_buf: [shared_theme.max_restorable_open_bytes]u8 = undefined,
        open_len: u8 = 0,
        escape_buf: [shared_theme.max_slot_escape_bytes]u8 = undefined,
        escape_len: u8 = 0,

        fn isSet(self: *const Color) bool {
            return self.open_len > 0;
        }

        fn open(self: *const Color) []const u8 {
            return self.open_buf[0..self.open_len];
        }

        fn escape(self: *const Color) []const u8 {
            return self.escape_buf[0..self.escape_len];
        }

        /// False, and no color, when `parameters` is empty or its open is
        /// too long to restore, so a row never opens a color its text did
        /// not set.
        fn set(self: *Color, parameters: []const u8, sequence: []const u8) bool {
            self.* = .{};
            if (parameters.len == 0) return false;
            const bytes = std.mem.print(&self.open_buf, "\x1b[{s}m", .{parameters}) catch return false;
            self.open_len = @intCast(bytes.len);
            if (sequence.len <= self.escape_buf.len) {
                @memcpy(self.escape_buf[0..sequence.len], sequence);
                self.escape_len = @intCast(sequence.len);
            }
            return true;
        }
    };

    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    reverse: bool = false,
    conceal: bool = false,
    strike: bool = false,
    fg: Foreground = .none,
    /// The foreground when it is `other`.
    fg_color: Color = .{},
    bg: Color = .{},
    /// Whether the text opened the tracked slot with its whole escape, so
    /// the slot's attributes restore with its color (`writeSlotOpens`).
    slot_whole: bool = false,
    /// The attributes the text turned off after its foreground opened, so
    /// a theme slot's restore leaves them off (`writeSlotOpens`).
    ended_since_foreground: Attributes = .{},
    /// The attributes an SGR that set no color turned on, such as a
    /// heading's own `ESC[1m` before its slot's escape. A restore writes
    /// them apart from the escapes, so after a live flip into a style
    /// without them they stay on, as they do in the text.
    set_apart: Attributes = .{},
    /// The order of the escapes that set the colors, which a restore that
    /// writes both whole keeps.
    color_order: enum { background_first, foreground_first } = .background_first,

    pub fn isActive(self: SgrState) bool {
        inline for (attribute_opens) |attribute| {
            if (@field(self, attribute[0])) return true;
        }
        return self.fg != .none or self.bg.isSet();
    }

    /// Applies `seq`, a whole escape. Any escape but an SGR changes nothing.
    pub fn apply(self: *SgrState, seq: []const u8) void {
        const body = sgrBody(seq) orelse return;
        const changes = self.applyParameters(body);
        const sets_color = changes.foreground == .set or changes.background == .set;
        inline for (attribute_opens) |attribute| {
            const name = attribute[0];
            if (!@field(self, name)) {
                @field(self.set_apart, name) = false;
            } else if (!sets_color and @field(changes.attributes_on, name)) {
                @field(self.set_apart, name) = true;
            }
        }
        switch (changes.foreground) {
            .kept, .ended => {},
            .set => |parameters| {
                self.setForeground(parameters, seq);
                self.color_order = .background_first;
            },
        }
        switch (changes.background) {
            .kept, .ended => {},
            .set => |parameters| {
                _ = self.bg.set(parameters, seq);
                self.color_order = if (changes.foreground == .set) .background_first else .foreground_first;
            },
        }
    }

    /// What an SGR did to a color: left it, ended it, or set it to its own
    /// color parameters.
    const ColorChange = union(enum) {
        kept,
        ended,
        set: []const u8,

        /// The color parameters after this change to `current`.
        fn after(change: ColorChange, current: []const u8) []const u8 {
            return switch (change) {
                .kept => current,
                .ended => "",
                .set => |parameters| parameters,
            };
        }
    };

    const ColorChanges = struct {
        foreground: ColorChange = .kept,
        background: ColorChange = .kept,
        /// Whether a parameter after the last reset has an effect the
        /// tracker does not keep, such as overline or an underline color.
        unmodeled: bool = false,
        /// The attributes a parameter after the last reset turned on.
        attributes_on: Attributes = .{},
    };

    /// Applies `body`, an SGR's parameters, to the attributes and returns
    /// what it did to the colors, whose new values the caller tracks.
    fn applyParameters(self: *SgrState, body: []const u8) ColorChanges {
        // A color keeps only its own parameters, so restoring it never turns
        // on an attribute the same SGR set and a later one ended.
        var changes: ColorChanges = .{};
        var params = std.mem.splitScalar(u8, body, ';');
        while (params.next()) |param| {
            if (std.mem.findScalar(u8, param, ':') != null) {
                self.applySubparameters(param, &changes);
                continue;
            }
            const value = sgrParameterValue(param);
            switch (value) {
                0 => {
                    self.* = .{};
                    changes = .{ .foreground = .ended, .background = .ended };
                },
                1 => self.turnOn("bold", &changes),
                2 => self.turnOn("dim", &changes),
                3 => self.turnOn("italic", &changes),
                4 => self.turnOn("underline", &changes),
                5 => self.turnOn("blink", &changes),
                7 => self.turnOn("reverse", &changes),
                8 => self.turnOn("conceal", &changes),
                9 => self.turnOn("strike", &changes),
                22 => {
                    self.turnOff("bold");
                    self.turnOff("dim");
                },
                23 => self.turnOff("italic"),
                24 => self.turnOff("underline"),
                25 => self.turnOff("blink"),
                27 => self.turnOff("reverse"),
                28 => self.turnOff("conceal"),
                29 => self.turnOff("strike"),
                30...37, 90...97 => self.setColor(38, param, &changes),
                39 => {
                    self.fg = .none;
                    changes.foreground = .ended;
                },
                40...47, 100...107 => self.setColor(48, param, &changes),
                49 => {
                    self.bg = .{};
                    changes.background = .ended;
                },
                38, 48, 58 => {
                    // `38;5;N` and `38;2;R;G;B` take their operands when that
                    // many follow; any other form is the introducer alone,
                    // which sets no color, and the parameters after it count
                    // on their own (`vt_emulator.Grid.extendedColorAt`).
                    const operands = shared_theme.semicolonColorOperands(params.rest());
                    if (operands == 0) continue;
                    var color = param;
                    for (0..operands) |_| {
                        const operand = params.next().?;
                        color = body[@intFromPtr(param.ptr) - @intFromPtr(body.ptr) .. @intFromPtr(operand.ptr) - @intFromPtr(body.ptr) + operand.len];
                    }
                    self.setColor(value, color, &changes);
                },
                else => changes.unmodeled = true,
            }
        }
        return changes;
    }

    /// Applies `param`, one parameter with colon subparameters, as tmux 3.6
    /// reads one (`shared_theme.colonParameter`). A form it reads as nothing
    /// changes nothing, so a terminal that ignores it and the restore agree.
    fn applySubparameters(self: *SgrState, param: []const u8, changes: *ColorChanges) void {
        switch (shared_theme.colonParameter(param)) {
            .nothing => {},
            .underline_off => self.turnOff("underline"),
            .underline_on => self.turnOn("underline", changes),
            .foreground => self.setColor(38, param, changes),
            .background => self.setColor(48, param, changes),
            .underline_color => self.setColor(58, param, changes),
        }
    }

    fn turnOn(self: *SgrState, comptime name: []const u8, changes: *ColorChanges) void {
        @field(self, name) = true;
        @field(changes.attributes_on, name) = true;
    }

    /// Turns attribute `name` off. It is no longer set apart from a color
    /// (`set_apart`), so an SGR that sets a color and turns it on again
    /// sets it with that color.
    fn turnOff(self: *SgrState, comptime name: []const u8) void {
        @field(self, name) = false;
        @field(self.ended_since_foreground, name) = true;
        @field(self.set_apart, name) = false;
    }

    /// A 58 underline color is not tracked, only noted as unmodeled.
    fn setColor(self: *SgrState, introducer: u32, parameters: []const u8, changes: *ColorChanges) void {
        switch (introducer) {
            38 => {
                changes.foreground = .{ .set = parameters };
                self.ended_since_foreground = .{};
            },
            48 => changes.background = .{ .set = parameters },
            else => changes.unmodeled = true,
        }
    }

    /// Tracks `sequence` as inline code or the link when it is that slot's
    /// escape, or when it sets only that slot's color and is no other slot's
    /// escape. A style that shares the color but sets more, such as a
    /// heading's `ESC[1;38;5;141m`, keeps its own escape, so a collapsed
    /// restore log writes it whole and a flip retints it as itself
    /// (`theme_retint.tokens`).
    fn setForeground(self: *SgrState, parameters: []const u8, sequence: []const u8) void {
        const theme = shared_theme.current();
        self.slot_whole = true;
        if (std.mem.eql(u8, sequence, theme.inline_code_open)) {
            self.fg = .inline_code;
            return;
        }
        if (std.mem.eql(u8, sequence, theme.link_style)) {
            self.fg = .link;
            return;
        }
        self.slot_whole = false;
        if (setsOnlyForeground(sequence) and !shared_theme.hasSlotEscape(theme, sequence)) {
            if (std.mem.eql(u8, parameters, readSlot(theme.inline_code_open).foreground)) {
                self.fg = .inline_code;
                return;
            }
            if (std.mem.eql(u8, parameters, readSlot(theme.link_style).foreground)) {
                self.fg = .link;
                return;
            }
        }
        self.fg = if (self.fg_color.set(parameters, sequence)) .other else .none;
    }

    /// Whether `sequence`, read alone, sets a foreground and nothing else:
    /// no attribute, no background, and no parameter the tracker does not
    /// keep. A reset or an off code before the color sets nothing.
    fn setsOnlyForeground(sequence: []const u8) bool {
        const read = readSlot(sequence);
        return read.foreground.len > 0 and !read.attributes.isActive() and read.background.len == 0 and !read.unmodeled;
    }

    /// Writes the opens of the active styles into `buf`, sized with
    /// `max_opens_bytes`, and returns the bytes written. An open that does
    /// not fit is left out rather than cut, so a frame never holds a partial
    /// escape.
    pub fn writeOpens(self: SgrState, buf: []u8) usize {
        var n: usize = 0;
        inline for (attribute_opens) |attribute| {
            if (@field(self, attribute[0])) appendOpen(buf, &n, attribute[1]);
        }
        switch (self.fg) {
            .none => {},
            .inline_code => n += self.writeSlotOpens(shared_theme.current().inline_code_open, buf[n..]),
            .link => n += self.writeSlotOpens(shared_theme.current().link_style, buf[n..]),
            .other => appendOpen(buf, &n, self.fg_color.open()),
        }
        appendOpen(buf, &n, self.bg.open());
        return n;
    }

    /// The off code of each attribute, with the attributes it ends.
    const attribute_closes = .{
        .{ "\x1b[22m", .{ "bold", "dim" } },
        .{ "\x1b[23m", .{"italic"} },
        .{ "\x1b[24m", .{"underline"} },
        .{ "\x1b[25m", .{"blink"} },
        .{ "\x1b[27m", .{"reverse"} },
        .{ "\x1b[28m", .{"conceal"} },
        .{ "\x1b[29m", .{"strike"} },
    };

    /// Writes into `buf` a short text that leaves this state on a reset row,
    /// in place of the text it came from (`RestoreLog.collapse`), and
    /// returns the bytes written. It writes each color's whole escape, so a
    /// live flip retints it as it retints that text, and off codes, which no
    /// theme owns, for what the escapes set and the state has not
    /// (`tests/tla/assistant_stream/RestoreReplay.tla` `Collapse`). When that
    /// text leaves another state or does not fit, it writes the opens alone
    /// (`writeOpens`).
    fn writeRestore(self: *const SgrState, buf: []u8) usize {
        var out: std.Io.Writer = .fixed(buf);
        self.writeWholeRestore(&out) catch {
            debug_trace.logf("pacer", "restore_whole_escape_dropped limit={d} reason=too_long fallback=split_opens", .{buf.len});
            return self.writeOpens(buf);
        };
        const written = out.buffered();
        if (!stateAfter(written).restoresAs(self.*)) {
            debug_trace.logf("pacer", "restore_whole_escape_dropped bytes={d} reason=state_differs fallback=split_opens", .{written.len});
            return self.writeOpens(buf);
        }
        return written.len;
    }

    /// The attributes come before the escapes, as the text opens an outer
    /// style before an inner one.
    fn writeWholeRestore(self: *const SgrState, out: *std.Io.Writer) std.Io.Writer.Error!void {
        var open_bufs: [2][max_opens_bytes]u8 = undefined;
        const foreground = self.colorEscape(.foreground, &open_bufs[0]);
        const background = self.colorEscape(.background, &open_bufs[1]);
        const escapes: [2][]const u8 = if (std.mem.eql(u8, foreground, background))
            .{ foreground, "" }
        else switch (self.color_order) {
            .foreground_first => .{ foreground, background },
            .background_first => .{ background, foreground },
        };
        var set_by_escapes: Attributes = .{};
        for (escapes) |escape| {
            const slot = readSlot(escape);
            inline for (attribute_opens) |attribute| {
                if (@field(slot.attributes, attribute[0])) @field(set_by_escapes, attribute[0]) = true;
            }
        }
        inline for (attribute_opens) |attribute| {
            const name = attribute[0];
            if (@field(self, name) and (@field(self.set_apart, name) or !@field(set_by_escapes, name))) try out.writeAll(attribute[1]);
        }
        for (escapes) |escape| try out.writeAll(escape);
        const drawn = stateAfter(out.buffered());
        var ended = drawn;
        inline for (attribute_closes) |close| {
            var extra = false;
            inline for (close[1]) |name| extra = extra or (@field(drawn, name) and !@field(self, name));
            if (extra) {
                try out.writeAll(close[0]);
                inline for (close[1]) |name| @field(ended, name) = false;
            }
        }
        inline for (attribute_opens) |attribute| {
            if (@field(self, attribute[0]) and !@field(ended, attribute[0])) try out.writeAll(attribute[1]);
        }
        if (drawn.fg != .none and self.fg == .none) try out.writeAll("\x1b[39m");
        if (drawn.bg.isSet() and !self.bg.isSet()) try out.writeAll("\x1b[49m");
    }

    /// The escape that set `channel`'s color, when the tracker kept it and
    /// it sets nothing the tracker does not keep: for the foreground, the
    /// active theme's escape for a slot the text opened whole. Else the
    /// color's open, written into `buf` when it is a slot's. Empty for no
    /// color. The slice points into `self`, the active theme, or `buf`.
    fn colorEscape(self: *const SgrState, channel: enum { foreground, background }, buf: *[max_opens_bytes]u8) []const u8 {
        const escape = switch (channel) {
            .background => self.bg.escape(),
            .foreground => switch (self.fg) {
                .none => return "",
                .inline_code => if (self.slot_whole) shared_theme.current().inline_code_open else "",
                .link => if (self.slot_whole) shared_theme.current().link_style else "",
                .other => self.fg_color.escape(),
            },
        };
        if (escape.len > 0 and !readSlot(escape).unmodeled) return escape;
        return switch (channel) {
            .background => self.bg.open(),
            .foreground => switch (self.fg) {
                .none => "",
                .inline_code => buf[0..self.writeSlotOpens(shared_theme.current().inline_code_open, buf)],
                .link => buf[0..self.writeSlotOpens(shared_theme.current().link_style, buf)],
                .other => self.fg_color.open(),
            },
        };
    }

    /// Whether `other` restores as this state does: it writes the same
    /// opens and opens the same gate (`emitLen`).
    fn restoresAs(self: SgrState, other: SgrState) bool {
        var mine: [max_opens_bytes]u8 = undefined;
        var theirs: [max_opens_bytes]u8 = undefined;
        return self.isActive() == other.isActive() and std.mem.eql(u8, mine[0..self.writeOpens(&mine)], theirs[0..other.writeOpens(&theirs)]);
    }

    /// Writes the active theme's `style` for the tracked slot: its color,
    /// and first, when the text opened the slot's whole escape, the
    /// attributes it sets that are not open and that the text did not end
    /// since. So an attribute-only slot still restores, and an attribute the
    /// text ended stays off. The background restores as the text's own (`bg`).
    fn writeSlotOpens(self: SgrState, style: []const u8, buf: []u8) usize {
        const slot = readSlot(style);
        var open: [shared_theme.max_restorable_open_bytes]u8 = undefined;
        const color = if (slot.foreground.len == 0) "" else std.mem.print(&open, "\x1b[{s}m", .{slot.foreground}) catch "";
        if (!self.slot_whole) {
            var n: usize = 0;
            appendOpen(buf, &n, color);
            return n;
        }
        var missing: SgrState = .{};
        inline for (attribute_opens) |attribute| {
            const name = attribute[0];
            @field(missing, name) = @field(slot.attributes, name) and !@field(self, name) and !@field(self.ended_since_foreground, name);
        }
        var n = missing.writeOpens(buf);
        appendOpen(buf, &n, color);
        return n;
    }

    /// What a theme slot's escapes set: its attributes, and the parameters
    /// of its foreground and background colors, `38;5;141` for the
    /// foreground of `ESC[1;38;5;141m`, empty for a color it does not set.
    const Slot = struct { attributes: SgrState = .{}, foreground: []const u8 = "", background: []const u8 = "", unmodeled: bool = false };

    /// What `style`, a theme slot's escapes, sets, read as `apply` reads
    /// them. All empty when one of its escapes is no SGR. The color
    /// parameters point into `style`.
    fn readSlot(style: []const u8) Slot {
        var slot: Slot = .{};
        var index: usize = 0;
        while (index < style.len) {
            const end = (std.mem.findScalarPos(u8, style, index, 'm') orelse return .{}) + 1;
            const body = sgrBody(style[index..end]) orelse return .{};
            const changes = slot.attributes.applyParameters(body);
            slot.foreground = changes.foreground.after(slot.foreground);
            slot.background = changes.background.after(slot.background);
            slot.unmodeled = slot.unmodeled or changes.unmodeled;
            index = end;
        }
        return slot;
    }

    fn appendOpen(dst: []u8, pos: *usize, src: []const u8) void {
        if (pos.* + src.len <= dst.len) {
            @memcpy(dst[pos.* .. pos.* + src.len], src);
            pos.* += src.len;
        }
    }
};

/// The parameters of `seq` when it is a complete SGR, as the terminal engine
/// and `sgrEndsStyles` read one: only digits and separators, so a private
/// marker, such as `ESC[>4;0m`, or any other byte makes it none.
fn sgrBody(seq: []const u8) ?[]const u8 {
    if (seq.len < 3 or seq[0] != 0x1b or seq[1] != '[' or seq[seq.len - 1] != 'm') return null;
    const body = seq[2 .. seq.len - 1];
    for (body) |byte| switch (byte) {
        '0'...'9', ';', ':' => {},
        else => return null,
    };
    return body;
}

/// Every SGR the shown part of a paced reply drew since its last full reset,
/// in order, with a newline where a line ended. The restore after a tick
/// writes them again, so the terminal comes back to the state the shown text
/// left, and a live theme flip retints them as text with the transcript's
/// own rule (`theme_retint.Retint`), so the restore draws what the retinted
/// text draws (`tests/tla/assistant_stream/RestoreReplay.tla`
/// `RestoreMatchesRetint`). A span stack would not do: fx draws an outer
/// color again after an inner span, and ends bold with a plain `ESC[22m`.
const RestoreLog = struct {
    pub const max_bytes: usize = 256;

    bytes: [max_bytes]u8 = undefined,
    len: usize = 0,
    /// The log passed `max_bytes` since the last reset and began again with
    /// the state's restore (`SgrState.writeRestore`), which holds each
    /// color's whole escape, as the text did, so the transcript's retint
    /// and a live flip map it as they map the text.
    collapsed: bool = false,
    /// Where the SGRs after the last collapse start in `bytes`, past the
    /// collapse's restore.
    after_collapse: usize = 0,
    /// What each flip that `endsPlainAfterAnyFlip` reads leaves after the
    /// SGRs that the collapses since the last reset dropped. A line end
    /// reads on from there over the SGRs after them, so it reads the text,
    /// whatever form the collapse's restore has (FXC-4409). Read only while
    /// `collapsed`.
    dropped: DroppedFlips = .{},

    /// One flip's pass over a log's SGRs, as `theme_retint.Retint` rewrites
    /// them: the spans its close pairing holds open, and the style its
    /// rewrite leaves.
    const FlipPass = struct {
        retint: theme_retint.Retint = .{},
        sgr: SgrState = .{},

        /// Reads `bytes` on from where the pass is. False when their
        /// rewrite does not fit, which each check reads as a flip that
        /// leaves a style on.
        fn feed(self: *FlipPass, bytes: []const u8, map: []const theme_retint.Token) bool {
            var buf: [max_retinted_bytes]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            _ = self.retint.feed(&out, bytes, map) catch return false;
            applyEscapes(&self.sgr, out.buffered());
            return true;
        }
    };

    /// The most slots whose passes a collapse keeps.
    const max_dropped_slots = 8;

    /// The most bytes of plain closes that a collapse holds for its passes
    /// to read with the SGRs after it: a slot's whole close takes 20.
    const max_carry_bytes = 64;

    /// The passes of the flips `endsPlainAfterAnyFlip` reads over the SGRs
    /// that a log's collapses dropped.
    const DroppedFlips = struct {
        /// The flip of every slot to nothing.
        nothing: FlipPass = .{},
        /// For each slot the dropped SGRs held, by its escape's hash, the
        /// flip of that slot to `theme_retint.fullest_open` and the others
        /// to nothing. For a slot they did not hold, that flip leaves what
        /// `nothing` leaves.
        slot_hashes: [max_dropped_slots]u64 = undefined,
        slots: [max_dropped_slots]FlipPass = undefined,
        slot_count: usize = 0,
        /// The run of plain closes that the dropped SGRs end with, which no
        /// pass read yet: a close the retint pairs is such a run, so it can
        /// go on in the SGRs after the collapse, and the passes read it
        /// with them.
        carry: [max_carry_bytes]u8 = undefined,
        carry_len: usize = 0,
        /// The passes hold every such flip: the dropped SGRs held at most
        /// `max_dropped_slots` slots and ended with at most
        /// `max_carry_bytes` of plain closes, and no live flip came after
        /// them.
        known: bool = true,

        fn slotPass(self: *const DroppedFlips, hash: u64) ?*const FlipPass {
            for (self.slot_hashes[0..self.slot_count], self.slots[0..self.slot_count]) |slot_hash, *pass| {
                if (slot_hash == hash) return pass;
            }
            return null;
        }
    };

    fn clear(self: *RestoreLog) void {
        self.len = 0;
        self.collapsed = false;
        self.after_collapse = 0;
    }

    /// Notes one SGR the shown text drew. `state` is the SGR state after
    /// it, which a log that would pass `max_bytes` collapses to.
    fn noteEscape(self: *RestoreLog, escape: []const u8, state: SgrState) void {
        switch (theme_retint.resetOf(escape)) {
            .none => {},
            .reset_only => {
                self.clear();
                return;
            },
            .reset_then_sets => self.clear(),
        }
        if (self.len + escape.len > max_bytes) {
            self.dropFlips(escape);
            self.collapse(state, "limit");
            return;
        }
        @memcpy(self.bytes[self.len..][0..escape.len], escape);
        self.len += escape.len;
    }

    /// Notes that the shown text ended a line, which ends every span for
    /// the retint's close pairing (`theme_retint.Retint`) but not for the
    /// terminal. A line that ends with no style on after any live flip
    /// leaves the terminal nothing to draw again, so the log drops what came
    /// before it, and a restore inside the next line's marker holds only
    /// that line's own SGRs, which the reply wrap reads back exactly
    /// (FXC-4335).
    fn noteLineEnd(self: *RestoreLog, state: SgrState) void {
        if (!state.isActive() and self.endsPlainAfterAnyFlip()) {
            self.clear();
            return;
        }
        if (self.len == 0 or self.bytes[self.len - 1] == '\n') return;
        if (self.len == max_bytes) {
            self.dropFlips("");
            self.collapse(state, "limit");
        }
        self.bytes[self.len] = '\n';
        self.len += 1;
    }

    /// Whether the log's text, which ends with no style on, still does
    /// after any live flip from the active theme. The log holds every SGR
    /// since the last point that does, also the lines a flip leaves a style
    /// on; after a collapse, `dropped` holds where the flips left the SGRs
    /// it dropped. A flip changes only the slots' opens and the closes the
    /// retint pairs with them, and each new close ends what its new open
    /// set, and at least `ESC[39m`. So a style that a flip leaves on is one
    /// that the flip to opens that set nothing leaves on, or one that a
    /// slot's new open set and no close after it ends, which the flip of
    /// that slot to `theme_retint.fullest_open` and of the others to
    /// nothing leaves on as well (FXC-4409).
    fn endsPlainAfterAnyFlip(self: *const RestoreLog) bool {
        if (self.collapsed and !self.dropped.known) return false;
        var input_buf: [max_carry_bytes + max_bytes]u8 = undefined;
        const text = self.passInput(&input_buf, "") orelse return false;
        var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const map = theme_retint.slotsToNothing(shared_theme.current(), &token_buf);
        var nothing = self.passBefore(null);
        if (!nothing.feed(text, map) or nothing.sgr.isActive()) return false;
        for (map) |*token| {
            const hash = std.hash.Wyhash.hash(0, token.from);
            const dropped = self.collapsed and self.dropped.slotPass(hash) != null;
            if (!dropped and std.mem.find(u8, text, token.from) == null) continue;
            token.to = theme_retint.fullest_open;
            defer token.to = "";
            var pass = self.passBefore(hash);
            if (!pass.feed(text, map) or pass.sgr.isActive()) return false;
        }
        return true;
    }

    /// Where a flip's pass over the log's text starts: no style, or, after
    /// a collapse, where that flip left the SGRs the collapse dropped.
    /// `slot_hash` names the slot that flips to `fullest_open`, or is null
    /// for the flip of every slot to nothing.
    fn passBefore(self: *const RestoreLog, slot_hash: ?u64) FlipPass {
        if (!self.collapsed) return .{};
        const hash = slot_hash orelse return self.dropped.nothing;
        return (self.dropped.slotPass(hash) orelse &self.dropped.nothing).*;
    }

    /// Takes into `dropped` where each flip that `endsPlainAfterAnyFlip`
    /// reads leaves the SGRs that a collapse drops: the log's text, and
    /// `pending`, an SGR the log has no room for.
    fn dropFlips(self: *RestoreLog, pending: []const u8) void {
        if (self.collapsed and !self.dropped.known) return;
        var input_buf: [max_carry_bytes + 2 * max_bytes]u8 = undefined;
        const input = self.passInput(&input_buf, pending) orelse return self.forgetDroppedFlips("too_long");
        const read_end = plainCloseRunStart(input);
        if (input.len - read_end > max_carry_bytes) return self.forgetDroppedFlips("closes");
        const read = input[0..read_end];
        var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const map = theme_retint.slotsToNothing(shared_theme.current(), &token_buf);
        var next: DroppedFlips = .{ .nothing = self.passBefore(null) };
        if (!next.nothing.feed(read, map)) return self.forgetDroppedFlips("too_long");
        for (map) |*token| {
            const hash = std.hash.Wyhash.hash(0, token.from);
            const dropped_before = self.collapsed and self.dropped.slotPass(hash) != null;
            if (!dropped_before and std.mem.find(u8, input, token.from) == null) continue;
            if (next.slot_count == max_dropped_slots) return self.forgetDroppedFlips("slots");
            token.to = theme_retint.fullest_open;
            defer token.to = "";
            var pass = self.passBefore(hash);
            if (!pass.feed(read, map)) return self.forgetDroppedFlips("too_long");
            next.slot_hashes[next.slot_count] = hash;
            next.slots[next.slot_count] = pass;
            next.slot_count += 1;
        }
        next.carry_len = input.len - read_end;
        @memcpy(next.carry[0..next.carry_len], input[read_end..]);
        self.dropped = next;
    }

    /// What the flips' passes read next, written into `buf`: after a
    /// collapse, the plain closes it held, then the log's text past its
    /// restore, then `pending`. Null when they do not fit.
    fn passInput(self: *const RestoreLog, buf: []u8, pending: []const u8) ?[]const u8 {
        const carry = if (self.collapsed) self.dropped.carry[0..self.dropped.carry_len] else "";
        const text = self.bytes[self.after_collapse..self.len];
        const len = carry.len + text.len + pending.len;
        if (len > buf.len) return null;
        @memcpy(buf[0..carry.len], carry);
        @memcpy(buf[carry.len..][0..text.len], text);
        @memcpy(buf[carry.len + text.len ..][0..pending.len], pending);
        return buf[0..len];
    }

    /// Where the run of plain closes that `sgrs` ends with starts. Each
    /// close the retint pairs is such a run, so none that starts before it
    /// reaches into it.
    fn plainCloseRunStart(sgrs: []const u8) usize {
        var run_start: usize = 0;
        var index: usize = 0;
        while (index < sgrs.len) {
            if (sgrs[index] != 0x1b) {
                index += 1;
                run_start = index;
                continue;
            }
            const end = display_width.ansiSequenceEnd(sgrs, index);
            if (!shared_theme.isPlainClose(sgrs[index..end])) run_start = end;
            index = @max(end, index + 1);
        }
        return run_start;
    }

    /// The collapsed log no longer tells what a flip leaves, so its line
    /// ends keep it until a reset.
    fn forgetDroppedFlips(self: *RestoreLog, reason: []const u8) void {
        debug_trace.logf("pacer", "restore log flips unknown reason={s}", .{reason});
        self.dropped.known = false;
    }

    /// The most bytes a pass's rewrite of what it reads (`passInput`) writes:
    /// each escape it rewrites, of at least 4 bytes, becomes at most
    /// `fullest_open` or its close, of 20 bytes each.
    const max_retinted_bytes = 5 * (max_carry_bytes + 2 * max_bytes);

    /// Begins the log again with `state`'s restore.
    fn collapse(self: *RestoreLog, state: SgrState, reason: []const u8) void {
        debug_trace.logf("pacer", "restore log collapsed bytes={d} reason={s}", .{ self.len, reason });
        self.len = state.writeRestore(&self.bytes);
        self.after_collapse = self.len;
        self.collapsed = true;
    }

    /// Writes the logged SGRs without the line ends. Returns the bytes
    /// written; `buf` holds at least `max_bytes`.
    fn writeRestore(self: *const RestoreLog, buf: []u8) usize {
        var n: usize = 0;
        for (self.bytes[0..self.len]) |byte| {
            if (byte == '\n') continue;
            buf[n] = byte;
            n += 1;
        }
        return n;
    }

    /// Takes `retinted`, the log's text rewritten for a live flip, and
    /// makes `sgr`, the tracked state, the state that text leaves, so the
    /// gate on the restore (`emitLen`) and a later collapse read what the
    /// restore draws. A collapsed log is retinted as text too: it holds
    /// each color's whole escape (`SgrState.writeRestore`), so the restore
    /// and the tail's closes, which pair with the retinted log's spans,
    /// read one rule. A retinted log longer than `max_bytes` collapses to
    /// the state it leaves.
    fn retint(self: *RestoreLog, retinted: []const u8, sgr: *SgrState) void {
        sgr.* = stateAfter(retinted);
        // The passes of a collapse read flips from the theme before this
        // one, and the retinted text is not in the log for `dropFlips` to
        // read, so such a log stays until a reset.
        if (self.collapsed or retinted.len > max_bytes) {
            self.forgetDroppedFlips("flip");
            self.after_collapse = 0;
        }
        if (retinted.len > max_bytes) {
            self.collapse(sgr.*, "retint");
            return;
        }
        @memcpy(self.bytes[0..retinted.len], retinted);
        self.len = retinted.len;
    }
};

/// The most bytes a restore after a tick holds after its reset, past which
/// its log collapses to the state it leaves (`RestoreLog`).
pub const max_restore_bytes = RestoreLog.max_bytes;

/// The SGR state that every SGR in `bytes` leaves, read from no style.
fn stateAfter(bytes: []const u8) SgrState {
    var state: SgrState = .{};
    applyEscapes(&state, bytes);
    return state;
}

/// Applies every SGR in `bytes` to `state`, in order.
fn applyEscapes(state: *SgrState, bytes: []const u8) void {
    var index: usize = 0;
    while (std.mem.findScalarPos(u8, bytes, index, 0x1b)) |start| {
        const end = display_width.ansiSequenceEnd(bytes, start);
        state.apply(bytes[start..end]);
        index = @max(end, start + 1);
    }
}

pub const AssistantPacer = struct {
    pending: std.ArrayList(u8) = .empty,
    deferred_presentation: ?DeferredPresentation = null,
    deferred_started_ns: ?i128 = null,
    /// Calls whose Ctrl+O lines wait for the text before them, which is still
    /// pending. Owned; written once that text is shown, before a deferred
    /// finish.
    held_calls: std.ArrayList(types.ModelCallRecord) = .empty,
    /// Tracks which SGR attributes the terminal should have active at the
    /// start of the next emit. Other frame-work (footer, body renders)
    /// between ticks can emit their own `\x1b[0m`, so state is restored
    /// by prefixing each emit with `\x1b[0m` + the active opens.
    sgr: SgrState = .{},
    restore_log: RestoreLog = .{},
    /// Bytes ever enqueued into `pending`, and bytes that have left it. Always
    /// `pending.len == enqueued_bytes - released_bytes`.
    enqueued_bytes: u64 = 0,
    released_bytes: u64 = 0,
    tail_slots: std.ArrayList(TailSlot) = .empty,
    last_reveal_ns: ?i128 = null,
    last_tick_ns: ?i128 = null,
    rate_samples: std.ArrayList(RateSample) = .empty,
    arrived_tail_steps: usize = 0,
    /// Word pieces of the live tail on screen. The next chunk's text starts
    /// with them, so they show again at once, never typed twice.
    tail_words_shown: usize = 0,
    prev_word_backlog: usize = 0,
    /// When the word backlog's words arrived, oldest first, while no tail
    /// slot paces the reply, so a word waits no longer than a slot does
    /// (`reveal_age_cap_ns`).
    word_arrivals: [max_word_arrivals]WordArrival = undefined,
    word_arrival_count: usize = 0,

    pub fn deinit(self: *AssistantPacer, alloc: Allocator) void {
        self.pending.deinit(alloc);
        if (self.tail_slots.items.len > 0) {
            const last = self.tail_slots.items[self.tail_slots.items.len - 1];
            debug_trace.logf(
                "pacer",
                "tail slot dropped kind=tail_slot size={d} reason=deinit tail_id={d}",
                .{ self.tail_slots.items.len, last.id },
            );
        }
        self.tail_slots.deinit(alloc);
        self.rate_samples.deinit(alloc);
        self.dropHeldModelCalls(alloc, "deinit");
        self.held_calls.deinit(alloc);
        if (self.deferred_presentation != null) {
            debug_trace.logf(
                "pacer",
                "deferred presentation dropped kind=deferred_presentation size=1 reason=deinit",
                .{},
            );
            self.deferred_presentation = null;
        }
        self.deferred_started_ns = null;
    }

    /// A tail waits for its bytes to leave `pending`; a hidden agent with one must still be visited.
    pub fn hasTail(self: *const AssistantPacer) bool {
        return self.tail_slots.items.len > 0;
    }

    pub fn hasPendingText(self: *const AssistantPacer) bool {
        return self.pending.items.len > 0;
    }

    pub fn hasPending(self: *const AssistantPacer) bool {
        return self.pending.items.len > 0 or self.tail_slots.items.len > 0 or self.deferred_presentation != null or self.held_calls.items.len > 0;
    }

    /// Whether a boundary, such as a tool row, waits for the reveal. It waits
    /// only while the newest step arrived less than one reveal window ago;
    /// older steps may all show at once (`tests/tla/assistant_stream/StreamTail.tla`
    /// `SmoothReveal`, `BoundedStall`). Text after the newest step has no
    /// arrival time of its own, so a word in it is waited for; a line break
    /// or a style change has nothing to reveal.
    pub fn boundaryWaits(self: *const AssistantPacer, now_ns: i128) bool {
        const newest = if (self.tail_slots.items.len > 0)
            self.tail_slots.items[self.tail_slots.items.len - 1]
        else
            return self.pending.items.len > 0;
        if (holdsVisibleText(self.textAfterNewestStep(newest))) return true;
        const arrived_ns = newest.arrived_ns orelse return true;
        return now_ns - arrived_ns < reveal_drain_window_ns;
    }

    fn textAfterNewestStep(self: *const AssistantPacer, newest: TailSlot) []const u8 {
        const after_bytes: usize = @intCast(self.enqueued_bytes -| newest.released_target);
        return self.pending.items[self.pending.items.len -| after_bytes..];
    }

    /// Holds a call's Ctrl+O line while the text before it is still pending,
    /// so writing the line never shows that text early. Returns false when
    /// nothing is pending and the caller writes the line now.
    pub fn holdModelCall(self: *AssistantPacer, alloc: Allocator, record: types.ModelCallRecord) !bool {
        if (self.pending.items.len == 0 and self.tail_slots.items.len == 0) return false;
        const owned = try types.dupeModelCallRecord(alloc, record);
        self.held_calls.append(alloc, owned) catch |err| {
            types.freeModelCallRecordStrings(alloc, owned);
            return err;
        };
        return true;
    }

    pub fn hasCompletedAssistantPresentationTail(self: *const AssistantPacer) bool {
        const deferred = self.deferred_presentation orelse return false;
        return deferred.terminal_outcome != null and
            deferred.terminal_outcome.? == .completed and
            deferred.summary != null and
            deferred.is_assistant;
    }

    pub fn completedAssistantPresentationTokenProgress(self: *const AssistantPacer) ?types.TurnTokenProgress {
        if (!self.hasCompletedAssistantPresentationTail()) return null;
        const deferred = self.deferred_presentation.?;
        return deferred.token_progress orelse deferred.summary.?.token_progress;
    }

    pub fn completedAssistantPresentationStartedMs(self: *const AssistantPacer) ?i64 {
        if (!self.hasCompletedAssistantPresentationTail()) return null;
        return self.deferred_presentation.?.turn_started_ms;
    }

    pub fn attachDeferredStreamMetrics(
        self: *AssistantPacer,
        turn_started_ms: i64,
        token_progress: types.TurnTokenProgress,
    ) void {
        const deferred = &(self.deferred_presentation orelse return);
        if (deferred.turn_started_ms == null and turn_started_ms > 0) {
            deferred.turn_started_ms = turn_started_ms;
        }
        if (deferred.token_progress == null) {
            deferred.token_progress = token_progress;
        }
    }

    pub fn enqueue(self: *AssistantPacer, alloc: Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        try self.pending.appendSlice(alloc, text);
        self.enqueued_bytes += text.len;
    }

    /// The tail is due once every byte enqueued before this call has left
    /// `pending`. Appends to the bounded tail FIFO, dropping the oldest on overflow.
    /// A test chunk that adds one word: its tail holds what the screen shows
    /// after its text, and one word more.
    fn setTail(self: *AssistantPacer, alloc: Allocator, tail_id: u64) !void {
        const text_offset: usize = @intCast(@min(self.textStartOfNextChunk() - self.released_bytes, self.pending.items.len));
        const text_words = countPendingWords(self.pending.items[text_offset..]);
        try self.appendChunk(alloc, tail_id, self.last_tick_ns, (self.wordsOnScreenBeforeNextChunk() -| text_words) + 1);
    }

    /// A model chunk's tail, after the text enqueued with it.
    pub fn setTailAt(self: *AssistantPacer, alloc: Allocator, tail_id: u64, arrived_ns: i128, shape: TailShape) !void {
        if (shape.bytes >= max_cut_tail_bytes) {
            const step: TailSlot = .{ .id = tail_id, .released_target = self.enqueued_bytes, .arrived_ns = arrived_ns, .chunk_words = shape.words };
            return self.queueStep(alloc, step, .adds_words);
        }
        try self.appendChunk(alloc, tail_id, arrived_ns, shape.words);
    }

    /// Splits a chunk into word steps, so the screen reveals it a few words
    /// per frame. The words the screen shows already, from the tail before
    /// it, form the first step, so a line never types itself twice; each
    /// other word of its text is a step that clears the tail; each new word
    /// of its tail is a step that shows the tail cut after it; the last step
    /// shows the whole tail (`tests/tla/assistant_stream/StreamTail.tla`
    /// `design_chunked`). A step that shows no word its step before it does
    /// not show takes that step's place in the queue, so it costs no frame.
    /// A chunk of more than `max_steps_per_chunk` word steps groups them
    /// evenly into that many.
    fn appendChunk(self: *AssistantPacer, alloc: Allocator, tail_id: u64, arrived_ns: ?i128, words: usize) !void {
        const text_start = self.textStartOfNextChunk();
        const text_offset: usize = @intCast(@min(text_start - self.released_bytes, self.pending.items.len));
        const text = self.pending.items[text_offset..];
        const shown_before = self.wordsOnScreenBeforeNextChunk();
        const step: TailSlot = .{ .id = tail_id, .released_target = self.enqueued_bytes, .arrived_ns = arrived_ns, .chunk_words = words };
        const text_words = countPendingWords(text);
        const instant_words = @min(shown_before, text_words);
        const shown = shown_before -| text_words;
        const new_text_words = text_words - instant_words;
        // The last text word ends the chunk, so the last step shows it.
        const last_step_adds = new_text_words > 0 or words > shown;
        var text_end = prefixBytesForWords(text, instant_words);
        const instant_step = instant_words > 0 and !self.endsChunk(text_start + text_end);
        // With nothing queued to join, the step for the words shown already
        // is a step of the chunk's own, so it counts toward its groups.
        const instant_alone = instant_step and self.tail_slots.items.len == 0;
        var groups = StepGroups.init(@as(usize, @intFromBool(instant_alone)) + (new_text_words -| 1) + (words -| (shown + 1)) + @intFromBool(last_step_adds));

        if (instant_step and (!instant_alone or groups.closes())) {
            try self.queueStep(alloc, stepThrough(step, text_start + text_end, 0), .adds_none);
        }
        for (instant_words..text_words) |_| {
            text_end = display_width.nextWordPieceEndIgnoringAnsi(text, text_end);
            if (self.endsChunk(text_start + text_end)) break;
            if (groups.closes()) try self.queueStep(alloc, stepThrough(step, text_start + text_end, 0), .adds_words);
        }
        var cut = shown + 1;
        while (cut < words) : (cut += 1) {
            if (groups.closes()) try self.queueStep(alloc, stepThrough(step, self.enqueued_bytes, cut), .adds_words);
        }
        try self.queueStep(alloc, step, if (last_step_adds) .adds_words else .adds_none);
    }

    /// Splits `total` word steps into at most `max_steps_per_chunk` groups
    /// whose sizes differ by one at most; a step is queued where its group
    /// closes.
    const StepGroups = struct {
        total: usize,
        groups: usize,
        index: usize = 0,
        taken: usize = 0,

        fn init(total: usize) StepGroups {
            return .{ .total = total, .groups = @max(1, @min(total, max_steps_per_chunk)) };
        }

        fn closes(self: *StepGroups) bool {
            self.taken += 1;
            const size = self.total / self.groups + @intFromBool(self.index < self.total % self.groups);
            if (self.taken < size) return false;
            self.index += 1;
            self.taken = 0;
            return true;
        }
    };

    /// A text step that ends where the chunk ends adds nothing: the tail step
    /// after it shows the same text and more.
    fn endsChunk(self: *const AssistantPacer, released_target: u64) bool {
        return released_target >= self.enqueued_bytes;
    }

    const StepWords = enum { adds_words, adds_none };

    /// Queues a step. A step that adds no word replaces the step before it
    /// while that one still waits, and keeps its arrival, so the screen shows
    /// both in that step's frame (`StreamTail.tla` `RevealChunked` shows
    /// several steps whole in one reveal).
    fn queueStep(self: *AssistantPacer, alloc: Allocator, step: TailSlot, words: StepWords) !void {
        if (words == .adds_none and self.tail_slots.items.len > 0) {
            const last = &self.tail_slots.items[self.tail_slots.items.len - 1];
            var merged = step;
            merged.arrived_ns = last.arrived_ns orelse step.arrived_ns;
            last.* = merged;
            return;
        }
        try self.appendTailSlot(alloc, step);
    }

    fn stepThrough(step: TailSlot, released_target: u64, cut_words: usize) TailSlot {
        var through = step;
        through.released_target = released_target;
        through.cut_words = cut_words;
        return through;
    }

    fn textStartOfNextChunk(self: *const AssistantPacer) u64 {
        if (self.tail_slots.items.len == 0) return self.released_bytes;
        return @max(self.tail_slots.items[self.tail_slots.items.len - 1].released_target, self.released_bytes);
    }

    /// The tail words on screen once every queued step has shown.
    fn wordsOnScreenBeforeNextChunk(self: *const AssistantPacer) usize {
        if (self.tail_slots.items.len == 0) return self.tail_words_shown;
        return self.tail_slots.items[self.tail_slots.items.len - 1].chunk_words;
    }

    fn appendTailSlot(self: *AssistantPacer, alloc: Allocator, slot: TailSlot) !void {
        if (self.tail_slots.items.len >= max_tail_slots) {
            const oldest = self.tail_slots.orderedRemove(0);
            debug_trace.logf(
                "pacer",
                "tail slot dropped kind=tail_slot size=1 reason=queue_full tail_id={d} cap={d}",
                .{ oldest.id, max_tail_slots },
            );
        }
        try self.tail_slots.append(alloc, slot);
        self.arrived_tail_steps += 1;
        debug_trace.logf("pacer", "slot_queued backlog={d}", .{self.tail_slots.items.len});
    }

    /// Text with no step of its own reveals word by word too; the trace logs
    /// each new word as a queued step, as a step's words are
    /// (`tests/tla/drivers/assistant_stream/paced-trace.test.ts`).
    fn traceWordsQueued(self: *const AssistantPacer, arrived: usize) void {
        if (!debug_trace.isScopeEnabled("pacer")) return;
        for (0..arrived) |index| {
            debug_trace.logf("pacer", "slot_queued backlog={d}", .{self.prev_word_backlog + index + 1});
        }
    }

    fn stampUnstampedTailSlots(self: *AssistantPacer, now_ns: i128) void {
        for (self.tail_slots.items) |*slot| {
            if (slot.arrived_ns == null) slot.arrived_ns = now_ns;
        }
    }

    fn expiredTailSlotCount(self: *const AssistantPacer, now_ns: i128) usize {
        var count: usize = 0;
        for (self.tail_slots.items) |slot| {
            const arrived_ns = slot.arrived_ns orelse break;
            if (now_ns - arrived_ns >= reveal_age_cap_ns) {
                count += 1;
            } else {
                break;
            }
        }
        return count;
    }

    /// Makes `word_arrivals` hold `backlog` words: words that left the
    /// backlog by another way than a reveal leave from its front, and words
    /// that came arrived now. A word that finds the list full joins the
    /// newest arrival, whose older time makes it show sooner, never later.
    fn noteWordBacklog(self: *AssistantPacer, backlog: usize, now_ns: i128) void {
        var held: usize = 0;
        for (self.word_arrivals[0..self.word_arrival_count]) |arrival| held += arrival.words;
        if (held > backlog) {
            self.dropOldestWords(held - backlog);
        } else if (backlog > held) {
            if (self.word_arrival_count == max_word_arrivals) {
                self.word_arrivals[max_word_arrivals - 1].words += backlog - held;
            } else {
                self.word_arrivals[self.word_arrival_count] = .{ .words = backlog - held, .at_ns = now_ns };
                self.word_arrival_count += 1;
            }
        }
    }

    fn dropOldestWords(self: *AssistantPacer, count: usize) void {
        var left = count;
        var dropped: usize = 0;
        while (left > 0 and dropped < self.word_arrival_count) {
            const arrival = &self.word_arrivals[dropped];
            if (arrival.words > left) {
                arrival.words -= left;
                break;
            }
            left -= arrival.words;
            dropped += 1;
        }
        const kept = self.word_arrival_count - dropped;
        @memmove(self.word_arrivals[0..kept], self.word_arrivals[dropped..self.word_arrival_count]);
        self.word_arrival_count = kept;
    }

    fn expiredWordCount(self: *const AssistantPacer, now_ns: i128) usize {
        var count: usize = 0;
        for (self.word_arrivals[0..self.word_arrival_count]) |arrival| {
            if (now_ns - arrival.at_ns < reveal_age_cap_ns) break;
            count += arrival.words;
        }
        return count;
    }

    pub fn dropTail(self: *AssistantPacer) void {
        // The screen lets the tail go, so none of its words show.
        self.tail_words_shown = 0;
        if (self.tail_slots.items.len == 0) return;
        const last = self.tail_slots.items[self.tail_slots.items.len - 1];
        debug_trace.logf(
            "pacer",
            "tail slot dropped kind=tail_slot size={d} reason=drop_tail tail_id={d}",
            .{ self.tail_slots.items.len, last.id },
        );
        self.tail_slots.clearRetainingCapacity();
    }

    /// The screen cleared the live tail, so none of its words show.
    pub fn tailCleared(self: *AssistantPacer) void {
        self.tail_words_shown = 0;
    }

    fn tailAt(self: *const AssistantPacer, index: usize) TailSlot {
        return self.tail_slots.items[index];
    }

    fn popOldestTails(self: *AssistantPacer, count: usize) void {
        const pop_count = @min(count, self.tail_slots.items.len);
        const remaining = self.tail_slots.items.len - pop_count;
        if (remaining > 0) {
            @memmove(self.tail_slots.items[0..remaining], self.tail_slots.items[pop_count..]);
        }
        self.tail_slots.items.len = remaining;
    }

    pub fn pause(_: *AssistantPacer, _: i128) void {}

    /// Rewrites the theme colors of the restore log and of the text not shown
    /// yet from `from` to `to`, as the transcript's retint does for the text
    /// already shown: one `theme_retint.Retint` pass reads the log and then
    /// the tail, so a close in the tail ends the span a shown open began, as
    /// the new open needs. The tracked state becomes the state the retinted
    /// log leaves (`RestoreLog.retint`). A flip that fails leaves the state,
    /// the log, and the tail in the old theme, all three.
    pub fn retintForTheme(self: *AssistantPacer, alloc: Allocator, from: shared_theme.Theme, to: shared_theme.Theme) !void {
        var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const tokens = theme_retint.tokens(from, to, &token_buf);
        if (tokens.len == 0) return;
        // A collapsed log is retinted as text too. An allocating writer
        // fails only when it runs out of memory.
        var retint_pass: theme_retint.Retint = .{};
        var log_out: std.Io.Writer.Allocating = .init(alloc);
        defer log_out.deinit();
        _ = retint_pass.feed(&log_out.writer, self.restore_log.bytes[0..self.restore_log.len], tokens) catch return error.OutOfMemory;
        var pending_out: std.Io.Writer.Allocating = .init(alloc);
        defer pending_out.deinit();
        const pending_changed = retint_pass.feed(&pending_out.writer, self.pending.items, tokens) catch return error.OutOfMemory;
        const replacement: ?[]u8 = if (pending_changed) try pending_out.toOwnedSlice() else null;
        // Nothing fails from here on.
        self.restore_log.retint(log_out.written(), &self.sgr);
        if (replacement) |bytes| {
            const old_len = self.pending.items.len;
            self.pending.deinit(alloc);
            self.pending = .fromOwnedSlice(bytes);
            if (bytes.len != old_len) self.retargetTailToPending();
        }
    }

    pub fn deferFinish(self: *AssistantPacer, presentation: DeferredPresentation) bool {
        if (self.pending.items.len == 0 and self.tail_slots.items.len == 0) return false;
        if (self.deferred_presentation != null) {
            debug_trace.logf(
                "pacer",
                "deferred presentation dropped kind=deferred_presentation size=1 reason=superseded",
                .{},
            );
        }
        self.deferred_presentation = presentation;
        self.deferred_started_ns = null;
        debug_trace.logf("pacer", "finish_deferred backlog={d}", .{self.tail_slots.items.len});
        return true;
    }

    pub fn takeDeferredSaveFailure(self: *AssistantPacer) ?anyerror {
        const deferred = &(self.deferred_presentation orelse return null);
        const failure = deferred.save_failure orelse return null;
        deferred.save_failure = null;
        return failure;
    }

    fn resetRevealRate(self: *AssistantPacer) void {
        self.last_reveal_ns = null;
        self.last_tick_ns = null;
        self.rate_samples.clearRetainingCapacity();
        self.arrived_tail_steps = 0;
        self.prev_word_backlog = 0;
        self.word_arrival_count = 0;
    }

    fn pruneRateSamples(self: *AssistantPacer, now_ns: i128) void {
        const cutoff_ns = now_ns - reveal_rate_window_ns;
        var expired: usize = 0;
        for (self.rate_samples.items) |sample| {
            if (sample.at_ns > cutoff_ns) break;
            expired += 1;
        }
        if (expired == 0) return;
        const remaining = self.rate_samples.items.len - expired;
        if (remaining > 0) {
            @memmove(self.rate_samples.items[0..remaining], self.rate_samples.items[expired..]);
        }
        self.rate_samples.items.len = remaining;
    }

    fn recordRateSample(self: *AssistantPacer, alloc: Allocator, now_ns: i128, arrived: usize) !void {
        self.pruneRateSamples(now_ns);
        if (arrived == 0) return;
        if (self.rate_samples.items.len >= max_rate_samples) {
            _ = self.rate_samples.orderedRemove(0);
        }
        try self.rate_samples.append(alloc, .{ .at_ns = now_ns, .arrived = arrived });
    }

    fn currentWindowRate(self: *const AssistantPacer, now_ns: i128) f64 {
        return windowRate(self.rate_samples.items, now_ns);
    }

    /// Drops text not yet shown, as when the answer it belongs to restarts.
    /// A deferred finish stays.
    pub fn discardPendingText(self: *AssistantPacer) void {
        self.clearPending();
        self.dropTailWithText("discard_pending_text");
        self.resetRevealRate();
        self.sgr = .{};
        self.restore_log.clear();
    }

    pub fn clear(self: *AssistantPacer, alloc: Allocator) void {
        self.clearPending();
        self.dropTailWithText("clear");
        self.dropHeldModelCalls(alloc, "clear");
        if (self.deferred_presentation != null) {
            debug_trace.logf(
                "pacer",
                "deferred presentation dropped kind=deferred_presentation size=1 reason=clear",
                .{},
            );
            self.deferred_presentation = null;
        }
        self.deferred_started_ns = null;
        self.resetRevealRate();
        self.sgr = .{};
        self.restore_log.clear();
    }

    pub fn discardDeferredPresentationForVisualEpoch(
        self: *AssistantPacer,
        alloc: Allocator,
    ) void {
        if (self.deferred_presentation == null) return;
        debug_trace.logf(
            "pacer",
            "deferred presentation dropped kind=deferred_presentation size=1 reason=visual_epoch",
            .{},
        );
        self.deferred_presentation = null;
        self.clearPending();
        self.dropTailWithText("visual_epoch");
        self.dropHeldModelCalls(alloc, "visual_epoch");
        self.deferred_started_ns = null;
        self.resetRevealRate();
        self.sgr = .{};
        self.restore_log.clear();
    }

    pub fn tick(self: *AssistantPacer, alloc: Allocator, now_ns: i128, cb: TickCallbacks) !void {
        const raw_tick_elapsed_ns: i128 = if (self.last_tick_ns) |prev| now_ns - prev else reveal_frame_ns;
        const tick_elapsed_ns: i128 = std.math.clamp(raw_tick_elapsed_ns, reveal_frame_ns, reveal_max_tick_elapsed_ns);
        defer self.last_tick_ns = now_ns;

        self.stampUnstampedTailSlots(now_ns);
        try self.showShownWordsAtOnce(cb);
        const tail_count = self.tail_slots.items.len;
        const emittable_len_at_entry = if (tail_count == 0 and self.pending.items.len > 0)
            self.emittablePrefixLen()
        else
            0;
        const word_backlog_at_entry = if (tail_count == 0 and emittable_len_at_entry > 0)
            countPendingWords(self.pending.items[0..emittable_len_at_entry])
        else
            0;

        const arrived: usize = if (tail_count > 0 or self.arrived_tail_steps > 0)
            self.arrived_tail_steps
        else if (self.pending.items.len > 0)
            word_backlog_at_entry -| self.prev_word_backlog
        else
            0;

        const rate_for_reveal = self.currentWindowRate(now_ns);
        try self.recordRateSample(alloc, now_ns, arrived);
        // The arrivals are counted from here on, so a later step of this
        // tick that fails does not count them again on the retry (FXC-4029).
        self.arrived_tail_steps = 0;
        if (tail_count == 0) {
            self.traceWordsQueued(arrived);
            self.noteWordBacklog(word_backlog_at_entry, now_ns);
            self.prev_word_backlog = word_backlog_at_entry;
        } else {
            self.word_arrival_count = 0;
        }

        if (self.pending.items.len == 0 and tail_count == 0) {
            self.writeHeldModelCalls(alloc, cb);
            self.fireDeferredFinish(now_ns, cb);
            return;
        }

        if (self.deferred_presentation != null and self.deferred_started_ns == null) {
            self.deferred_started_ns = now_ns;
        }

        if (tail_count == 0 and emittable_len_at_entry == 0) {
            if (self.deferred_presentation != null and self.pending.items.len > 0) {
                try self.neutralizeIncompleteTail(cb);
                self.writeHeldModelCalls(alloc, cb);
                self.fireDeferredFinish(now_ns, cb);
            }
            return;
        }

        const reveal_elapsed_ns: i128 = if (self.last_reveal_ns) |prev| now_ns - prev else reveal_frame_ns;
        if (reveal_elapsed_ns < reveal_frame_ns) return;

        const finish_remaining_ns: ?i128 = if (self.deferred_presentation != null)
            (self.deferred_started_ns.? + reveal_finish_window_ns) - now_ns
        else
            null;
        const overflows_screen = backlogOverflowsScreen(self.pending.items, cb.screen_rows, cb.screen_cols);
        if (tail_count > 0) {
            const age_steps = self.expiredTailSlotCount(now_ns);
            const plan = revealPlan(tail_count, rate_for_reveal, tick_elapsed_ns, finish_remaining_ns, age_steps);
            const k = if (overflows_screen) tail_count else @min(tail_count, plan.steps);
            if (k == 0) return;

            const target_slot = self.tailAt(k - 1);
            const wanted: usize = if (target_slot.released_target > self.released_bytes)
                @min(self.pending.items.len, @as(usize, @intCast(target_slot.released_target - self.released_bytes)))
            else
                0;
            var emit_len = emittablePrefixLenInSlice(self.pending.items[0..wanted]);
            if (emit_len == 0 and wanted > 0) {
                // A multi-byte UTF-8 or ANSI sequence can straddle `released_target` when
                // bytes arrive across `setTail`; emit that single unit once complete so tick does not stall.
                emit_len = firstCompleteUnitLen(self.pending.items);
            }
            if (emit_len > 0) {
                try self.emitLen(cb, emit_len);
            }
            if (self.deferred_presentation != null and self.pending.items.len > 0 and self.emittablePrefixLen() == 0) {
                try self.neutralizeIncompleteTail(cb);
            }

            var due_count: usize = 0;
            while (due_count < k and self.tailAt(due_count).released_target <= self.released_bytes) : (due_count += 1) {}
            if (due_count > 0) {
                // The steps leave the queue, and the reveal is timed, only
                // once the screen shows them, so a failed show is tried
                // again (FXC-4029).
                try self.showDueSlot(self.tailAt(due_count - 1), cb);
                self.popOldestTails(due_count);
            }
            if (emit_len > 0 or due_count > 0) {
                self.last_reveal_ns = now_ns;
                self.prev_word_backlog = 0;
                debug_trace.logf(
                    "pacer",
                    "reveal k={d} backlog={d} rate_steps={d} window_steps={d} finish_steps={d} finishing={d} overflows_screen={d}",
                    .{ k, tail_count, plan.rate_steps, plan.window_steps, plan.finish_steps, @intFromBool(self.deferred_presentation != null), @intFromBool(overflows_screen) },
                );
            }
        } else {
            const plan = revealPlan(word_backlog_at_entry, rate_for_reveal, tick_elapsed_ns, finish_remaining_ns, self.expiredWordCount(now_ns));
            const k = if (overflows_screen) word_backlog_at_entry else @min(word_backlog_at_entry, plan.steps);
            if (k == 0) return;

            const emit_len = prefixBytesForWords(self.pending.items[0..emittable_len_at_entry], k);
            if (emit_len > 0) {
                // Only words that went out leave the backlog, so a failed
                // emit leaves them queued with their arrival times.
                try self.emitLen(cb, emit_len);
                self.last_reveal_ns = now_ns;
                self.prev_word_backlog = word_backlog_at_entry - k;
                self.dropOldestWords(k);
                debug_trace.logf(
                    "pacer",
                    "reveal k={d} backlog={d} rate_steps={d} window_steps={d} finish_steps={d} finishing={d} overflows_screen={d}",
                    .{ k, word_backlog_at_entry, plan.rate_steps, plan.window_steps, plan.finish_steps, @intFromBool(self.deferred_presentation != null), @intFromBool(overflows_screen) },
                );
            }
            if (self.deferred_presentation != null and self.pending.items.len > 0 and self.emittablePrefixLen() == 0) {
                try self.neutralizeIncompleteTail(cb);
            }
        }

        if (self.pending.items.len == 0 and self.tail_slots.items.len == 0) {
            self.writeHeldModelCalls(alloc, cb);
            self.fireDeferredFinish(now_ns, cb);
        }
    }

    pub fn flushPresentationAtBoundary(
        self: *AssistantPacer,
        alloc: Allocator,
        now_ns: i128,
        cb: TickCallbacks,
    ) !void {
        if (self.pending.items.len > 0) {
            switch (try self.emitPendingBlock(cb)) {
                .drained => {},
                .blocked => try self.neutralizeIncompleteTail(cb),
            }
        }
        if (self.tail_slots.items.len > 0) {
            const count = self.tail_slots.items.len;
            const last_slot = self.tail_slots.items[count - 1];
            if (last_slot.released_target <= self.released_bytes) {
                // The steps leave the queue only once the screen shows the
                // last, so a failed report is tried again (FXC-4029).
                try reportDueTailSlot(last_slot, cb);
                self.tail_words_shown = last_slot.chunk_words;
            } else {
                self.tail_words_shown = 0;
                debug_trace.logf(
                    "pacer",
                    "tail slot dropped kind=tail_slot size={d} reason=boundary_unreached tail_id={d}",
                    .{ count, last_slot.id },
                );
            }
            self.tail_slots.clearRetainingCapacity();
        }
        self.writeHeldModelCalls(alloc, cb);
        self.fireDeferredFinish(now_ns, cb);
        self.resetRevealRate();
    }

    /// Committed text with no step after it, whose first words the shown tail
    /// already showed, shows those words at once, as a chunk's text does
    /// (`appendChunk`), so a line never types itself twice. It counts the
    /// words and does not compare them: the worker commits the line the tail
    /// showed, closed, so its first words are the tail's.
    fn showShownWordsAtOnce(self: *AssistantPacer, cb: TickCallbacks) !void {
        if (self.tail_slots.items.len > 0 or self.tail_words_shown == 0) return;
        const emittable = self.pending.items[0..self.emittablePrefixLen()];
        const shown_words = @min(self.tail_words_shown, countPendingWords(emittable));
        const len = prefixBytesForWords(emittable, shown_words);
        if (len == 0) return;
        try self.emitLen(cb, len);
        self.prev_word_backlog -|= shown_words;
    }

    /// Shows the due step's tail: cut while its chunk still reveals, whole at
    /// the chunk's last step.
    fn showDueSlot(self: *AssistantPacer, slot: TailSlot, cb: TickCallbacks) !void {
        if (slot.cut_words) |words| {
            if (cb.tail_cut_fn) |cut| try cut(cb.emit_ctx, slot.id, words);
            self.tail_words_shown = words;
            return;
        }
        try reportDueTailSlot(slot, cb);
        self.tail_words_shown = slot.chunk_words;
    }

    fn reportDueTailSlot(tail: TailSlot, cb: TickCallbacks) !void {
        const report = cb.tail_due_fn orelse {
            debug_trace.logf("pacer", "tail slot dropped kind=tail_slot size=1 reason=no_reporter tail_id={d}", .{tail.id});
            return;
        };
        try report(cb.emit_ctx, tail.id);
    }

    /// A rewrite that changes the pending length moves the tail's boundary by
    /// an amount the counts cannot give, so the tail waits for all pending text.
    fn retargetTailToPending(self: *AssistantPacer) void {
        self.enqueued_bytes = self.released_bytes + self.pending.items.len;
        for (self.tail_slots.items) |*slot| {
            slot.released_target = self.enqueued_bytes;
        }
    }

    /// Writes the held call lines, whose text is now shown. A line that
    /// can't be written is traced and dropped; the turn saved it already.
    fn writeHeldModelCalls(self: *AssistantPacer, alloc: Allocator, cb: TickCallbacks) void {
        if (self.held_calls.items.len == 0) return;
        std.debug.assert(self.pending.items.len == 0 and self.tail_slots.items.len == 0);
        var calls = self.held_calls;
        self.held_calls = .empty;
        defer calls.deinit(alloc);
        for (calls.items) |record| {
            defer types.freeModelCallRecordStrings(alloc, record);
            const write = cb.model_call_fn orelse {
                debug_trace.logf("ui_activity", "model call line dropped reason=no_writer dropped=live_call_record", .{});
                continue;
            };
            write(cb.emit_ctx, record) catch |err| {
                debug_trace.logf("ui_activity", "model call line dropped err={s} dropped=live_call_record", .{@errorName(err)});
            };
        }
    }

    fn dropHeldModelCalls(self: *AssistantPacer, alloc: Allocator, reason: []const u8) void {
        if (self.held_calls.items.len == 0) return;
        debug_trace.logf("ui_activity", "model call lines dropped reason={s} count={d} dropped=live_call_record", .{ reason, self.held_calls.items.len });
        for (self.held_calls.items) |record| types.freeModelCallRecordStrings(alloc, record);
        self.held_calls.clearRetainingCapacity();
    }

    fn emitPendingBlock(self: *AssistantPacer, cb: TickCallbacks) !FlushResult {
        try self.emitCompletePrefix(cb);
        if (self.pending.items.len == 0) {
            return .drained;
        }
        return .blocked;
    }

    fn neutralizeIncompleteTail(self: *AssistantPacer, cb: TickCallbacks) !void {
        const tail = self.pending.items;
        std.debug.assert(tail.len > 0);
        if (tail[0] == 0x1b) {
            const kind: []const u8 = if (tail.len == 1)
                "escape"
            else if (tail[1] == '[')
                "csi"
            else if (tail[1] == ']')
                "osc"
            else
                "escape";
            try cb.emit_fn(cb.emit_ctx, "\xef\xbf\xbd\x1b[0m");
            debug_trace.logf(
                "ui_activity",
                "neutralized incomplete assistant control tail kind={s} bytes={d}",
                .{ kind, tail.len },
            );
        } else {
            try cb.emit_fn(cb.emit_ctx, "\xef\xbf\xbd\x1b[0m");
            debug_trace.logf(
                "ui_activity",
                "neutralized incomplete assistant utf8 tail bytes={d}",
                .{tail.len},
            );
        }

        // The replacement replaces the screen's tail, as committed text does.
        self.tail_words_shown = 0;
        self.clearPending();
        self.sgr = .{};
        self.restore_log.clear();
    }

    fn fireDeferredFinish(self: *AssistantPacer, now_ns: i128, cb: TickCallbacks) void {
        if (self.deferred_presentation) |presentation| {
            const started_ns = self.deferred_started_ns;
            self.deferred_presentation = null;
            self.deferred_started_ns = null;
            self.resetRevealRate();

            var callback_presentation = presentation;
            if (callback_presentation.summary) |*summary| {
                const started = started_ns orelse now_ns;
                if (now_ns > started) {
                    summary.turn_duration_ms += @intCast(@divFloor(now_ns - started, std.time.ns_per_ms));
                }
            }
            debug_trace.logf("pacer", "finish_fired pending={d} slots={d}", .{ self.pending.items.len, self.tail_slots.items.len });
            const result = cb.finish_fn(cb.finish_ctx, callback_presentation) catch |err| {
                debug_trace.logf(
                    "pacer",
                    "deferred finish presentation failed kind=turn_summary size=1 reason={s}",
                    .{@errorName(err)},
                );
                return;
            };
            switch (result) {
                .committed => {},
                .presentation_failed => |err| debug_trace.logf(
                    "pacer",
                    "deferred finish presentation failed kind=turn_summary size=1 reason={s}",
                    .{@errorName(err)},
                ),
            }
        }
    }

    fn emitCompletePrefix(self: *AssistantPacer, cb: TickCallbacks) !void {
        const i = self.emittablePrefixLen();
        if (i == 0) return;
        try self.emitLen(cb, i);
    }

    fn emitLen(self: *AssistantPacer, cb: TickCallbacks, len: usize) !void {
        if (len == 0) return;

        // Restore tracked SGR state because other renderers may reset it between ticks.
        if (self.sgr.isActive()) {
            const reset = "\x1b[0m";
            var prefix_buf: [reset.len + RestoreLog.max_bytes]u8 = undefined;
            @memcpy(prefix_buf[0..reset.len], reset);
            const opens_len = self.restore_log.writeRestore(prefix_buf[reset.len..]);
            const replayed = prefix_buf[reset.len..][0..opens_len];
            debug_trace.logf("pacer", "restore_log_replayed sgrs={d} bytes={d} collapsed={}", .{ std.mem.countScalar(u8, replayed, 0x1b), opens_len, self.restore_log.collapsed });
            try cb.emit_fn(cb.emit_ctx, prefix_buf[0 .. reset.len + opens_len]);
        }

        try cb.emit_fn(cb.emit_ctx, self.pending.items[0..len]);
        // Committed text replaces the screen's tail (`store.zig`
        // `streamAssistantChunk`), so no tail word shows until a step does.
        self.tail_words_shown = 0;
        self.updateSgrFromEmitted(self.pending.items[0..len]);
        self.consume(len);
    }

    fn emittablePrefixLen(self: *const AssistantPacer) usize {
        return emittablePrefixLenInSlice(self.pending.items);
    }

    fn emittablePrefixLenInSlice(bytes: []const u8) usize {
        var i: usize = 0;
        while (i < bytes.len) {
            const first = bytes[i];
            if (first == 0x1b) {
                // Keep ANSI sequences atomic and hold incomplete tails for a later tick.
                const end = display_width.ansiSequenceEnd(bytes, i);
                if (end > i) {
                    if (!display_width.ansiSequenceComplete(bytes, i, end)) break;
                    i = end;
                    continue;
                }
            }
            const len = std.unicode.utf8ByteSequenceLength(first) catch 1;
            if (i + len > bytes.len) break;
            i += len;
        }
        return i;
    }

    fn firstCompleteUnitLen(bytes: []const u8) usize {
        if (bytes.len == 0) return 0;
        if (bytes[0] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, 0);
            if (end > 0 and display_width.ansiSequenceComplete(bytes, 0, end)) return end;
            return 0;
        }
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch 1;
        return if (len <= bytes.len) len else 0;
    }

    fn countPendingWords(emittable: []const u8) usize {
        var count: usize = 0;
        var pos: usize = 0;
        while (pos < emittable.len) {
            pos = display_width.nextWordPieceEndIgnoringAnsi(emittable, pos);
            count += 1;
        }
        return count;
    }

    fn prefixBytesForWords(emittable: []const u8, word_count: usize) usize {
        var pos: usize = 0;
        var steps: usize = 0;
        while (steps < word_count and pos < emittable.len) : (steps += 1) {
            pos = display_width.nextWordPieceEndIgnoringAnsi(emittable, pos);
        }
        return pos;
    }

    fn updateSgrFromEmitted(self: *AssistantPacer, bytes: []const u8) void {
        var idx: usize = 0;
        while (idx < bytes.len) {
            if (bytes[idx] == 0x1b) {
                const end = display_width.ansiSequenceEnd(bytes, idx);
                if (end > idx) {
                    const sequence = bytes[idx..end];
                    self.sgr.apply(sequence);
                    if (isSgr(sequence)) self.restore_log.noteEscape(sequence, self.sgr);
                }
                idx = if (end > idx) end else idx + 1;
                continue;
            }
            if (bytes[idx] == '\n') self.restore_log.noteLineEnd(self.sgr);
            idx += 1;
        }
    }

    fn isSgr(sequence: []const u8) bool {
        return sgrBody(sequence) != null;
    }

    fn clearPending(self: *AssistantPacer) void {
        self.released_bytes += self.pending.items.len;
        self.pending.clearRetainingCapacity();
    }

    /// A tail shows the text before it, so it goes with that text.
    fn dropTailWithText(self: *AssistantPacer, reason: []const u8) void {
        // The screen lets the tail go, so none of its words show.
        self.tail_words_shown = 0;
        if (self.tail_slots.items.len == 0) return;
        const last = self.tail_slots.items[self.tail_slots.items.len - 1];
        debug_trace.logf(
            "pacer",
            "tail slot dropped kind=tail_slot size={d} reason={s} tail_id={d}",
            .{ self.tail_slots.items.len, reason, last.id },
        );
        self.tail_slots.clearRetainingCapacity();
    }

    fn consume(self: *AssistantPacer, byte_count: usize) void {
        self.released_bytes += byte_count;
        const remaining = self.pending.items.len - byte_count;
        if (remaining > 0) {
            @memmove(self.pending.items[0..remaining], self.pending.items[byte_count..]);
        }
        self.pending.items.len = remaining;
    }
};

const TestCapture = struct {
    emitted: std.ArrayList(u8) = .empty,
    emit_chunks: std.ArrayList([]u8) = .empty,
    finish_count: usize = 0,
    finish_summary: ?types.TurnSummary = null,
    finish_save_failure: ?anyerror = null,
    /// How much text was out when each held call line was written.
    call_emitted_lens: [4]usize = undefined,
    call_count: usize = 0,
    calls_at_finish: usize = 0,
    tail_ids: [16]u64 = undefined,
    tail_count: usize = 0,
    cut_count: usize = 0,
    last_cut_words: usize = 0,

    fn emit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        try self.emitted.appendSlice(std.testing.allocator, text);
        const owned = try std.testing.allocator.dupe(u8, text);
        errdefer std.testing.allocator.free(owned);
        try self.emit_chunks.append(std.testing.allocator, owned);
    }

    fn finish(ctx: *anyopaque, presentation: DeferredPresentation) anyerror!FinishResult {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.finish_count += 1;
        self.finish_summary = presentation.summary;
        self.finish_save_failure = presentation.save_failure;
        self.calls_at_finish = self.call_count;
        return .committed;
    }

    fn modelCall(ctx: *anyopaque, record: types.ModelCallRecord) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        try std.testing.expectEqualStrings("gen_held", record.generation_id.?);
        self.call_emitted_lens[self.call_count] = self.emitted.items.len;
        self.call_count += 1;
    }

    fn tailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.tail_ids[self.tail_count] = tail_id;
        self.tail_count += 1;
    }

    fn tailCut(ctx: *anyopaque, _: u64, words: usize) anyerror!void {
        const self: *TestCapture = @ptrCast(@alignCast(ctx));
        self.cut_count += 1;
        self.last_cut_words = words;
    }

    fn callbacks(self: *TestCapture) TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = TestCapture.emit,
            .finish_ctx = self,
            .finish_fn = TestCapture.finish,
            .model_call_fn = TestCapture.modelCall,
            .tail_due_fn = TestCapture.tailDue,
            .tail_cut_fn = TestCapture.tailCut,
        };
    }

    fn deinit(self: *TestCapture) void {
        self.emitted.deinit(std.testing.allocator);
        for (self.emit_chunks.items) |chunk| std.testing.allocator.free(chunk);
        self.emit_chunks.deinit(std.testing.allocator);
    }
};

test "one chunk's tail reveals a few words per frame, never fewer than the frame before, and ends whole" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    const CutCapture = struct {
        shown: usize = 0,
        frames_with_new_words: usize = 0,
        most_new_words: usize = 0,
        whole: bool = false,

        fn emit(_: *anyopaque, _: []const u8) anyerror!void {}
        fn finish(_: *anyopaque, _: DeferredPresentation) anyerror!FinishResult {
            return .committed;
        }
        fn cut(ctx: *anyopaque, _: u64, words: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(words >= self.shown);
            if (words > self.shown) {
                self.frames_with_new_words += 1;
                self.most_new_words = @max(self.most_new_words, words - self.shown);
            }
            self.shown = words;
        }
        fn due(ctx: *anyopaque, _: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.whole = true;
        }
    };
    var capture = CutCapture{};
    const cb = TickCallbacks{
        .emit_ctx = &capture,
        .emit_fn = CutCapture.emit,
        .finish_ctx = &capture,
        .finish_fn = CutCapture.finish,
        .tail_due_fn = CutCapture.due,
        .tail_cut_fn = CutCapture.cut,
    };
    const chunk_words = 24;
    try pacer.setTailAt(alloc, 1, 0, .{ .words = chunk_words });
    _ = try drainPacerWithFrameTicks(&pacer, alloc, 0, cb);

    try std.testing.expect(capture.whole);
    try std.testing.expect(capture.frames_with_new_words >= 4);
    try std.testing.expect(capture.most_new_words <= 8);
}

test "a chunk's text shows the words the tail before it showed at once, then the rest word by word" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // The first chunk's open line shows three words.
    try pacer.setTailAt(alloc, 1, 0, .{ .words = 3 });
    _ = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);

    // The next chunk ends that line and adds two more words to it.
    try pacer.enqueue(alloc, "one two three four five\n");
    try pacer.setTailAt(alloc, 2, 0, .{ .words = 0 });
    try std.testing.expectEqual(@as(usize, 3), pacer.tail_slots.items.len);
    try std.testing.expectEqualStrings("one two three ", pacer.pending.items[0..@intCast(pacer.tail_slots.items[0].released_target - pacer.released_bytes)]);
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_drain_window_ns, cap.callbacks());
    try std.testing.expectEqualStrings("one two three four five\n", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 2), cap.tail_count);
}

test "a chunk of many words queues at most 32 steps, its words in even groups" {
    // The worker's per-word split, which this replaced, capped a chunk at
    // 32 steps, so a long chunk did not reveal slower than it arrived.
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const chunk_words = 200;
    try pacer.setTailAt(alloc, 1, 0, .{ .words = chunk_words });
    try std.testing.expectEqual(max_steps_per_chunk, pacer.tail_slots.items.len);
    var previous: usize = 0;
    for (pacer.tail_slots.items) |slot| {
        const shown = slot.cut_words orelse slot.chunk_words;
        try std.testing.expect(shown - previous <= @divCeil(chunk_words, max_steps_per_chunk));
        previous = shown;
    }
    try std.testing.expectEqual(@as(usize, chunk_words), previous);
}

test "a chunk of many words after a shown tail queues at most 32 steps" {
    // From #5423's ship gate: the step for the words the tail already
    // showed was queued apart from the 32 groups, so the chunk took 33.
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.setTailAt(alloc, 1, 0, .{ .words = 3 });
    _ = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..101) |index| try text.print(alloc, "w{d} ", .{index});
    try text.append(alloc, '\n');
    try pacer.enqueue(alloc, text.items);
    try pacer.setTailAt(alloc, 2, 0, .{ .words = 0 });
    try std.testing.expect(pacer.tail_slots.items.len <= max_steps_per_chunk);
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_drain_window_ns, cap.callbacks());
    try std.testing.expectEqualStrings(text.items, cap.emitted.items);
}

test "a tail that the screen let go of leaves no words shown for the next chunk" {
    // From #5423's deep review: after a tail showed whole, a block, a cancel,
    // or committed text cleared it from the screen, but the pacer still
    // counted its words as shown, so the next tail showed in one frame.
    const alloc = std.testing.allocator;
    const tail_words = 12;
    for ([_]enum { drop_tail, clear, discard, committed_text }{ .drop_tail, .clear, .discard, .committed_text }) |release| {
        errdefer std.debug.print("release {t}\n", .{release});
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();
        try pacer.setTailAt(alloc, 1, 0, .{ .words = tail_words });
        const end_ns = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
        switch (release) {
            .drop_tail => pacer.dropTail(),
            .clear => pacer.clear(alloc),
            .discard => pacer.discardPendingText(),
            .committed_text => {
                try pacer.enqueue(alloc, "done\n");
                _ = try drainPacerWithFrameTicks(&pacer, alloc, end_ns, cap.callbacks());
            },
        }
        try pacer.setTailAt(alloc, 2, 0, .{ .words = tail_words });
        try std.testing.expectEqual(@as(usize, tail_words), pacer.tail_slots.items.len);
    }
}

test "committed text whose words the tail showed shows at once when no step follows it" {
    // From #5423's deep review: a block, such as a rule, holds the next
    // tail until this text shows, and typing the shown words again cost a
    // frame for each, so the held tail aged past its window and showed whole.
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.setTailAt(alloc, 1, 0, .{ .words = 12 });
    const end_ns = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    const line = "w1 w2 w3 w4 w5 w6 w7 w8 w9 w10 w11 w12";
    try pacer.enqueue(alloc, line ++ "\n");
    try pacer.tick(alloc, end_ns, cap.callbacks());
    try std.testing.expect(std.mem.startsWith(u8, cap.emitted.items, line));
}

test "a neutralized incomplete tail leaves no words shown for the next chunk" {
    // From #5614's deep review: the replacement character that stands in for
    // an incomplete sequence replaces the screen's tail, as committed text
    // does, but the pacer still counted the tail's words as shown.
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const tail_words = 3;
    try pacer.setTailAt(alloc, 1, 0, .{ .words = tail_words });
    const end_ns = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\xe2\x82");
    try pacer.flushPresentationAtBoundary(alloc, end_ns, cap.callbacks());
    try std.testing.expect(std.mem.endsWith(u8, cap.emitted.items, "\xef\xbf\xbd\x1b[0m"));
    try pacer.setTailAt(alloc, 2, 0, .{ .words = tail_words });
    try std.testing.expectEqual(@as(usize, tail_words), pacer.tail_slots.items.len);
}

test "a tail of 8 KB or more shows whole in one step" {
    // The worker's per-word split, which this replaced, did not split an
    // open line this long, since each cut copies the line.
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.setTailAt(alloc, 1, 0, .{ .words = 1500, .bytes = max_cut_tail_bytes });
    try std.testing.expectEqual(@as(usize, 1), pacer.tail_slots.items.len);
    _ = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
}

test "a chunk that adds no word to what its steps before it show takes no frame of its own" {
    // From #5423's ship gate: a reply's commit, whose words its tail showed
    // already, cost a frame more than on main, so its turn ended later and
    // the next turn's events waited behind it.
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const tail_words = 3;
    try pacer.setTailAt(alloc, 1, 0, .{ .words = tail_words });
    try pacer.enqueue(alloc, "one two three\n");
    try pacer.setTailAt(alloc, 2, 0, .{ .words = 0 });
    try std.testing.expectEqual(@as(usize, tail_words), pacer.tail_slots.items.len);

    const end_ns = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("one two three\n", cap.emitted.items);
    try std.testing.expect(@divFloor(end_ns, reveal_frame_ns) <= tail_words);
}

fn drainPacerWithFrameTicks(
    pacer: *AssistantPacer,
    alloc: Allocator,
    start_ns: i128,
    cb: TickCallbacks,
) !i128 {
    var now_ns = start_ns;
    var ticks: usize = 0;
    while (pacer.hasPending()) : (ticks += 1) {
        try std.testing.expect(ticks < 10_000);
        try pacer.tick(alloc, now_ns, cb);
        now_ns += reveal_frame_ns;
    }
    return now_ns;
}

fn expectNoSplitEscapeInEmits(cap: *const TestCapture) !void {
    try std.testing.expect(cap.emit_chunks.items.len > 0);
    for (cap.emit_chunks.items) |chunk| {
        try std.testing.expectEqual(chunk.len, AssistantPacer.emittablePrefixLenInSlice(chunk));
    }
}

fn makeAssistantTurn(alloc: Allocator) !HistoryTurn {
    return .{ .assistant = .{
        .user = .{
            .text = try alloc.dupe(u8, "u"),
            .images = &.{},
        },
        .assistant = try alloc.dupe(u8, "a"),
    } };
}

fn makeCompactedTurn(alloc: Allocator) !HistoryTurn {
    return .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
}

test "tick paces a queued rendered block to completion without splitting escapes" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const paragraph = "A complete rendered paragraph.\n\n";
    try pacer.enqueue(alloc, paragraph);

    _ = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());

    try std.testing.expectEqualStrings(paragraph, cap.emitted.items);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);
}

test "presentation boundary emits the queued block before continuing" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const paragraph = "Explanation before a tool.\n";
    try pacer.enqueue(alloc, paragraph);

    try pacer.flushPresentationAtBoundary(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings(paragraph, cap.emitted.items);
    try std.testing.expect(!pacer.hasPending());
}

test "a boundary waits only for a step that arrived within the reveal window" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    const now_ns: i128 = 10 * std.time.ns_per_s;
    // The spec's 100 ms window, not the constant, so a change to the window
    // fails here (FXC-4020).
    const window_ns: i128 = 100 * std.time.ns_per_ms;

    try std.testing.expect(!pacer.boundaryWaits(now_ns));
    try pacer.enqueue(alloc, "text with no step ");
    try std.testing.expect(pacer.boundaryWaits(now_ns));

    try pacer.setTailAt(alloc, 1, now_ns - window_ns, .{ .words = 1 });
    try std.testing.expect(!pacer.boundaryWaits(now_ns));
    try pacer.enqueue(alloc, "\x1b[0m\n\n");
    try std.testing.expect(!pacer.boundaryWaits(now_ns));
    try pacer.enqueue(alloc, "text after the step ");
    try std.testing.expect(pacer.boundaryWaits(now_ns));
    try pacer.setTailAt(alloc, 2, now_ns - window_ns, .{ .words = 1 });
    try std.testing.expect(!pacer.boundaryWaits(now_ns));
    // A step that adds no word keeps the age of the step it joins.
    try pacer.setTailAt(alloc, 3, now_ns, .{ .words = 1 });
    try std.testing.expect(!pacer.boundaryWaits(now_ns));
    try pacer.setTailAt(alloc, 4, now_ns - window_ns + 1, .{ .words = 2 });
    try std.testing.expect(pacer.boundaryWaits(now_ns));
}

test "tick emits a complete UTF-8 block" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "áñ");

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("áñ", cap.emitted.items);
    try std.testing.expect(!pacer.hasPending());
}

test "partial UTF-8 at buffer tail is held until rest arrives" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // 0xc3 begins a two-byte sequence.
    try pacer.enqueue(alloc, &[_]u8{0xc3});

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.emitted.items.len);
    try std.testing.expectEqual(@as(usize, 1), pacer.pending.items.len);

    try pacer.enqueue(alloc, &[_]u8{0xa1});
    try pacer.tick(alloc, 1, cap.callbacks());
    try std.testing.expectEqualStrings("á", cap.emitted.items);
}

test "large rendered block emits in one tick" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    var big: [1000]u8 = undefined;
    @memset(&big, 'x');
    try pacer.enqueue(alloc, &big);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualSlices(u8, &big, cap.emitted.items);
    try std.testing.expect(!pacer.hasPending());
}

test "deferFinish returns false when buffer empty" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);

    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);

    const deferred = pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn }));
    try std.testing.expect(!deferred);
    try std.testing.expect(pacer.deferred_presentation == null);
}

test "presentation boundary neutralizes only the incomplete ANSI or UTF-8 tail" {
    const alloc = std.testing.allocator;

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, "visible\x1b[1");
        try pacer.tick(alloc, 0, cap.callbacks());
        try pacer.tick(alloc, 100 * std.time.ns_per_ms, cap.callbacks());
        try std.testing.expectEqualStrings("visible", cap.emitted.items);
        try pacer.flushPresentationAtBoundary(alloc, 100 * std.time.ns_per_ms, cap.callbacks());

        try std.testing.expectEqualStrings("visible\xef\xbf\xbd\x1b[0m", cap.emitted.items);
        try std.testing.expect(!pacer.hasPending());
        try std.testing.expect(!pacer.sgr.isActive());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, &.{0xc3});
        try pacer.flushPresentationAtBoundary(alloc, 0, cap.callbacks());

        try std.testing.expectEqualStrings("\xef\xbf\xbd\x1b[0m", cap.emitted.items);
        try std.testing.expect(!pacer.hasPending());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();

        try pacer.enqueue(alloc, "visible\x1b]52;c;unsafe");
        try pacer.tick(alloc, 0, cap.callbacks());
        try pacer.tick(alloc, 100 * std.time.ns_per_ms, cap.callbacks());
        try pacer.flushPresentationAtBoundary(alloc, 100 * std.time.ns_per_ms, cap.callbacks());

        try std.testing.expectEqualStrings("visible\xef\xbf\xbd\x1b[0m", cap.emitted.items);
        try std.testing.expect(std.mem.find(u8, cap.emitted.items, "52;c;unsafe") == null);
        try std.testing.expect(!pacer.hasPending());
    }
}

test "presentation boundary preserves callback errors and pending bytes" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    try pacer.enqueue(alloc, "\x1b[1");

    const Failing = struct {
        fn emit(_: *anyopaque, _: []const u8) anyerror!void {
            return error.InjectedEmitFailure;
        }

        fn finish(_: *anyopaque, _: DeferredPresentation) anyerror!FinishResult {
            return .committed;
        }
    };
    var ctx: u8 = 0;
    const callbacks: TickCallbacks = .{
        .emit_ctx = &ctx,
        .emit_fn = Failing.emit,
        .finish_ctx = &ctx,
        .finish_fn = Failing.finish,
    };

    try std.testing.expectError(
        error.InjectedEmitFailure,
        pacer.flushPresentationAtBoundary(alloc, 0, callbacks),
    );
    try std.testing.expectEqualStrings("\x1b[1", pacer.pending.items);
}

// FXC-3986, from #5553's deep review: a reveal of words with no tail slot
// dropped their arrival times, moved the backlog on, and noted the reveal
// before its emit. When the emit failed, the retry took the words for new
// ones and waited a frame for a reveal that had not happened.
test "a word reveal whose emit fails leaves the words as they were, so the retry shows them at once" {
    const alloc = std.testing.allocator;
    const Flaky = struct {
        cap: TestCapture = .{},
        fail: bool = false,

        fn emit(ctx: *anyopaque, text: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.fail) return error.InjectedEmitFailure;
            try TestCapture.emit(&self.cap, text);
        }
    };
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var flaky = Flaky{};
    defer flaky.cap.deinit();
    const callbacks: TickCallbacks = .{ .emit_ctx = &flaky, .emit_fn = Flaky.emit, .finish_ctx = &flaky.cap, .finish_fn = TestCapture.finish };
    try pacer.enqueue(alloc, "pb01 pb02 pb03 pb04 pb05 pb06 pb07 pb08 pb09 pb10 pb11 pb12\n\n");
    try pacer.tick(alloc, 0, callbacks);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, flaky.cap.emitted.items, "pb"));

    // The ten words left waited the age cap, so this tick shows them all,
    // but its emit fails.
    flaky.fail = true;
    try std.testing.expectError(error.InjectedEmitFailure, pacer.tick(alloc, reveal_age_cap_ns, callbacks));
    try std.testing.expectEqualSlices(WordArrival, &.{.{ .words = 10, .at_ns = 0 }}, pacer.word_arrivals[0..pacer.word_arrival_count]);
    try std.testing.expectEqual(@as(usize, 10), pacer.prev_word_backlog);
    try std.testing.expectEqual(@as(?i128, 0), pacer.last_reveal_ns);

    // Less than a frame later, the retry shows them.
    flaky.fail = false;
    try pacer.tick(alloc, reveal_age_cap_ns + 4 * std.time.ns_per_ms, callbacks);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, flaky.cap.emitted.items, "pb"));
}

/// A `TestCapture` whose emit, and whose tail callbacks, fail the next
/// `emit_fails` and `tail_fails` calls. Test helper.
const FlakyCapture = struct {
    cap: TestCapture = .{},
    emit_fails: usize = 0,
    tail_fails: usize = 0,

    fn emit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *FlakyCapture = @ptrCast(@alignCast(ctx));
        if (self.emit_fails > 0) {
            self.emit_fails -= 1;
            return error.InjectedEmitFailure;
        }
        try TestCapture.emit(&self.cap, text);
    }

    fn tailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *FlakyCapture = @ptrCast(@alignCast(ctx));
        if (self.tail_fails > 0) {
            self.tail_fails -= 1;
            return error.InjectedTailFailure;
        }
        try TestCapture.tailDue(&self.cap, tail_id);
    }

    fn tailCut(ctx: *anyopaque, tail_id: u64, words: usize) anyerror!void {
        const self: *FlakyCapture = @ptrCast(@alignCast(ctx));
        if (self.tail_fails > 0) {
            self.tail_fails -= 1;
            return error.InjectedTailFailure;
        }
        try TestCapture.tailCut(&self.cap, tail_id, words);
    }

    fn callbacks(self: *FlakyCapture) TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = FlakyCapture.emit,
            .finish_ctx = &self.cap,
            .finish_fn = TestCapture.finish,
            .tail_due_fn = FlakyCapture.tailDue,
            .tail_cut_fn = FlakyCapture.tailCut,
        };
    }
};

/// The words the rate samples hold. Test helper.
fn arrivedInRateSamples(pacer: *const AssistantPacer) usize {
    var total: usize = 0;
    for (pacer.rate_samples.items) |sample| total += sample.arrived;
    return total;
}

// FXC-4029, from #5673's deep review: a tick that counted new words and then
// failed its emit left `prev_word_backlog` behind, so each retry counted the
// same words again, in the rate samples and in the trace, and the rate they
// gave revealed words sooner.
test "a word reveal whose emit fails on the tick its words arrive counts them once, however often it fails" {
    const alloc = std.testing.allocator;
    const ms = std.time.ns_per_ms;
    for ([_]usize{ 1, 3 }) |failures| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
        defer alloc.free(root);
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "pacer.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "pacer");

        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var flaky = FlakyCapture{ .emit_fails = failures };
        defer flaky.cap.deinit();
        try pacer.enqueue(alloc, "pb01 pb02 pb03 pb04 pb05 pb06 pb07 pb08 pb09 pb10 pb11 pb12\n\n");
        for (0..failures) |index| {
            try std.testing.expectError(error.InjectedEmitFailure, pacer.tick(alloc, @as(i128, @intCast(index)) * ms, flaky.callbacks()));
            try std.testing.expectEqual(@as(usize, 12), pacer.prev_word_backlog);
            try std.testing.expectEqual(@as(usize, 12), arrivedInRateSamples(&pacer));
        }
        // The retry shows the first two words, and a frame later the rate of
        // 12 words, not of a count that grew with each failure, shows two more.
        try pacer.tick(alloc, 4 * ms, flaky.callbacks());
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, flaky.cap.emitted.items, "pb"));
        try pacer.tick(alloc, 20 * ms, flaky.callbacks());
        try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, flaky.cap.emitted.items, "pb"));
        try std.testing.expectEqual(@as(usize, 12), arrivedInRateSamples(&pacer));

        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
        defer file.close(std.testing.io);
        var read_buf: [4096]u8 = undefined;
        var reader = file.reader(std.testing.io, &read_buf);
        const trace = try reader.interface.allocRemaining(alloc, .limited(64 * 1024));
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, trace, "slot_queued"));
    }
}

test "a word reveal whose emit fails after more words arrived counts only those words, once" {
    const alloc = std.testing.allocator;
    const ms = std.time.ns_per_ms;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var flaky = FlakyCapture{};
    defer flaky.cap.deinit();
    try pacer.enqueue(alloc, "pb01 pb02 pb03 pb04 pb05 pb06 pb07 pb08 pb09 pb10 pb11 pb12 ");
    try pacer.tick(alloc, 0, flaky.callbacks());
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, flaky.cap.emitted.items, "pb"));
    try std.testing.expectEqual(@as(usize, 10), pacer.prev_word_backlog);

    try pacer.enqueue(alloc, "pb13 pb14 pb15 pb16 ");
    flaky.emit_fails = 1;
    try std.testing.expectError(error.InjectedEmitFailure, pacer.tick(alloc, 16 * ms, flaky.callbacks()));
    try std.testing.expectEqual(@as(usize, 14), pacer.prev_word_backlog);
    try std.testing.expectEqual(@as(usize, 16), arrivedInRateSamples(&pacer));
    try pacer.tick(alloc, 20 * ms, flaky.callbacks());
    try std.testing.expectEqual(@as(usize, 16), arrivedInRateSamples(&pacer));
}

// FXC-4029: a tail step left the queue, and the reveal was timed, before the
// screen showed it, so a failed show lost the step.
test "a tail step whose show fails stays queued with its reveal untimed, and the retry shows it" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var flaky = FlakyCapture{ .tail_fails = 1 };
    defer flaky.cap.deinit();
    try pacer.setTailAt(alloc, 1, 0, .{ .words = 1 });
    try std.testing.expectError(error.InjectedTailFailure, pacer.tick(alloc, 0, flaky.callbacks()));
    try std.testing.expectEqual(@as(usize, 1), pacer.tail_slots.items.len);
    try std.testing.expectEqual(@as(?i128, null), pacer.last_reveal_ns);

    try pacer.tick(alloc, 4 * std.time.ns_per_ms, flaky.callbacks());
    try std.testing.expectEqualSlices(u64, &.{1}, flaky.cap.tail_ids[0..flaky.cap.tail_count]);
    try std.testing.expectEqual(@as(usize, 0), pacer.tail_slots.items.len);
}

test "a boundary whose tail report fails keeps the tail steps, and the retry reports the last" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var flaky = FlakyCapture{ .tail_fails = 1 };
    defer flaky.cap.deinit();
    try pacer.setTailAt(alloc, 1, 0, .{ .words = 1 });
    try pacer.setTailAt(alloc, 2, 0, .{ .words = 2 });
    try std.testing.expectError(error.InjectedTailFailure, pacer.flushPresentationAtBoundary(alloc, 0, flaky.callbacks()));
    try std.testing.expectEqual(@as(usize, 2), pacer.tail_slots.items.len);

    try pacer.flushPresentationAtBoundary(alloc, 0, flaky.callbacks());
    try std.testing.expectEqualSlices(u64, &.{2}, flaky.cap.tail_ids[0..flaky.cap.tail_count]);
    try std.testing.expectEqual(@as(usize, 0), pacer.tail_slots.items.len);
}

// FXC-4029: the tail steps that arrived were cleared before the rate sample
// that counts them was kept, so a failed sample lost them.
test "tail steps that arrived stay counted when their rate sample cannot be kept" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    try pacer.setTailAt(alloc, 1, 0, .{ .words = 1 });
    try std.testing.expectEqual(@as(usize, 1), pacer.arrived_tail_steps);

    var refusing = testing_allocator.OneShotFailure{ .child = alloc, .fail_index = 0 };
    try std.testing.expectError(error.OutOfMemory, pacer.tick(refusing.allocator(), 0, cap.callbacks()));
    try std.testing.expect(refusing.induced);
    try std.testing.expectEqual(@as(usize, 1), pacer.arrived_tail_steps);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), arrivedInRateSamples(&pacer));
}

// FXC-3986: the edge cases of the arrival times kept for words with no tail
// slot.
test "word arrivals past the list's size join the newest, whose older time shows them sooner, never later" {
    var pacer = AssistantPacer{};
    defer pacer.deinit(std.testing.allocator);
    // One word arrives each millisecond, 70 in all.
    for (0..70) |index| pacer.noteWordBacklog(index + 1, @as(i128, @intCast(index)) * std.time.ns_per_ms);
    try std.testing.expectEqual(max_word_arrivals, pacer.word_arrival_count);
    try std.testing.expectEqual(WordArrival{ .words = 7, .at_ns = 63 * std.time.ns_per_ms }, pacer.word_arrivals[max_word_arrivals - 1]);
    try std.testing.expectEqual(@as(usize, 63), pacer.expiredWordCount(62 * std.time.ns_per_ms + reveal_age_cap_ns));
    try std.testing.expectEqual(@as(usize, 70), pacer.expiredWordCount(63 * std.time.ns_per_ms + reveal_age_cap_ns));
}

test "words that leave the backlog without a reveal leave the arrival list from its front" {
    const ms = std.time.ns_per_ms;
    var pacer = AssistantPacer{};
    defer pacer.deinit(std.testing.allocator);
    pacer.noteWordBacklog(3, 0);
    pacer.noteWordBacklog(7, 10 * ms);
    pacer.noteWordBacklog(12, 20 * ms);
    // Six of the twelve leave: the first arrival's three and three of the
    // second's four.
    pacer.noteWordBacklog(6, 30 * ms);
    try std.testing.expectEqualSlices(WordArrival, &.{ .{ .words = 1, .at_ns = 10 * ms }, .{ .words = 5, .at_ns = 20 * ms } }, pacer.word_arrivals[0..pacer.word_arrival_count]);
    // The same backlog notes nothing, and a larger one adds the new words.
    pacer.noteWordBacklog(6, 40 * ms);
    pacer.noteWordBacklog(8, 50 * ms);
    try std.testing.expectEqualSlices(WordArrival, &.{ .{ .words = 1, .at_ns = 10 * ms }, .{ .words = 5, .at_ns = 20 * ms }, .{ .words = 2, .at_ns = 50 * ms } }, pacer.word_arrivals[0..pacer.word_arrival_count]);
}

test "a reveal drops its words from the front of the arrival list, across arrivals and past its end" {
    const ms = std.time.ns_per_ms;
    var pacer = AssistantPacer{};
    defer pacer.deinit(std.testing.allocator);
    pacer.noteWordBacklog(2, 0);
    pacer.noteWordBacklog(5, 5 * ms);
    pacer.noteWordBacklog(9, 10 * ms);
    pacer.dropOldestWords(0);
    try std.testing.expectEqual(@as(usize, 3), pacer.word_arrival_count);
    // Two whole arrivals and one word of the third.
    pacer.dropOldestWords(6);
    try std.testing.expectEqualSlices(WordArrival, &.{.{ .words = 3, .at_ns = 10 * ms }}, pacer.word_arrivals[0..pacer.word_arrival_count]);
    pacer.dropOldestWords(10);
    try std.testing.expectEqual(@as(usize, 0), pacer.word_arrival_count);
}

// An arrival time kept past them would make the next words show early.
test "clear, discardPendingText, and a tick with a tail slot forget the word arrivals" {
    const alloc = std.testing.allocator;
    for ([_]enum { clear, discard_pending_text, tail_slot }{ .clear, .discard_pending_text, .tail_slot }) |reset| {
        errdefer std.debug.print("reset {t}\n", .{reset});
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();
        try pacer.enqueue(alloc, "pa01 pa02 pa03 pa04 pa05 pa06 ");
        try pacer.tick(alloc, 0, cap.callbacks());
        try std.testing.expectEqual(@as(usize, 1), pacer.word_arrival_count);
        switch (reset) {
            .clear => pacer.clear(alloc),
            .discard_pending_text => pacer.discardPendingText(),
            .tail_slot => {
                try pacer.setTailAt(alloc, 1, reveal_frame_ns, .{ .words = 1 });
                try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
                pacer.dropTail();
            },
        }
        try std.testing.expectEqual(@as(usize, 0), pacer.word_arrival_count);
    }
}

test "deferred presentation failure clears deferred_presentation, traces, and does not fail tick" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |return_error| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
        defer alloc.free(root);
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "pacer-fail.log" });
        defer alloc.free(trace_path);

        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "pacer");

        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();
        const Finish = struct {
            return_error: bool,
            calls: usize = 0,

            fn run(raw: *anyopaque, _: DeferredPresentation) !FinishResult {
                const self: *@This() = @ptrCast(@alignCast(raw));
                self.calls += 1;
                if (self.return_error) return error.InjectedPresentationCallbackError;
                return .{ .presentation_failed = error.InjectedPresentationFailure };
            }
        };
        var finish = Finish{ .return_error = return_error };
        var callbacks = cap.callbacks();
        callbacks.finish_ctx = &finish;
        callbacks.finish_fn = Finish.run;
        try pacer.enqueue(alloc, "tail");
        try std.testing.expect(pacer.deferFinish(.{ .is_assistant = true, .terminal_outcome = .completed }));

        try pacer.tick(alloc, 0, callbacks);
        try std.testing.expect(pacer.deferred_presentation == null);
        try std.testing.expect(!pacer.hasPending());
        try std.testing.expectEqual(@as(usize, 1), finish.calls);

        try pacer.tick(alloc, reveal_frame_ns, callbacks);
        try std.testing.expectEqual(@as(usize, 1), finish.calls);

        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
        defer file.close(std.testing.io);
        var read_buf: [4096]u8 = undefined;
        var reader = file.reader(std.testing.io, &read_buf);
        const trace = try reader.interface.allocRemaining(alloc, .limited(64 * 1024));
        defer alloc.free(trace);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "deferred finish presentation failed"));
    }
}

test "finished presentation closes an incomplete text tail" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    try pacer.enqueue(alloc, "body \xe2\x82");
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expect(pacer.hasPending());
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));
    try pacer.tick(alloc, 1, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expect(std.unicode.utf8ValidateSlice(cap.emitted.items));
    try pacer.tick(alloc, 2, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
}

test "deferFinish defers and fires when buffer drains" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "hi");

    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);

    const deferred = pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn }));
    try std.testing.expect(deferred);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("hi", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expect(pacer.deferred_presentation == null);
}

test "deferFinish carries summary only after pending text drains" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "hi");

    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    const summary: types.TurnSummary = .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    };

    const deferred = pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn, .summary = summary }));
    try std.testing.expect(deferred);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("hi", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expectEqual(@as(u64, 5_000), cap.finish_summary.?.token_progress.output_tokens);
    try std.testing.expectEqual(@as(u64, 130_000), cap.finish_summary.?.turn_duration_ms);
}

test "presentation boundary emits text before deferred finish" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "tail");
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    const summary: types.TurnSummary = .{
        .thinking_duration_ms = 1_000,
        .turn_duration_ms = 2_000,
        .token_progress = .{ .output_tokens = 3 },
    };

    try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{
        .turn = turn,
        .summary = summary,
        .terminal_outcome = .completed,
    })));

    try pacer.flushPresentationAtBoundary(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("tail", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expectEqual(@as(u64, 3), cap.finish_summary.?.token_progress.output_tokens);
    try std.testing.expect(!pacer.hasPending());
}

test "completed assistant summary is the only deferred presentation tail" {
    const alloc = std.testing.allocator;
    const summary: types.TurnSummary = .{
        .thinking_duration_ms = 1_000,
        .turn_duration_ms = 2_000,
        .token_progress = .{ .input_tokens = 50_000, .output_tokens = 20_000 },
    };

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        try pacer.enqueue(alloc, "tail");
        const turn = try makeAssistantTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{
            .turn = turn,
            .summary = summary,
            .terminal_outcome = .completed,
        })));
        try std.testing.expect(pacer.hasCompletedAssistantPresentationTail());
        try std.testing.expectEqual(summary.token_progress, pacer.completedAssistantPresentationTokenProgress().?);
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        try pacer.enqueue(alloc, "error bytes");
        try std.testing.expect(!pacer.hasCompletedAssistantPresentationTail());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        try pacer.enqueue(alloc, "tail");
        const turn = try makeAssistantTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{
            .turn = turn,
            .terminal_outcome = .completed,
        })));
        try std.testing.expect(!pacer.hasCompletedAssistantPresentationTail());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        try pacer.enqueue(alloc, "tail");
        const turn = try makeAssistantTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{
            .turn = turn,
            .summary = summary,
            .terminal_outcome = .failed,
        })));
        try std.testing.expect(!pacer.hasCompletedAssistantPresentationTail());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        try pacer.enqueue(alloc, "tail");
        const turn = try makeCompactedTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{
            .turn = turn,
            .summary = summary,
            .terminal_outcome = .completed,
        })));
        try std.testing.expect(!pacer.hasCompletedAssistantPresentationTail());
    }

    {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        try pacer.enqueue(alloc, "tail");
        const turn = try makeAssistantTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{
            .turn = turn,
            .summary = summary,
            .terminal_outcome = .interrupted,
        })));
        try std.testing.expect(!pacer.hasCompletedAssistantPresentationTail());
    }
}

const held_call: types.ModelCallRecord = .{
    .at_ms = 1_000,
    .elapsed_ms = 900,
    .provider = "gateway",
    .model = "openai/gpt-5.4",
    .generation_id = "gen_held",
};

test "a held call line waits for the text before it and lands before a deferred finish" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // With nothing pending the caller writes the line itself.
    try std.testing.expect(!try pacer.holdModelCall(alloc, held_call));
    try std.testing.expect(!pacer.hasPending());

    try pacer.enqueue(alloc, "reply\x1b[1");
    try std.testing.expect(try pacer.holdModelCall(alloc, held_call));
    try pacer.tick(alloc, 0, cap.callbacks());
    // The incomplete tail is still pending, so the line still waits.
    try std.testing.expectEqualStrings("reply", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 0), cap.call_count);
    try std.testing.expect(pacer.hasPending());

    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));
    try pacer.tick(alloc, 1, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.call_count);
    try std.testing.expectEqual(cap.emitted.items.len, cap.call_emitted_lens[0]);
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expectEqual(@as(usize, 1), cap.calls_at_finish);
    try std.testing.expect(!pacer.hasPending());
}

test "a presentation boundary writes held call lines after the text they waited for" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "first");
    try std.testing.expect(try pacer.holdModelCall(alloc, held_call));
    try pacer.enqueue(alloc, " second");
    try std.testing.expect(try pacer.holdModelCall(alloc, held_call));
    try pacer.flushPresentationAtBoundary(alloc, 0, cap.callbacks());

    try std.testing.expectEqualStrings("first second", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 2), cap.call_count);
    try std.testing.expectEqual(@as(usize, 12), cap.call_emitted_lens[0]);
    try std.testing.expectEqual(@as(usize, 12), cap.call_emitted_lens[1]);
    try std.testing.expect(!pacer.hasPending());
}

test "clear drops a held call line with the text it waited for" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "text");
    try std.testing.expect(try pacer.holdModelCall(alloc, held_call));
    pacer.clear(alloc);
    try std.testing.expect(!pacer.hasPending());
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.call_count);
}

test "clear drops pending and deferred presentation" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);

    try pacer.enqueue(alloc, "lots of text");
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    _ = pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn }));

    try std.testing.expect(pacer.hasPending());
    pacer.clear(alloc);
    try std.testing.expect(!pacer.hasPending());
}

test "visual epoch discard drops deferred presentation, pending text, and tail slots" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    try pacer.enqueue(alloc, "stale presentation");
    try pacer.setTail(alloc, 1);
    try std.testing.expect(try pacer.holdModelCall(alloc, held_call));
    try std.testing.expect(pacer.deferFinish(.{ .is_assistant = true, .terminal_outcome = .completed }));

    pacer.discardDeferredPresentationForVisualEpoch(alloc);
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expect(pacer.deferred_presentation == null);
    try std.testing.expect(!pacer.hasTail());
}

test "takeDeferredSaveFailure claims save_failure once before normal finish or drop" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "hello");
    try std.testing.expect(pacer.deferFinish(.{ .save_failure = error.FileTooBig }));
    try std.testing.expectEqual(@as(?anyerror, error.FileTooBig), pacer.takeDeferredSaveFailure());
    try std.testing.expectEqual(@as(?anyerror, null), pacer.takeDeferredSaveFailure());

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expectEqual(@as(?anyerror, null), cap.finish_save_failure);
    try std.testing.expectEqual(@as(?anyerror, null), pacer.takeDeferredSaveFailure());
}

test "ANSI-styled block emits atomically" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[1mhi\x1b[22m!");

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("\x1b[1mhi\x1b[22m!", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 0), pacer.pending.items.len);
}

test "incomplete ANSI sequence at tail is held until completion arrives" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "x\x1b[1");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.tick(alloc, 3_000_000, cap.callbacks());
    try std.testing.expectEqualStrings("x", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 3), pacer.pending.items.len);

    try pacer.enqueue(alloc, "my");
    try pacer.tick(alloc, 100_000_000, cap.callbacks());
    try std.testing.expectEqualStrings("x\x1b[1my", cap.emitted.items);
}

test "an escape with an intermediate byte emits whole, at once or when its final byte arrives" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "a\x1b(Bb");
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("a\x1b(Bb", cap.emitted.items);

    try pacer.enqueue(alloc, "c\x1b(");
    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqualStrings("a\x1b(Bbc", cap.emitted.items);
    try pacer.enqueue(alloc, "Bd");
    try pacer.tick(alloc, 2 * reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqualStrings("a\x1b(Bbc\x1b(Bd", cap.emitted.items);

    // A byte that ends no escape cuts it short, and nothing waits on it.
    try pacer.enqueue(alloc, "\x1b((\ne");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, 3 * reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqualStrings("a\x1b(Bbc\x1b(Bd\x1b((\ne", cap.emitted.items);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);
}

test "theme-supplied inline code color is restored across rendered blocks" {
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var custom = shared_theme.fx_dark;
    custom.inline_code_open = "\x1b[38;2;130;210;206m";
    shared_theme.activate(custom);

    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[38;2;130;210;206mcode");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\x1b[39m done");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    try std.testing.expect(std.mem.find(
        u8,
        cap.emitted.items,
        "code\x1b[0m\x1b[38;2;130;210;206m\x1b[39m done",
    ) != null);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);
}

test "code style is restored across rendered blocks" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[38;5;255mcode");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\x1b[39m done");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "code\x1b[0m\x1b[38;5;255m\x1b[39m done") != null);
    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "\x1b[39m") != null);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);
}

test "light code style is restored across rendered blocks" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[38;5;235mcode");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\x1b[39m done");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    try std.testing.expect(std.mem.find(
        u8,
        cap.emitted.items,
        "code\x1b[0m\x1b[38;5;235m\x1b[39m done",
    ) != null);
    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "\x1b[39m") != null);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);
}

test "theme change retints active code before the next block" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[38;5;255mcode");
    try pacer.tick(alloc, 0, cap.callbacks());
    const emitted_before_theme_change = cap.emitted.items.len;

    // Production flips the active theme first; the pacer's restore re-resolves
    // theme-owned opens against it.
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(shared_theme.fx_light);
    try pacer.retintForTheme(alloc, shared_theme.fx_dark, shared_theme.fx_light);
    try pacer.enqueue(alloc, "\x1b[39m");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    const after_theme_change = cap.emitted.items[emitted_before_theme_change..];
    try std.testing.expect(std.mem.find(u8, after_theme_change, "\x1b[0m\x1b[38;5;235m") != null);
    try std.testing.expect(std.mem.find(u8, after_theme_change, "\x1b[38;5;255m") == null);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);
}

test "theme change retints a queued inline code opener before it is emitted" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "x\x1b[38;5;235mcode\x1b[39m");
    try pacer.retintForTheme(alloc, shared_theme.fx_light, shared_theme.fx_dark);
    try pacer.tick(alloc, 0, cap.callbacks());

    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "\x1b[38;5;255m") != null);
    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "\x1b[38;5;235m") == null);
}

test "a paced tail's closes end the spans their new opens begin on a live flip, also over two flips" {
    // From #5311's gate: the transcript's retint gives each span it
    // rewrites the close of its new open. The restore replays the retinted
    // log, so the pacer's tail gives its closes the new opens' closes too,
    // from the spans the log left open (FXC-3667).
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const Theme = shared_theme.Theme;
    const Pair = struct { before: []const u8, after: []const u8 };
    for ([_]Pair{
        .{ .before = "\x1b[38;5;1m", .after = "\x1b[1;38;5;2m" },
        .{ .before = "\x1b[1;38;5;1m", .after = "\x1b[38;5;2m" },
    }) |pair| {
        errdefer std.debug.print("{f} to {f}\n", .{ std.ascii.hexEscape(pair.before, .lower), std.ascii.hexEscape(pair.after, .lower) });
        var before: Theme = shared_theme.fx_dark;
        before.name = "probe-before";
        before.hint_style = pair.before;
        var after: Theme = shared_theme.fx_dark;
        after.name = "probe-after";
        after.hint_style = pair.after;
        const close = shared_theme.closingFor(pair.before);
        const reply = try std.mem.concat(alloc, u8, &.{ pair.before, "one two three four five six seven eight nine ten", close, " Z" });
        defer alloc.free(reply);
        const drawn = try pacedAcrossFlips(alloc, reply, &[_]Theme{ before, after }, &[_]usize{1});
        defer alloc.free(drawn);
        // The next write can start with the restore, so the close is
        // followed by the space only.
        const paired = try std.mem.concat(alloc, u8, &.{ "ten", shared_theme.closingFor(pair.after), " " });
        defer alloc.free(paired);
        try std.testing.expect(std.mem.find(u8, drawn, paired) != null);
        const direct = try std.mem.concat(alloc, u8, &.{ pair.after, "one two three four five six seven eight nine ten", shared_theme.closingFor(pair.after), " Z" });
        defer alloc.free(direct);
        try expectSameCells(alloc, direct, drawn);
    }

    // A heading around inline code, switched twice while it streams: from a
    // code that sets only a background, to a bold one, to an italic one.
    // Each cell draws as a render in the last theme does.
    var themes: [3]Theme = .{ shared_theme.fx_dark, shared_theme.fx_dark, shared_theme.fx_dark };
    const headings = [3][]const u8{ "\x1b[38;5;196m", "\x1b[1;38;5;21m", "\x1b[3;38;5;21m" };
    const codes = [3][]const u8{ "\x1b[48;5;94m", "\x1b[1;38;5;30m", "\x1b[3;38;5;226m" };
    for (&themes, 0..) |*theme, index| {
        theme.name = ([_][]const u8{ "probe-a", "probe-b", "probe-c" })[index];
        theme.heading_open = headings[index];
        theme.inline_code_open = codes[index];
    }
    const head = "HEAD01 HEAD02 HEAD03 HEAD04 HEAD05 HEAD06 HEAD07 HEAD08 HEAD09 HEAD10 ";
    const code = "CODE01 CODE02 CODE03 CODE04 CODE05 CODE06 CODE07 CODE08 CODE09 CODE10 CODE11 CODE12 CODE13 CODE14 CODE15 CODE16 CODE17 CODE18 CODE19 CODE20";
    const tail = " HEAD11 HEAD12 HEAD13 HEAD14 HEAD15 HEAD16 HEAD17 HEAD18 HEAD19 HEAD20";
    var heading: [3][]u8 = undefined;
    for (&heading, 0..) |*bytes, index| {
        bytes.* = try std.mem.concat(alloc, u8, &.{ "\x1b[1m", headings[index], head, codes[index], code, shared_theme.closingFor(codes[index]), headings[index], tail, shared_theme.closingFor(headings[index]), "\x1b[22m" });
    }
    defer for (heading) |bytes| alloc.free(bytes);
    for (2..7) |second| {
        errdefer std.debug.print("second flip at tick {d}\n", .{second});
        const drawn = try pacedAcrossFlips(alloc, heading[0], &themes, &[_]usize{ 0, second });
        defer alloc.free(drawn);
        try expectSameCells(alloc, heading[2], drawn);
    }
}

test "a flip while whole spans wait in the paced tail draws every line as a render in the new theme" {
    // From #5311's deep review (BUG3): a flip from a plain inline code style
    // to a bold one while lines with inline code still waited gave their
    // opens the bold and kept their old closes, so bold leaked into the rest
    // of three lines.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var dark: shared_theme.Theme = shared_theme.fx_dark;
    dark.name = "fliptest-dark";
    dark.inline_code_open = "\x1b[38;5;26m";
    var light: shared_theme.Theme = shared_theme.fx_dark;
    light.name = "fliptest-light";
    light.inline_code_open = "\x1b[1;38;5;26m";
    const themes = [_]shared_theme.Theme{ dark, light };
    var reply: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&reply) |*bytes| bytes.deinit(alloc);
    for (&reply, themes) |*bytes, theme| {
        for (0..25) |line| {
            for (0..28) |word| try bytes.print(alloc, "p{d} ", .{word});
            try bytes.print(alloc, "{s}code_{d}{s} tail_{d}\n", .{ theme.inline_code_open, line, shared_theme.closingFor(theme.inline_code_open), line });
        }
    }
    for ([_]usize{ 1, 3, 9 }) |flip_tick| {
        errdefer std.debug.print("flip at tick {d}\n", .{flip_tick});
        const drawn = try pacedAcrossFlips(alloc, reply[0].items, &themes, &[_]usize{flip_tick});
        defer alloc.free(drawn);
        try expectSameCellsOnRows(alloc, reply[1].items, drawn, 26);
    }
}

/// Checks that `got` draws the cells of `want`, each with its whole style,
/// on the first `rows` rows, with each line break taken as a new row's
/// start. Test helper.
fn expectSameCellsOnRows(alloc: Allocator, want: []const u8, got: []const u8, rows: u16) !void {
    const cols: u16 = 200;
    var grids: [2]vt_emulator.Grid = undefined;
    for (&grids, [_][]const u8{ want, got }, 0..) |*grid, bytes, made| {
        errdefer for (grids[0..made]) |*done| done.deinit();
        grid.* = try vt_emulator.Grid.init(alloc, cols, rows);
        const crlf = try std.mem.replaceOwned(u8, alloc, bytes, "\n", "\r\n");
        defer alloc.free(crlf);
        try grid.feed(crlf);
    }
    defer for (&grids) |*grid| grid.deinit();
    var row: u16 = 1;
    while (row <= rows) : (row += 1) {
        var col: u16 = 1;
        while (col <= cols) : (col += 1) {
            const expected = grids[0].cellAt(row, col).?;
            const actual = grids[1].cellAt(row, col).?;
            errdefer std.debug.print("row {d} col {d} '{u}': want {any} got {any}\n", .{ row, col, expected.codepoint, expected.style, actual.style });
            try std.testing.expectEqual(expected.codepoint, actual.codepoint);
            try std.testing.expect(expected.style.eql(actual.style));
        }
    }
}

/// Paces `reply` drawn in `themes[0]`, flips to the next theme at each tick
/// of `flip_ticks`, as a live theme change does, with the transcript's retint
/// of the text already shown, and returns what the transcript then holds.
/// Caller owns the returned bytes. Test helper.
fn pacedAcrossFlips(alloc: Allocator, reply: []const u8, themes: []const shared_theme.Theme, flip_ticks: []const usize) ![]u8 {
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    shared_theme.activate(themes[0]);
    try pacer.enqueue(alloc, reply);
    var now: i128 = 0;
    var flips: usize = 0;
    var tick: usize = 0;
    while (flips < flip_ticks.len or pacer.hasPending()) : (tick += 1) {
        if (tick > 5000) return error.TestUnexpectedResult;
        while (flips < flip_ticks.len and flip_ticks[flips] == tick) : (flips += 1) {
            const from = themes[flips];
            const to = themes[flips + 1];
            shared_theme.activate(to);
            var buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
            const map = theme_retint.tokens(from, to, &buf);
            if (try theme_retint.rewrite(alloc, cap.emitted.items, map)) |retinted| {
                defer alloc.free(retinted);
                cap.emitted.clearRetainingCapacity();
                try cap.emitted.appendSlice(std.testing.allocator, retinted);
            }
            try pacer.retintForTheme(alloc, from, to);
        }
        try pacer.tick(alloc, now, cap.callbacks());
        now += reveal_frame_ns;
    }
    return alloc.dupe(u8, cap.emitted.items);
}

/// Checks that `got` draws the characters of `want` on one row, each with
/// the whole style `want` gives it. Test helper.
fn expectSameCells(alloc: Allocator, want: []const u8, got: []const u8) !void {
    const cols: u16 = 300;
    var want_grid = try vt_emulator.Grid.init(alloc, cols, 1);
    defer want_grid.deinit();
    try want_grid.feed(want);
    var got_grid = try vt_emulator.Grid.init(alloc, cols, 1);
    defer got_grid.deinit();
    try got_grid.feed(got);
    var col: u16 = 1;
    while (col <= cols) : (col += 1) {
        const expected = want_grid.cellAt(1, col).?;
        const actual = got_grid.cellAt(1, col).?;
        errdefer std.debug.print("col {d} '{u}': want {any} got {any}\n", .{ col, expected.codepoint, expected.style, actual.style });
        try std.testing.expectEqual(expected.codepoint, actual.codepoint);
        try std.testing.expect(expected.style.eql(actual.style));
    }
}

/// Shows `first` under `before`, flips the theme to `after` as a live theme
/// change does, and returns what the pacer writes for the next text, "B".
/// Caller owns the returned bytes.
fn emittedAfterLiveFlip(alloc: Allocator, before: shared_theme.Theme, after: shared_theme.Theme, first: []const u8) ![]u8 {
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(before);
    try pacer.enqueue(alloc, first);
    try pacer.tick(alloc, 0, cap.callbacks());
    const shown = cap.emitted.items.len;
    shared_theme.activate(after);
    try pacer.retintForTheme(alloc, before, after);
    try pacer.enqueue(alloc, "B");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());
    return alloc.dupe(u8, cap.emitted.items[shown..]);
}

/// The style the terminal engine gives the first cell that holds `char`
/// after it draws `bytes` on one row. Test helper.
fn cellStyleOf(alloc: Allocator, bytes: []const u8, char: u21) !vt_emulator.Style {
    const cols: u16 = 80;
    var grid = try vt_emulator.Grid.init(alloc, cols, 1);
    defer grid.deinit();
    try grid.feed(bytes);
    var col: u16 = 1;
    while (col <= cols) : (col += 1) {
        const cell = grid.cellAt(1, col).?;
        if (cell.codepoint == char) return cell.style;
    }
    return error.TestUnexpectedResult;
}

/// Checks that a cell drawn after `restore` on a reset row looks as one
/// drawn after `original`, as the terminal engine draws them. Test helper.
fn expectRestoreDrawsAsOriginal(alloc: Allocator, original: []const u8, restore: []const u8) !void {
    const first = try std.mem.concat(alloc, u8, &.{ original, "X" });
    defer alloc.free(first);
    const again = try std.mem.concat(alloc, u8, &.{ "\x1b[0m", restore, "X" });
    defer alloc.free(again);
    try std.testing.expect((try cellStyleOf(alloc, first, 'X')).eql(try cellStyleOf(alloc, again, 'X')));
}

/// The restore a pacer writes after `ESC[0m` once it showed `text`, written
/// into `buf`. Test helper.
fn logRestoreAfter(text: []const u8, buf: *[RestoreLog.max_bytes]u8) []const u8 {
    var pacer = AssistantPacer{};
    pacer.updateSgrFromEmitted(text);
    return buf[0..pacer.restore_log.writeRestore(buf)];
}

// From #6019's deep review (FXC-4307): a tick that ended inside a quote's
// rail or a list's marker made the next one start with a reset and the
// restore log, whose closed dim spans from the lines before ended the
// wrap's skip of the restore early. So the wrap took a close inside the
// restore for the rail's, missed the list marker after it, and drew the
// item's rows as plain quote rows: rows that start under the rail, a
// bullet alone on its row, and a mark on a tab's blanks.
test "a paced quoted list draws the rows of the text it paces wherever a tick ends" {
    const alloc = std.testing.allocator;
    const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
    const rail = "\x1b[2m\xe2\x94\x82 \x1b[22m";
    const bullet = "\x1b[2m\xe2\x80\xa2 \x1b[22m";
    const box = "\x1b[2m\xe2\x98\x90 \x1b[22m";
    const text = rail ++ bullet ++ "first item alpha beta gamma\n" ++
        rail ++ "\x1b[2m12.\x1b[22m " ++ box ++ "task alpha beta gamma\n" ++
        rail ++ bullet ++ "superlongwordthatwr more words here\n" ++
        rail ++ bullet ++ "\t\u{301}abc def ghi";
    for ([_]u16{ 14, 22 }) |cols| {
        const want = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, text, cols, null);
        defer alloc.free(want);
        const want_cells = try cellsWithoutEscapes(alloc, want);
        defer alloc.free(want_cells);
        for (1..text.len) |split| {
            if (AssistantPacer.emittablePrefixLenInSlice(text[0..split]) != split) continue;
            var pacer: AssistantPacer = .{};
            defer pacer.deinit(alloc);
            var cap: TestCapture = .{};
            defer cap.deinit();
            try pacer.enqueue(alloc, text);
            try pacer.emitLen(cap.callbacks(), split);
            try pacer.emitLen(cap.callbacks(), text.len - split);
            const got = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, cap.emitted.items, cols, null);
            defer alloc.free(got);
            const got_cells = try cellsWithoutEscapes(alloc, got);
            defer alloc.free(got_cells);
            errdefer std.debug.print("tick ends after {f} at {d} columns\n", .{ std.zig.fmtString(text[0..split]), cols });
            try std.testing.expectEqualStrings(want_cells, got_cells);
        }
    }
}

// From #6084's deep review (FXC-4335): the wrap took the `ESC[22m` of a
// bold and italic theme's marker close, `ESC[39m ESC[22m ESC[23m`, for the
// whole close; a tick between two SGRs of such a close dropped the marker;
// and the restore log's closed dim spans from the lines before made the
// wrap find a close in a level-6 heading that starts as a rail, a bullet,
// or a box does, so the heading's rows took a marker's indent.
test "a paced reply draws the rows of the text it paces in every marker style wherever ticks end" {
    const alloc = std.testing.allocator;
    const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
    const opens = [_][]const u8{
        "",
        "\x1b[38;2;200;100;50m",
        "\x1b[1;38;2;200;100;50m",
        "\x1b[1;3;38;2;200;100;50m",
        "\x1b[1;3;38;2;200;100;50;48;2;10;20;30m",
        "\x1b[3;48;2;10;20;30m",
    };
    for (opens) |open| {
        var theme = shared_theme.fx_dark;
        theme.quote_open = open;
        theme.list_marker_open = open;
        shared_theme.activate(theme);
        defer shared_theme.activate(shared_theme.fx_dark);
        const marker_open = if (open.len == 0) "\x1b[2m" else open;
        const marker_close = if (open.len == 0) "\x1b[22m" else shared_theme.closingFor(open);
        const rail = try std.mem.concat(alloc, u8, &.{ marker_open, "\xe2\x94\x82 ", marker_close });
        defer alloc.free(rail);
        const bullet = try std.mem.concat(alloc, u8, &.{ marker_open, "\xe2\x80\xa2 ", marker_close });
        defer alloc.free(bullet);
        const box = "\x1b[2m\xe2\x98\x90 \x1b[22m";
        const text = try std.mem.concat(alloc, u8, &.{
            rail,
            bullet,
            "first item alpha beta gamma\n",
            rail,
            marker_open,
            "12.",
            marker_close,
            " " ++ box,
            "task alpha beta gamma\n",
            rail,
            rail,
            bullet,
            "nested item alpha beta\n",
            marker_open,
            "3.",
            marker_close,
            " plain item alpha beta\n",
            "\x1b[2m\xe2\x94\x82 heading alpha beta gamma\x1b[22m\n",
            "\x1b[2m\xe2\x80\xa2 heading alpha beta gamma\x1b[22m\n",
            "\x1b[2m\xe2\x98\x90 heading alpha beta gamma\x1b[22m\n",
            rail,
            "\x1b[2m\xe2\x94\x82 quoted heading alpha\x1b[22m",
        });
        defer alloc.free(text);
        for ([_]u16{ 14, 22 }) |cols| {
            const want = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, text, cols, null);
            defer alloc.free(want);
            const want_cells = try cellsWithoutEscapes(alloc, want);
            defer alloc.free(want_cells);
            errdefer std.debug.print("theme marker open {f} at {d} columns\n", .{ std.zig.fmtString(open), cols });
            for (1..text.len) |split| {
                if (AssistantPacer.emittablePrefixLenInSlice(text[0..split]) != split) continue;
                errdefer std.debug.print("tick ends after {f}\n", .{std.zig.fmtString(text[0..split])});
                try expectPacedCells(alloc, text, &.{ split, text.len - split }, cols, want_cells);
            }
            // A tick after every character and SGR, so restores come
            // between every two SGRs of a close.
            var units: std.ArrayList(usize) = .empty;
            defer units.deinit(alloc);
            var at: usize = 0;
            while (at < text.len) {
                const len = AssistantPacer.firstCompleteUnitLen(text[at..]);
                try units.append(alloc, len);
                at += len;
            }
            try expectPacedCells(alloc, text, units.items, cols, want_cells);
        }
    }
}

// From #6237's gate (FXC-4409): under a theme whose quote rails and list
// markers are bold and italic, a line with six or more rails passes the
// restore log's bound, and the collapse's restore writes bold and italic
// apart from the slot's escape, which a flip retints otherwise than the
// text. The log then stayed collapsed until a reset, so each later marker's
// restore held the lines before it again, and the deep quoted items lost
// their rails and indent with no flip at all (FXC-4335).
test "a paced reply keeps deep quoted list rows under a bold italic marker theme after its log collapses" {
    const alloc = std.testing.allocator;
    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var theme = shared_theme.fx_dark;
    theme.quote_open = "\x1b[1;3;38;2;200;100;50m";
    theme.list_marker_open = "\x1b[1;3;38;2;100;200;50m";
    shared_theme.activate(theme);
    var markdown: std.ArrayList(u8) = .empty;
    defer markdown.deinit(alloc);
    for ([_]usize{ 6, 7 }) |depth| for (1..4) |k| {
        for (0..depth) |_| try markdown.appendSlice(alloc, "> ");
        try markdown.print(alloc, "- d{d}k{d} alpha `code` beta **gamma** delta epsilon zeta eta theta\n", .{ depth, k });
        for (0..depth) |_| try markdown.appendSlice(alloc, "> ");
        try markdown.print(alloc, "{d}. d{d}k{d}o alpha beta *gamma* delta epsilon zeta eta\n", .{ 9 + k, depth, k });
    };
    var processor: assistant_presentation.MarkdownProcessor = .{};
    defer processor.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try processor.push(alloc, markdown.items, &text);
    try processor.flush(alloc, &text);
    // The log collapses on such a line.
    var reader: AssistantPacer = .{};
    defer reader.deinit(alloc);
    var collapsed = false;
    var line_start: usize = 0;
    for (text.items, 0..) |byte, index| {
        if (byte != '\n') continue;
        reader.updateSgrFromEmitted(text.items[line_start..index]);
        collapsed = collapsed or reader.restore_log.collapsed;
        reader.updateSgrFromEmitted("\n");
        line_start = index + 1;
    }
    try std.testing.expect(collapsed);
    const cols: u16 = 46;
    const want = try @import("../render_engine/assistant_wrap.zig").wrapTranscriptAssistantTextInterruptible(alloc, text.items, cols, null);
    defer alloc.free(want);
    const want_cells = try cellsWithoutEscapes(alloc, want);
    defer alloc.free(want_cells);
    // Ticks of two lines each, as the reply streams.
    var lens: std.ArrayList(usize) = .empty;
    defer lens.deinit(alloc);
    var tick_start: usize = 0;
    var line_ends: usize = 0;
    for (text.items, 0..) |byte, index| {
        if (byte != '\n') continue;
        line_ends += 1;
        if (line_ends % 2 != 0) continue;
        try lens.append(alloc, index + 1 - tick_start);
        tick_start = index + 1;
    }
    if (tick_start < text.items.len) try lens.append(alloc, text.items.len - tick_start);
    try expectPacedCells(alloc, text.items, lens.items, cols, want_cells);
    // A tick after every character and SGR, so a restore comes inside each
    // marker.
    lens.clearRetainingCapacity();
    var at: usize = 0;
    while (at < text.items.len) {
        const len = AssistantPacer.firstCompleteUnitLen(text.items[at..]);
        try lens.append(alloc, len);
        at += len;
    }
    try expectPacedCells(alloc, text.items, lens.items, cols, want_cells);
}

// From #6237's gate (FXC-4409): a collapse can come between two SGRs of a
// slot's close, and the retint pairs a close only when it reads all of it,
// so the passes over the dropped SGRs hold the plain closes they end with
// and read them with the SGRs after the collapse.
test "a line that collapses its restore log inside a slot's close still forgets the log at its end" {
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const marker_open = "\x1b[1;3;38;2;90;90;90m";
    var theme = shared_theme.fx_dark;
    theme.list_marker_open = marker_open;
    shared_theme.activate(theme);
    const marker = marker_open ++ "\u{2022} " ++ comptime shared_theme.closingFor(marker_open) ++ "item";
    var collapses: usize = 0;
    for (200..257) |fill| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.testing.allocator);
        // Closed spans of 14 and 15 SGR bytes, about `fill` of them, so
        // the marker's open and close cross the log's bound at each SGR.
        var left = fill;
        while (left >= 14) {
            const long = left % 14 != 0 and left >= 15;
            try text.appendSlice(std.testing.allocator, if (long) "\x1b[38;5;10mw\x1b[39m " else "\x1b[38;5;1mw\x1b[39m ");
            left -= if (long) 15 else 14;
        }
        try text.appendSlice(std.testing.allocator, marker);
        errdefer std.debug.print("text: \"{f}\"\n", .{std.zig.fmtString(text.items)});
        var reader: AssistantPacer = .{};
        defer reader.deinit(std.testing.allocator);
        reader.updateSgrFromEmitted(text.items);
        if (reader.restore_log.collapsed) collapses += 1;
        reader.updateSgrFromEmitted("\n");
        try std.testing.expect(!reader.restore_log.collapsed);
        try std.testing.expectEqual(@as(usize, 0), reader.restore_log.len);
    }
    try std.testing.expect(collapses >= 15);
}

// From #6135's ship gate (FXC-4358): deep enough in quote rails, the SGRs
// of a line pass the restore log's limit, and the log collapses to the
// state it leaves, so the wrap cannot read its restore exactly. A tick
// between two SGRs of the bullet's close then left the rest of the close
// after an unread restore, which the wrap did not look past, and the
// item's rows lost their indent.
test "a paced quoted list keeps its markers wherever a tick ends once its restore log passed its limit" {
    const alloc = std.testing.allocator;
    const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
    const opens = [_][]const u8{
        "\x1b[1;38;2;200;100;50m",
        "\x1b[1;3;38;2;200;100;50m",
        "\x1b[1;3;38;2;200;100;50;48;2;10;20;30m",
    };
    for (opens) |open| for (4..9) |depth| {
        var theme = shared_theme.fx_dark;
        theme.quote_open = open;
        theme.list_marker_open = open;
        shared_theme.activate(theme);
        defer shared_theme.activate(shared_theme.fx_dark);
        const close = shared_theme.closingFor(open);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        for (0..2) |line| {
            if (line > 0) try text.append(alloc, '\n');
            for (0..depth) |_| {
                try text.appendSlice(alloc, open);
                try text.appendSlice(alloc, "\xe2\x94\x82 ");
                try text.appendSlice(alloc, close);
            }
            try text.appendSlice(alloc, open);
            try text.appendSlice(alloc, "\xe2\x80\xa2 ");
            try text.appendSlice(alloc, close);
            try text.appendSlice(alloc, "item alpha beta gamma delta epsilon");
        }
        const cols: u16 = @intCast(2 * depth + 16);
        const want = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, text.items, cols, null);
        defer alloc.free(want);
        const want_cells = try cellsWithoutEscapes(alloc, want);
        defer alloc.free(want_cells);
        errdefer std.debug.print("theme marker open {f} at depth {d}\n", .{ std.zig.fmtString(open), depth });
        for (1..text.items.len) |split| {
            if (AssistantPacer.emittablePrefixLenInSlice(text.items[0..split]) != split) continue;
            errdefer std.debug.print("tick ends after {f}\n", .{std.zig.fmtString(text.items[0..split])});
            try expectPacedCells(alloc, text.items, &.{ split, text.items.len - split }, cols, want_cells);
        }
    };
}

/// Checks that `text`, shown by ticks of `lens` bytes, draws `want_cells`
/// at `cols` columns. Test helper.
fn expectPacedCells(alloc: Allocator, text: []const u8, lens: []const usize, cols: u16, want_cells: []const u8) !void {
    const assistant_wrap = @import("../render_engine/assistant_wrap.zig");
    var pacer: AssistantPacer = .{};
    defer pacer.deinit(alloc);
    var cap: TestCapture = .{};
    defer cap.deinit();
    try pacer.enqueue(alloc, text);
    for (lens) |len| try pacer.emitLen(cap.callbacks(), len);
    const got = try assistant_wrap.wrapTranscriptAssistantTextInterruptible(alloc, cap.emitted.items, cols, null);
    defer alloc.free(got);
    const got_cells = try cellsWithoutEscapes(alloc, got);
    defer alloc.free(got_cells);
    try std.testing.expectEqualStrings(want_cells, got_cells);
}

/// `rows` without their escapes: the characters and marks they draw, and
/// their line breaks. Test helper; the caller owns it.
fn cellsWithoutEscapes(alloc: Allocator, rows: []const u8) ![]u8 {
    var cells: std.ArrayList(u8) = .empty;
    errdefer cells.deinit(alloc);
    var index: usize = 0;
    while (index < rows.len) {
        if (rows[index] == 0x1b) {
            index = @max(display_width.ansiSequenceEnd(rows, index), index + 1);
            continue;
        }
        try cells.append(alloc, rows[index]);
        index += 1;
    }
    return cells.toOwnedSlice(alloc);
}

test "a user link or inline code style with an attribute retints on a live theme flip" {
    // From #4835's ship gate: the foreground kept only its own parameters,
    // so it no longer matched a theme style that also sets bold or italic,
    // and a live theme change kept the old color on the rest of the span.
    const alloc = std.testing.allocator;
    const Case = struct { slot: enum { link, inline_code }, before: []const u8, after: []const u8, old: []const u8, new: []const u8 };
    for ([_]Case{
        .{ .slot = .link, .before = "\x1b[1;38;5;141m", .after = "\x1b[1;38;5;142m", .old = "38;5;141", .new = "38;5;142" },
        .{ .slot = .link, .before = "\x1b[3;38;5;141m", .after = "\x1b[3;38;5;142m", .old = "38;5;141", .new = "38;5;142" },
        .{ .slot = .inline_code, .before = "\x1b[1;38;5;200m", .after = "\x1b[1;38;5;100m", .old = "38;5;200", .new = "38;5;100" },
    }) |case| {
        errdefer std.debug.print("slot {t} {s} -> {s}\n", .{ case.slot, case.before[1..], case.after[1..] });
        var before = shared_theme.fx_dark;
        var after = shared_theme.fx_light;
        switch (case.slot) {
            .link => {
                before.link_style = case.before;
                after.link_style = case.after;
            },
            .inline_code => {
                before.inline_code_open = case.before;
                after.inline_code_open = case.after;
            },
        }
        const first = try std.mem.concat(alloc, u8, &.{ case.before, "A" });
        defer alloc.free(first);
        const emitted = try emittedAfterLiveFlip(alloc, before, after, first);
        defer alloc.free(emitted);
        try std.testing.expect(std.mem.find(u8, emitted, case.new) != null);
        try std.testing.expect(std.mem.find(u8, emitted, case.old) == null);
    }
}

test "a theme slot's color restores without an attribute the text ended" {
    // From #4802's review: a restore must not turn on again what the text
    // turned off. The slot sets bold too, but after the text's 22 only its
    // color comes back, under the new theme. The restore replays the
    // retinted log (FXC-3667), so it writes the slot's escape and then the
    // 22: every cell of the span and the first one after it draw as a
    // render in the new theme does, and the state after the restore, and
    // after the whole reply, is a direct render's.
    const alloc = std.testing.allocator;
    var before = shared_theme.fx_dark;
    var after = shared_theme.fx_light;
    before.link_style = "\x1b[1;38;5;141m";
    after.link_style = "\x1b[1;38;5;142m";
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(before);
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    try pacer.enqueue(alloc, "\x1b[1;38;5;141mA\x1b[22m");
    try pacer.tick(alloc, 0, cap.callbacks());
    try flipThemeWhilePacing(alloc, &pacer, &cap, before, after);
    const shown = cap.emitted.items.len;
    try pacer.enqueue(alloc, "B\x1b[39mC");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());
    const drawn = cap.emitted.items;
    const direct = "\x1b[1;38;5;142mA\x1b[22mB\x1b[39mC";
    for ("ABC") |char| {
        errdefer std.debug.print("cell '{c}'\n", .{char});
        try std.testing.expect((try cellStyleOf(alloc, drawn, char)).eql(try cellStyleOf(alloc, direct, char)));
    }
    const restored = drawn[shown .. shown + std.mem.findScalar(u8, drawn[shown..], 'B').?];
    var want: [SgrState.max_opens_bytes]u8 = undefined;
    var got: [SgrState.max_opens_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(want[0..stateAfter(direct[0 .. direct.len - "B\x1b[39mC".len]).writeOpens(&want)], got[0..stateAfter(restored).writeOpens(&got)]);
    try std.testing.expectEqualStrings(want[0..stateAfter(direct).writeOpens(&want)], got[0..stateAfter(drawn).writeOpens(&got)]);
}

test "reverse, blink, and conceal restore with the color they came with" {
    // From #4835's ship gate: the tracker kept only the color of
    // `ESC[7;31m`, so the next row lost the reverse video, and a link slot
    // that sets reverse, blink, or conceal lost it after a theme change.
    var sgr: SgrState = .{};
    var opens: [64]u8 = undefined;
    const alloc = std.testing.allocator;
    sgr.apply("\x1b[7;31m");
    try std.testing.expectEqualStrings("\x1b[7m\x1b[31m", opens[0..sgr.writeOpens(&opens)]);
    try expectRestoreDrawsAsOriginal(alloc, "\x1b[7;31m", opens[0..sgr.writeOpens(&opens)]);
    sgr.apply("\x1b[5;8m");
    try std.testing.expectEqualStrings("\x1b[5m\x1b[7m\x1b[8m\x1b[31m", opens[0..sgr.writeOpens(&opens)]);
    sgr.apply("\x1b[27;25;28m");
    try std.testing.expectEqualStrings("\x1b[31m", opens[0..sgr.writeOpens(&opens)]);
    try expectRestoreDrawsAsOriginal(alloc, "\x1b[7;31m\x1b[5;8m\x1b[27;25;28m", opens[0..sgr.writeOpens(&opens)]);

    for ([_][]const u8{ "7", "5", "8" }) |code| {
        errdefer std.debug.print("code {s}\n", .{code});
        var before = shared_theme.fx_dark;
        var after = shared_theme.fx_light;
        const before_link = try std.mem.concat(alloc, u8, &.{ "\x1b[", code, ";38;5;141m" });
        defer alloc.free(before_link);
        const after_link = try std.mem.concat(alloc, u8, &.{ "\x1b[", code, ";38;5;142m" });
        defer alloc.free(after_link);
        before.link_style = before_link;
        after.link_style = after_link;
        const first = try std.mem.concat(alloc, u8, &.{ before_link, "A" });
        defer alloc.free(first);
        const emitted = try emittedAfterLiveFlip(alloc, before, after, first);
        defer alloc.free(emitted);
        // The restore writes the new slot's escape whole, so the transcript's
        // retint maps it on a later flip.
        const want = try std.mem.concat(alloc, u8, &.{ "\x1b[0m", after_link, "B" });
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, emitted);
        // B shows in the new link color with the attribute on.
        const drawn = try std.mem.concat(alloc, u8, &.{ first, emitted });
        defer alloc.free(drawn);
        const style = try cellStyleOf(alloc, drawn, 'B');
        try std.testing.expect(style.fg.eql(.{ .indexed = 142 }));
        const state = stateAfter(emitted);
        try std.testing.expect(switch (code[0]) {
            '7' => style.flags.reverse and state.reverse,
            '5' => state.blink,
            else => state.conceal,
        });
    }
}

test "a reset after a color mode or an operand with a colon resets the tracker" {
    // From #4895's review: the tracker took the `5:1` of `38;5:1;0` as the
    // 5 of `38;5;N`, so the 0 after it was the color's index and no reset,
    // and a wrapped row reopened the bold. tmux and `sgrEndsStyles` read
    // the 0 as a reset, and so does a colon inside an operand.
    for ([_][]const u8{ "\x1b[38;5:1;0m", "\x1b[38;2:1;0;0;0m", "\x1b[38;2;1:2;0;0m", "\x1b[38;5;1:0;0m" }) |sequence| {
        errdefer std.debug.print("{s}\n", .{sequence[1..]});
        var sgr: SgrState = .{};
        sgr.apply("\x1b[1m");
        sgr.apply(sequence);
        try std.testing.expect(!sgr.isActive());
    }
    // A plain semicolon color still takes its operands, 0 or not.
    var sgr: SgrState = .{};
    sgr.apply("\x1b[1m");
    sgr.apply("\x1b[38;5;0m");
    try std.testing.expect(sgr.bold);
    try std.testing.expect(sgr.fg == .other);
}

test "a text that opens only a slot's color restores no attribute of the slot" {
    // From #4835's ship gate: with a bold link slot, a text that opened only
    // the link's color matched the slot, and a wrapped row's restore wrote
    // the slot's bold, which the text never set.
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var bold_link = shared_theme.fx_dark;
    bold_link.link_style = "\x1b[1;38;5;141m";
    shared_theme.activate(bold_link);
    var opens: [64]u8 = undefined;

    var color_only: SgrState = .{};
    color_only.apply("\x1b[38;5;141m");
    try std.testing.expect(color_only.fg == .link);
    try std.testing.expectEqualStrings("\x1b[38;5;141m", opens[0..color_only.writeOpens(&opens)]);
    var whole: SgrState = .{};
    whole.apply("\x1b[1;38;5;141m");
    whole.apply("\x1b[22m");
    try std.testing.expectEqualStrings("\x1b[38;5;141m", opens[0..whole.writeOpens(&opens)]);

    // After a theme change the color-only span takes the new color, and
    // still no bold.
    var next = bold_link;
    next.link_style = "\x1b[1;38;5;142m";
    shared_theme.activate(next);
    try std.testing.expectEqualStrings("\x1b[38;5;142m", opens[0..color_only.writeOpens(&opens)]);
}

test "two theme slots with one color each keep their own retint" {
    // From #4835's ship gate: a link and an inline code style that share a
    // color, one of them with bold, matched the slot checked first, so a
    // link took the inline code's new color after a theme change.
    const alloc = std.testing.allocator;
    const Case = struct { link: [2][]const u8, code: [2][]const u8, text: []const u8, new: []const u8, wrong: []const u8 };
    for ([_]Case{
        .{ .link = .{ "\x1b[38;5;141m", "\x1b[38;5;200m" }, .code = .{ "\x1b[1;38;5;141m", "\x1b[1;38;5;142m" }, .text = "\x1b[38;5;141mA", .new = "38;5;200", .wrong = "38;5;142" },
        .{ .link = .{ "\x1b[1;38;5;141m", "\x1b[1;38;5;142m" }, .code = .{ "\x1b[38;5;141m", "\x1b[38;5;200m" }, .text = "\x1b[1;38;5;141mA", .new = "38;5;142", .wrong = "38;5;200" },
    }) |case| {
        errdefer std.debug.print("text {s}\n", .{case.text[1..]});
        var before = shared_theme.fx_dark;
        var after = shared_theme.fx_light;
        before.link_style = case.link[0];
        after.link_style = case.link[1];
        before.inline_code_open = case.code[0];
        after.inline_code_open = case.code[1];
        const emitted = try emittedAfterLiveFlip(alloc, before, after, case.text);
        defer alloc.free(emitted);
        try std.testing.expect(std.mem.find(u8, emitted, case.new) != null);
        try std.testing.expect(std.mem.find(u8, emitted, case.wrong) == null);
    }
}

test "another slot's style that shares inline code's or the link's color keeps its own retint on a live flip" {
    // From FXC-3601 (#5182's deep review) and #5239's deep review: the
    // foreground matched inline code and the link by their color alone, so
    // a heading with inline code's color, with bold or alone beside inline
    // code's background, read as inline code, and after a live theme flip
    // the rest of the heading took inline code's new color.
    const alloc = std.testing.allocator;
    const Case = struct { heading: [2][]const u8, slot: [2][]const u8, bold: bool };
    for ([_]Case{
        .{ .heading = .{ "\x1b[1;38;2;255;0;0m", "\x1b[1;38;2;0;0;255m" }, .slot = .{ "\x1b[38;2;255;0;0m", "\x1b[38;2;0;255;0m" }, .bold = true },
        .{ .heading = .{ "\x1b[38;2;255;0;0m", "\x1b[38;2;0;0;255m" }, .slot = .{ "\x1b[38;2;255;0;0;48;2;17;34;51m", "\x1b[38;2;0;255;0;48;2;34;68;102m" }, .bold = false },
    }) |case| {
        for ([_]enum { inline_code, link }{ .inline_code, .link }) |slot| {
            errdefer std.debug.print("slot {t} heading {s}\n", .{ slot, case.heading[0][1..] });
            var before = shared_theme.fx_dark;
            before.name = "probe-before";
            before.heading_open = case.heading[0];
            var after = shared_theme.fx_dark;
            after.name = "probe-after";
            after.heading_open = case.heading[1];
            switch (slot) {
                .inline_code => {
                    before.inline_code_open = case.slot[0];
                    after.inline_code_open = case.slot[1];
                },
                .link => {
                    before.link_style = case.slot[0];
                    after.link_style = case.slot[1];
                },
            }
            const first = try std.mem.concat(alloc, u8, &.{ before.heading_open, "A" });
            defer alloc.free(first);
            const emitted = try emittedAfterLiveFlip(alloc, before, after, first);
            defer alloc.free(emitted);
            try std.testing.expect(std.mem.find(u8, emitted, "0;255;0") == null);
            const drawn = try std.mem.concat(alloc, u8, &.{ first, emitted });
            defer alloc.free(drawn);
            const style = try cellStyleOf(alloc, drawn, 'B');
            try std.testing.expect(style.eql(.{ .fg = .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } }, .flags = .{ .bold = case.bold } }));
        }
    }
}

test "a link that a theme change gives a slot with no color restores its attributes" {
    // From #4835's ship gate: the restore wrote only the slot's color, so a
    // link whose new slot is `ESC[1m` lost its bold.
    const alloc = std.testing.allocator;
    var before = shared_theme.fx_dark;
    var after = shared_theme.fx_light;
    before.link_style = "\x1b[38;5;141m";
    after.link_style = "\x1b[1m";
    const emitted = try emittedAfterLiveFlip(alloc, before, after, "\x1b[38;5;141mA");
    defer alloc.free(emitted);
    try std.testing.expect(std.mem.find(u8, emitted, "\x1b[1mB") != null);
    try std.testing.expect(std.mem.find(u8, emitted, "141") == null);
}

test "a background restores until the text ends it" {
    // From #4835's review: the restore wrote only the attributes and the
    // foreground, so a theme's inline code or link background, which the
    // slot's whole escape used to bring back, was lost on every pacer emit
    // and wrapped row.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var themed = shared_theme.fx_dark;
    themed.inline_code_open = "\x1b[38;2;255;255;255;48;2;51;68;85m";
    themed.link_style = "\x1b[4;38;5;75;48;5;236m";
    shared_theme.activate(themed);
    const Case = struct { opens: []const u8, want: []const u8, after_49: []const u8 };
    for ([_]Case{
        .{ .opens = themed.inline_code_open, .want = "\x1b[38;2;255;255;255m\x1b[48;2;51;68;85m", .after_49 = "\x1b[38;2;255;255;255m" },
        .{ .opens = themed.link_style, .want = "\x1b[4m\x1b[38;5;75m\x1b[48;5;236m", .after_49 = "\x1b[4m\x1b[38;5;75m" },
        .{ .opens = "\x1b[1;38;5;1;48;5;2m", .want = "\x1b[1m\x1b[38;5;1m\x1b[48;5;2m", .after_49 = "\x1b[1m\x1b[38;5;1m" },
        .{ .opens = "\x1b[44m", .want = "\x1b[44m", .after_49 = "" },
        .{ .opens = "\x1b[48:2:1:2:3m", .want = "\x1b[48:2:1:2:3m", .after_49 = "" },
    }) |case| {
        errdefer std.debug.print("opens {s}\n", .{case.opens[1..]});
        var opens: [96]u8 = undefined;
        var sgr: SgrState = .{};
        sgr.apply(case.opens);
        try std.testing.expectEqualStrings(case.want, opens[0..sgr.writeOpens(&opens)]);
        try expectRestoreDrawsAsOriginal(alloc, case.opens, opens[0..sgr.writeOpens(&opens)]);
        sgr.apply("\x1b[49m");
        try std.testing.expectEqualStrings(case.after_49, opens[0..sgr.writeOpens(&opens)]);
        const ended = try std.mem.concat(alloc, u8, &.{ case.opens, "\x1b[49m" });
        defer alloc.free(ended);
        try expectRestoreDrawsAsOriginal(alloc, ended, opens[0..sgr.writeOpens(&opens)]);
        sgr.apply(case.opens);
        sgr.apply("\x1b[0m");
        try std.testing.expect(!sgr.isActive());
    }

    // The pacer's next emit opens the background again, with the slot's
    // escape whole, so the transcript's retint maps it on a later flip.
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    const first = try std.mem.concat(alloc, u8, &.{ themed.inline_code_open, "A" });
    defer alloc.free(first);
    try pacer.enqueue(alloc, first);
    try pacer.tick(alloc, 0, cap.callbacks());
    const shown = cap.emitted.items.len;
    try pacer.enqueue(alloc, "B");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqualStrings("\x1b[0m\x1b[38;2;255;255;255;48;2;51;68;85mB", cap.emitted.items[shown..]);
    const style = try cellStyleOf(alloc, cap.emitted.items, 'B');
    try std.testing.expect(style.fg.eql(.{ .rgb = .{ .r = 255, .g = 255, .b = 255 } }));
    try std.testing.expect(style.bg.eql(.{ .rgb = .{ .r = 51, .g = 68, .b = 85 } }));
}

test "a span that crosses pacer ticks takes the new theme's colors after a theme change" {
    // From #5182's review: when an inline code span or a heading crossed
    // pacer ticks, each later tick's restore wrote the slot's attributes,
    // color, and background as escapes of their own, which the transcript's
    // retint, keyed on each slot's whole escape, does not map, so after
    // `/theme` the rest of the span kept the old theme's colors.
    const alloc = std.testing.allocator;
    var before = shared_theme.fx_dark;
    before.name = "probe-before";
    before.inline_code_open = "\x1b[38;2;255;0;0;48;2;17;34;51m";
    before.heading_open = "\x1b[1;38;2;0;0;255m";
    var after = shared_theme.fx_light;
    after.name = "probe-after";
    after.inline_code_open = "\x1b[38;2;0;255;0;48;2;34;68;102m";
    after.heading_open = "\x1b[1;38;2;255;255;0m";
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(before);

    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    const code_close = shared_theme.closingFor(before.inline_code_open);
    const heading_close = shared_theme.closingFor(before.heading_open);
    // Each open goes out with its first word, as the renderer writes it.
    const code_first = try std.mem.concat(alloc, u8, &.{ before.inline_code_open, "ca" });
    defer alloc.free(code_first);
    const heading_first = try std.mem.concat(alloc, u8, &.{ before.heading_open, "ha" });
    defer alloc.free(heading_first);
    var now_ns: i128 = 0;
    for ([_][]const u8{ "x ", code_first, " cb", " cc", " cd", code_close, "\n", heading_first, " hb", " hc", " hd", heading_close }) |piece| {
        try pacer.enqueue(alloc, piece);
        now_ns = try drainPacerWithFrameTicks(&pacer, alloc, now_ns, cap.callbacks());
    }
    // The text the transcript keeps, in which each span crosses at least
    // three ticks: a restore opens each later one.
    const stored = cap.emitted.items;
    for ([_][2][]const u8{ .{ before.inline_code_open, code_close }, .{ before.heading_open, heading_close } }) |span| {
        const start = std.mem.find(u8, stored, span[0]).? + span[0].len;
        const end = std.mem.findPos(u8, stored, start, span[1]).?;
        try std.testing.expect(std.mem.count(u8, stored[start..end], "\x1b[0m") >= 2);
    }

    var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
    const retinted = (try theme_retint.rewrite(alloc, stored, theme_retint.tokens(before, after, &token_buf))).?;
    defer alloc.free(retinted);
    const fed = try std.mem.replaceOwned(u8, alloc, retinted, "\n", "\r\n");
    defer alloc.free(fed);
    var grid = try vt_emulator.Grid.init(alloc, 40, 3);
    defer grid.deinit();
    try grid.feed(fed);
    const Span = struct { row: u16, first: u16, last: u16, fg: vt_emulator.Color, bg: vt_emulator.Color, bold: bool };
    for ([_]Span{
        .{ .row = 1, .first = 3, .last = 13, .fg = .{ .rgb = .{ .r = 0, .g = 255, .b = 0 } }, .bg = .{ .rgb = .{ .r = 34, .g = 68, .b = 102 } }, .bold = false },
        .{ .row = 2, .first = 1, .last = 11, .fg = .{ .rgb = .{ .r = 255, .g = 255, .b = 0 } }, .bg = .default, .bold = true },
    }) |span| {
        var col = span.first;
        while (col <= span.last) : (col += 1) {
            const cell = grid.cellAt(span.row, col).?;
            errdefer std.debug.print("row {d} col {d} '{u}': fg {any} bg {any} bold {}\n", .{ span.row, col, cell.codepoint, cell.style.fg, cell.style.bg, cell.style.flags.bold });
            try std.testing.expect(cell.style.fg.eql(span.fg));
            try std.testing.expect(cell.style.bg.eql(span.bg));
            try std.testing.expectEqual(span.bold, cell.style.flags.bold);
        }
    }
}

/// Paces `open`, a slot's escape under `before`, and the words after it
/// over several ticks, as the renderer writes a long span, retints what the
/// pacer wrote to `after` as the transcript does on `/theme`, and checks
/// that every cell of the words draws as `want`. Test helper.
fn expectPacedSpanRetints(alloc: Allocator, before: shared_theme.Theme, after: shared_theme.Theme, open: []const u8, want: vt_emulator.Style) !void {
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(before);
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    const first = try std.mem.concat(alloc, u8, &.{ open, "wa" });
    defer alloc.free(first);
    var now_ns: i128 = 0;
    for ([_][]const u8{ first, " wb", " wc", " wd", shared_theme.closingFor(open) }) |piece| {
        try pacer.enqueue(alloc, piece);
        now_ns = try drainPacerWithFrameTicks(&pacer, alloc, now_ns, cap.callbacks());
    }
    const stored = cap.emitted.items;
    errdefer std.debug.print("stored: \"{f}\"\n", .{std.zig.fmtString(stored)});
    // The span crosses ticks: a restore opens each later one.
    try std.testing.expect(std.mem.count(u8, stored, "\x1b[0m") >= 3);
    var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
    const retinted = (try theme_retint.rewrite(alloc, stored, theme_retint.tokens(before, after, &token_buf))).?;
    defer alloc.free(retinted);
    var grid = try vt_emulator.Grid.init(alloc, 40, 1);
    defer grid.deinit();
    try grid.feed(retinted);
    for (1.."wa wb wc wd".len + 1) |col| {
        const cell = grid.cellAt(1, @intCast(col)).?;
        errdefer std.debug.print("col {d} '{u}': {any}\n", .{ col, cell.codepoint, cell.style });
        try std.testing.expect(cell.style.eql(want));
    }
}

test "a slot that shares inline code's or the link's color restores whole across pacer ticks and retints as itself" {
    // From #5239's deep review: a heading with inline code's or the link's
    // color read as that slot opened only by its color, so each later tick's
    // restore wrote the heading's bold and color as escapes of their own,
    // which the transcript's retint does not map, and after `/theme` the
    // rest of the heading kept the old color.
    const alloc = std.testing.allocator;
    for ([_]enum { inline_code, link }{ .inline_code, .link }) |slot| {
        errdefer std.debug.print("slot {t}\n", .{slot});
        var before = shared_theme.fx_dark;
        before.name = "probe-before";
        before.heading_open = "\x1b[1;38;2;255;0;0m";
        var after = shared_theme.fx_dark;
        after.name = "probe-after";
        after.heading_open = "\x1b[1;38;2;0;0;255m";
        const shared_color = "\x1b[38;2;255;0;0;48;2;17;34;51m";
        const next_color = "\x1b[38;2;0;255;0;48;2;34;68;102m";
        switch (slot) {
            .inline_code => {
                before.inline_code_open = shared_color;
                after.inline_code_open = next_color;
            },
            .link => {
                before.link_style = shared_color;
                after.link_style = next_color;
            },
        }
        try expectPacedSpanRetints(alloc, before, after, before.heading_open, .{ .fg = .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } }, .flags = .{ .bold = true } });
    }
}

test "a slot that sets a background and an attribute but no color restores whole across pacer ticks" {
    // From #5239's deep review: a restore wrote a slot's escape whole only
    // when it set a foreground, so a slot such as `{ bg, bold }` restored as
    // its attribute and its background apart, which the transcript's retint
    // does not map, and after `/theme` the rest of the span kept the old
    // background.
    const alloc = std.testing.allocator;
    const Case = struct { slot: enum { inline_code, link }, styles: [2][]const u8, flags: vt_emulator.StyleFlags };
    for ([_]Case{
        .{ .slot = .inline_code, .styles = .{ "\x1b[1;48;2;17;34;51m", "\x1b[1;48;2;34;68;102m" }, .flags = .{ .bold = true } },
        .{ .slot = .link, .styles = .{ "\x1b[3;48;2;17;34;51m", "\x1b[3;48;2;34;68;102m" }, .flags = .{ .italic = true } },
    }) |case| {
        errdefer std.debug.print("slot {t}\n", .{case.slot});
        var before = shared_theme.fx_dark;
        before.name = "probe-before";
        var after = shared_theme.fx_dark;
        after.name = "probe-after";
        switch (case.slot) {
            .inline_code => {
                before.inline_code_open = case.styles[0];
                after.inline_code_open = case.styles[1];
            },
            .link => {
                before.link_style = case.styles[0];
                after.link_style = case.styles[1];
            },
        }
        try expectPacedSpanRetints(alloc, before, after, case.styles[0], .{ .bg = .{ .rgb = .{ .r = 34, .g = 68, .b = 102 } }, .flags = case.flags });
    }
}

test "a slot with only a background inside a heading restores both escapes whole across pacer ticks" {
    // From #5288: inline code `{ bg, bold }` inside a heading restored the
    // heading's escape whole but the code's background apart, so after
    // `/theme` the rest of the code kept the old background.
    const alloc = std.testing.allocator;
    const heading = "\x1b[1;38;2;255;0;0m";
    const code = "\x1b[1;48;2;17;34;51m";
    var before = shared_theme.fx_dark;
    before.name = "probe-before";
    before.heading_open = heading;
    before.inline_code_open = code;
    var after = shared_theme.fx_dark;
    after.name = "probe-after";
    after.heading_open = "\x1b[1;38;2;0;0;255m";
    after.inline_code_open = "\x1b[1;48;2;34;68;102m";
    try expectPacedSpanRetints(alloc, before, after, heading ++ code, .{
        .fg = .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } },
        .bg = .{ .rgb = .{ .r = 34, .g = 68, .b = 102 } },
        .flags = .{ .bold = true },
    });

    // In either order, with an attribute of the first ended and set again
    // after the second, the restore draws as the text did.
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(before);
    for ([_][]const u8{ heading ++ code, code ++ heading, heading ++ "\x1b[3m" ++ code ++ "\x1b[23m", code ++ "\x1b[22m" ++ heading }) |text| {
        errdefer std.debug.print("text {s}\n", .{text[1..]});
        var restore: [RestoreLog.max_bytes]u8 = undefined;
        try expectRestoreDrawsAsOriginal(alloc, text, logRestoreAfter(text, &restore));
    }
}

test "a slot with only a background inside a heading with a background restores both escapes whole across pacer ticks" {
    // From #5288's gate: inside inline code or a link `{ bg }` in a heading
    // `{ fg, bg }`, the text's background is the slot's, so the restore
    // wrote the heading's color apart from its escape, which the
    // transcript's retint does not map, and after `/theme` the rest of the
    // span kept the old heading color.
    const alloc = std.testing.allocator;
    const Case = struct { slot: enum { inline_code, link }, heading: [2][]const u8, inner: [2][]const u8, flags: vt_emulator.StyleFlags };
    inline for ([_]Case{
        .{ .slot = .inline_code, .heading = .{ "\x1b[38;2;255;0;0;48;2;1;2;3m", "\x1b[38;2;0;0;255;48;2;4;5;6m" }, .inner = .{ "\x1b[48;2;17;34;51m", "\x1b[48;2;34;68;102m" }, .flags = .{} },
        .{ .slot = .link, .heading = .{ "\x1b[1;38;2;255;0;0;48;2;1;2;3m", "\x1b[1;38;2;0;0;255;48;2;4;5;6m" }, .inner = .{ "\x1b[3;48;2;17;34;51m", "\x1b[3;48;2;34;68;102m" }, .flags = .{ .bold = true, .italic = true } },
    }) |case| {
        errdefer std.debug.print("slot {t}\n", .{case.slot});
        var before = shared_theme.fx_dark;
        before.name = "probe-before";
        before.heading_open = case.heading[0];
        var after = shared_theme.fx_dark;
        after.name = "probe-after";
        after.heading_open = case.heading[1];
        switch (case.slot) {
            .inline_code => {
                before.inline_code_open = case.inner[0];
                after.inline_code_open = case.inner[1];
            },
            .link => {
                before.link_style = case.inner[0];
                after.link_style = case.inner[1];
            },
        }
        const text = case.heading[0] ++ case.inner[0];
        try expectPacedSpanRetints(alloc, before, after, text, .{
            .fg = .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } },
            .bg = .{ .rgb = .{ .r = 34, .g = 68, .b = 102 } },
            .flags = case.flags,
        });

        // The restore is the two escapes, whole, in the text's order.
        const previous = shared_theme.current();
        defer shared_theme.activate(previous);
        shared_theme.activate(before);
        var restore: [RestoreLog.max_bytes]u8 = undefined;
        const written = logRestoreAfter(text, &restore);
        try std.testing.expectEqualStrings(text, written);
        try expectRestoreDrawsAsOriginal(alloc, text, written);
    }
}

/// Switches the active theme from `from` to `to` as `/theme` does while the
/// pacer runs: the text already written retints (`theme_retint.rewrite`),
/// and so does the pacer's own state. Test helper.
fn flipThemeWhilePacing(alloc: Allocator, pacer: *AssistantPacer, cap: *TestCapture, from: shared_theme.Theme, to: shared_theme.Theme) !void {
    shared_theme.activate(to);
    var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
    if (try theme_retint.rewrite(alloc, cap.emitted.items, theme_retint.tokens(from, to, &token_buf))) |retinted| {
        defer alloc.free(retinted);
        cap.emitted.clearRetainingCapacity();
        try cap.emitted.appendSlice(std.testing.allocator, retinted);
    }
    try pacer.retintForTheme(alloc, from, to);
}

test "an attribute the text set apart from a slot's escape stays on after live flips change the slot's attributes" {
    // From #5288's gate: a heading writes its own `ESC[1m` before its slot's
    // escape. After a flip into a heading style that also sets bold, a later
    // tick restored that style's escape whole and left the heading's own
    // bold out, so after a second flip into a style without bold the rest
    // of the heading lost its bold, which main kept.
    const alloc = std.testing.allocator;
    const headings = [_][]const u8{ "\x1b[38;2;255;0;0m", "\x1b[1;38;2;0;255;0m", "\x1b[3;38;2;0;0;255m" };
    var themes: [3]shared_theme.Theme = undefined;
    for (&themes, headings, [_][]const u8{ "probe-a", "probe-b", "probe-c" }) |*theme, heading, name| {
        theme.* = shared_theme.fx_dark;
        theme.name = name;
        theme.heading_open = heading;
    }
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(themes[0]);
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    const words = "wa wb wc wd we wf wg wh wi wj wk wl wm wn wo wp wq wr ws wt wu wv ww wx wy wz";
    try pacer.enqueue(alloc, "\x1b[1m" ++ headings[0] ++ "\x1b[3m" ++ words ++ "\x1b[23m\x1b[39m\x1b[22m");
    var now_ns: i128 = 0;
    var tick: usize = 0;
    while (tick <= 2 or pacer.hasPending()) : (tick += 1) {
        if (tick > 1000) return error.TestUnexpectedResult;
        // A flip before the second and the third tick, as the gate's sweep
        // found it: A to B, then B to C.
        if (tick == 1 or tick == 2) try flipThemeWhilePacing(alloc, &pacer, &cap, themes[tick - 1], themes[tick]);
        try pacer.tick(alloc, now_ns, cap.callbacks());
        now_ns += reveal_frame_ns;
    }
    const stored = cap.emitted.items;
    errdefer std.debug.print("stored: \"{f}\"\n", .{std.zig.fmtString(stored)});
    // The heading crosses the flips: a restore opens a tick after each one.
    try std.testing.expect(std.mem.count(u8, stored, "\x1b[0m") >= 2);
    var grid = try vt_emulator.Grid.init(alloc, 120, 1);
    defer grid.deinit();
    try grid.feed(stored);
    for (1..words.len + 1) |col| {
        const cell = grid.cellAt(1, @intCast(col)).?;
        errdefer std.debug.print("col {d} '{u}': {any}\n", .{ col, cell.codepoint, cell.style });
        try std.testing.expect(cell.style.eql(.{ .fg = .{ .rgb = .{ .r = 0, .g = 0, .b = 255 } }, .flags = .{ .bold = true, .italic = true } }));
    }
}

/// fx's drawing of a heading around inline code, with `heading` and `code`
/// as the two slots' escapes. Caller owns the returned slice. Test helper.
fn headingAroundCode(alloc: Allocator, heading: []const u8, code: []const u8) ![]u8 {
    return std.mem.concat(alloc, u8, &.{ heading, "HEAD01 HEAD02 HEAD03 HEAD04 HEAD05 ", code, "CODE01 CODE02 CODE03 CODE04 CODE05 CODE06 CODE07 CODE08 CODE09 CODE10", shared_theme.closingFor(code), heading, " HEAD06 HEAD07 HEAD08 HEAD09 HEAD10", shared_theme.closingFor(heading) });
}

test "a live flip that gives inline code a foreground draws it in the rest of the span" {
    // FXC-3667 (a): the restore kept the last escape of each channel, so a
    // code escape that set only a background before the flip and both
    // colors after it kept the heading's foreground for the paced rest of
    // the code.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var themes: [2]shared_theme.Theme = .{ shared_theme.fx_dark, shared_theme.fx_dark };
    themes[0].name = "probe-a";
    themes[0].heading_open = "\x1b[1;38;5;196m";
    themes[0].inline_code_open = "\x1b[48;5;94m";
    themes[1].name = "probe-b";
    themes[1].heading_open = "\x1b[1;38;5;21m";
    themes[1].inline_code_open = "\x1b[38;5;30;48;5;24m";
    const reply = try headingAroundCode(alloc, themes[0].heading_open, themes[0].inline_code_open);
    defer alloc.free(reply);
    const direct = try headingAroundCode(alloc, themes[1].heading_open, themes[1].inline_code_open);
    defer alloc.free(direct);
    for (1..7) |at| {
        errdefer std.debug.print("flip at tick {d}\n", .{at});
        const drawn = try pacedAcrossFlips(alloc, reply, &themes, &[_]usize{at});
        defer alloc.free(drawn);
        try expectSameCells(alloc, direct, drawn);
    }
}

test "a live flip that takes inline code's background shows the heading's background again in the rest of the span" {
    // FXC-3667 (b): the code's background covered the heading's, so the
    // restore had no record of the heading's once the code lost its own.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var themes: [2]shared_theme.Theme = .{ shared_theme.fx_dark, shared_theme.fx_dark };
    themes[0].name = "probe-a";
    themes[0].heading_open = "\x1b[38;5;196;48;5;236m";
    themes[0].inline_code_open = "\x1b[48;5;94m";
    themes[1].name = "probe-b";
    themes[1].heading_open = "\x1b[38;5;21;48;5;237m";
    themes[1].inline_code_open = "\x1b[38;5;30m";
    const reply = try headingAroundCode(alloc, themes[0].heading_open, themes[0].inline_code_open);
    defer alloc.free(reply);
    const direct = try headingAroundCode(alloc, themes[1].heading_open, themes[1].inline_code_open);
    defer alloc.free(direct);
    for (1..7) |at| {
        errdefer std.debug.print("flip at tick {d}\n", .{at});
        const drawn = try pacedAcrossFlips(alloc, reply, &themes, &[_]usize{at});
        defer alloc.free(drawn);
        try expectSameCells(alloc, direct, drawn);
    }
}

test "the restore log keeps every SGR since the last full reset, with a mark at each line end" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    const text = "\x1b[1mold\x1b[0m \x1b[38;5;1mred\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\\nnext \x1b[3mx\x1b[23m";
    pacer.updateSgrFromEmitted(text);
    try std.testing.expectEqualStrings("\x1b[38;5;1m\n\x1b[3m\x1b[23m", pacer.restore_log.bytes[0..pacer.restore_log.len]);
    var buf: [RestoreLog.max_bytes]u8 = undefined;
    const restore = buf[0..pacer.restore_log.writeRestore(&buf)];
    try std.testing.expectEqualStrings("\x1b[38;5;1m\x1b[3m\x1b[23m", restore);
    try expectRestoreDrawsAsOriginal(alloc, text, restore);
    // A reset that also sets something starts the log with itself.
    pacer.updateSgrFromEmitted("\x1b[0;4my");
    try std.testing.expectEqualStrings("\x1b[0;4m", buf[0..pacer.restore_log.writeRestore(&buf)]);
}

test "the restore log forgets the lines before one that ends with no style on" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    // A rail's and a bullet's dim spans, closed before their line ends.
    const text = "\x1b[2m\xe2\x94\x82 \x1b[22m\x1b[2m\xe2\x80\xa2 \x1b[22mitem\n\x1b[2m";
    pacer.updateSgrFromEmitted(text);
    try std.testing.expectEqualStrings("\x1b[2m", pacer.restore_log.bytes[0..pacer.restore_log.len]);
    var buf: [RestoreLog.max_bytes]u8 = undefined;
    try expectRestoreDrawsAsOriginal(alloc, text, buf[0..pacer.restore_log.writeRestore(&buf)]);
    // A line that ends with a style on keeps its SGRs and the line end.
    pacer.updateSgrFromEmitted("\x1b[22m\x1b[1mbold\nmore");
    try std.testing.expectEqualStrings("\x1b[2m\x1b[22m\x1b[1m\n", pacer.restore_log.bytes[0..pacer.restore_log.len]);

    // A collapsed log is forgotten too, when no flip leaves a style on
    // after the SGRs it dropped either.
    var spans: std.ArrayList(u8) = .empty;
    defer spans.deinit(alloc);
    for (0..20) |_| try spans.appendSlice(alloc, "\x1b[38;5;1mw\x1b[39m ");
    var collapsed = AssistantPacer{};
    collapsed.updateSgrFromEmitted(spans.items);
    try std.testing.expect(collapsed.restore_log.collapsed);
    collapsed.updateSgrFromEmitted("\n");
    try std.testing.expect(!collapsed.restore_log.collapsed);
    try std.testing.expectEqual(@as(usize, 0), collapsed.restore_log.len);

    // A slot that another close ends leaves its new open's italic on after
    // a flip, which the collapse after it keeps in its passes, so that
    // collapsed log stays (FXC-4409).
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(sgr_flip_theme_b);
    const unpaired = sgr_flip_theme_b.inline_code_open ++ "code\x1b[39;49m ";
    var kept = AssistantPacer{};
    kept.updateSgrFromEmitted(unpaired);
    kept.updateSgrFromEmitted(spans.items);
    try std.testing.expect(kept.restore_log.collapsed);
    try std.testing.expect(kept.restore_log.dropped.known);
    const kept_len = kept.restore_log.len;
    kept.updateSgrFromEmitted("\n");
    try std.testing.expect(kept.restore_log.collapsed);
    try std.testing.expectEqual(kept_len + 1, kept.restore_log.len);
}

test "a restore log past its bound collapses to the state's opens and says so in the trace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    // Eighteen spans of 14 SGR bytes fill 252 of the 256 bytes the log
    // holds, so the next open collapses it.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (0..20) |_| try text.appendSlice(alloc, "\x1b[38;5;1mw\x1b[39m ");
    try text.appendSlice(alloc, "\x1b[1;38;5;2mlast");
    var pacer = AssistantPacer{};
    pacer.updateSgrFromEmitted(text.items);
    try std.testing.expect(pacer.restore_log.collapsed);
    var buf: [RestoreLog.max_bytes]u8 = undefined;
    try expectRestoreDrawsAsOriginal(alloc, text.items, buf[0..pacer.restore_log.writeRestore(&buf)]);

    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(std.testing.io);
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    const trace = try reader.interface.allocRemaining(alloc, .limited(64 * 1024));
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "restore log collapsed bytes=252 reason=limit") != null);

    // A full reset starts the log again.
    pacer.updateSgrFromEmitted("\x1b[0m\x1b[3m");
    try std.testing.expect(!pacer.restore_log.collapsed);
    try std.testing.expectEqualStrings("\x1b[3m", buf[0..pacer.restore_log.writeRestore(&buf)]);
}

/// fx_dark with `heading` and `code` as its heading and inline code
/// escapes. Test helper.
fn probeTheme(name: []const u8, heading: []const u8, code: []const u8) shared_theme.Theme {
    var theme = shared_theme.fx_dark;
    theme.name = name;
    theme.heading_open = heading;
    theme.inline_code_open = code;
    return theme;
}

/// `spans` inline code spans drawn in `code`, each closed as fx closes it,
/// then a heading opened in `heading` with its first letter. Caller owns
/// the returned bytes. Test helper.
fn codesThenHeading(alloc: Allocator, spans: usize, code: []const u8, heading: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (0..spans) |_| try text.print(alloc, "{s}w{s} ", .{ code, shared_theme.closingFor(code) });
    try text.print(alloc, "{s}H", .{heading});
    return text.toOwnedSlice(alloc);
}

/// What the pacer writes for the next text, "B", after it showed `shown`
/// under `themes[0]` and flipped through each theme after it, as a live
/// theme change does, and whether its restore log was collapsed then.
/// Caller owns `emitted`. Test helper.
const AfterFlips = struct { emitted: []u8, collapsed: bool };

fn emittedAfterFlips(alloc: Allocator, shown: []const u8, themes: []const shared_theme.Theme) !AfterFlips {
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    shared_theme.activate(themes[0]);
    pacer.updateSgrFromEmitted(shown);
    for (themes[0 .. themes.len - 1], themes[1..]) |from, to| {
        shared_theme.activate(to);
        try pacer.retintForTheme(alloc, from, to);
    }
    const collapsed = pacer.restore_log.collapsed;
    try pacer.enqueue(alloc, "B");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    return .{ .emitted = try alloc.dupe(u8, cap.emitted.items), .collapsed = collapsed };
}

/// The styles of "B" drawn after `direct` in one go, and after `emitted` on
/// a row that other frame work reset, as it can between ticks. Test helper.
fn nextTextStyles(alloc: Allocator, direct: []const u8, emitted: []const u8) ![2]vt_emulator.Style {
    const want = try std.mem.concat(alloc, u8, &.{ direct, "B" });
    defer alloc.free(want);
    const got = try std.mem.concat(alloc, u8, &.{ "\x1b[0m", emitted });
    defer alloc.free(got);
    return .{ try cellStyleOf(alloc, want, 'B'), try cellStyleOf(alloc, got, 'B') };
}

test "a collapsed restore log takes the new theme's colors on a live flip, also after a flip that collapsed it" {
    // From #5375's deep review: a log past its bound holds the state's
    // opens, which write a heading's bold and color as two escapes. No
    // escape of the flip's map matched them, so the rest of the heading
    // kept the old theme's color after a live /theme.
    const alloc = std.testing.allocator;
    const a = probeTheme("probe-a", "\x1b[1;38;5;196m", "\x1b[38;5;94m");
    const b = probeTheme("probe-b", "\x1b[1;38;5;21m", "\x1b[1;38;5;30m");
    const c = probeTheme("probe-c", "\x1b[1;38;5;46m", "\x1b[38;5;94m");
    const Case = struct { name: []const u8, spans: usize, themes: []const shared_theme.Theme };
    for ([_]Case{
        // Sixteen spans of 16 SGR bytes fill the log, so the heading's open
        // collapses it.
        .{ .name = "collapsed by its bound, one flip", .spans = 16, .themes = &.{ a, b } },
        .{ .name = "collapsed by its bound, two flips", .spans = 16, .themes = &.{ a, b, c } },
        // Fifteen spans fit in a, but b's bold code and its longer closes
        // grow the retinted log past the bound.
        .{ .name = "collapsed by the first flip's retint, then a second flip", .spans = 15, .themes = &.{ a, b, c } },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        const last = case.themes[case.themes.len - 1];
        const shown = try codesThenHeading(alloc, case.spans, case.themes[0].inline_code_open, case.themes[0].heading_open);
        defer alloc.free(shown);
        const direct = try codesThenHeading(alloc, case.spans, last.inline_code_open, last.heading_open);
        defer alloc.free(direct);
        const after = try emittedAfterFlips(alloc, shown, case.themes);
        defer alloc.free(after.emitted);
        try std.testing.expect(after.collapsed);
        const styles = try nextTextStyles(alloc, direct, after.emitted);
        errdefer std.debug.print("want {any}\ngot {any}\n", .{ styles[0], styles[1] });
        try std.testing.expect(styles[0].eql(styles[1]));
    }
}

test "a live flip into an open that sets only a color the old one did not still restores it for the rest of the span" {
    // From #5375's deep review: the restore was written only while the
    // tracked state was active, and a flip mapped that state color by
    // color, dropping a color the new open does not set. So a code span
    // that set only a background before the flip and only a foreground
    // after it, or a slot of the off theme, whose open ends the foreground,
    // drew the rest of its text in no style.
    const alloc = std.testing.allocator;
    const bg_code = probeTheme("probe-bg-code", "\x1b[38;5;196m", "\x1b[48;5;94m");
    const fg_code = probeTheme("probe-fg-code", "\x1b[48;5;24m", "\x1b[38;5;30m");
    const Slot = enum { inline_code, heading, operator };
    const Case = struct { name: []const u8, from: shared_theme.Theme, to: shared_theme.Theme, slot: Slot };
    for ([_]Case{
        .{ .name = "inline code from a background to a foreground", .from = bg_code, .to = fg_code, .slot = .inline_code },
        .{ .name = "a heading from a foreground to a background", .from = bg_code, .to = fg_code, .slot = .heading },
        .{ .name = "a slot of the off theme to a theme with colors", .from = shared_theme.off(false), .to = shared_theme.fx_dark, .slot = .operator },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var opens: [2][]const u8 = undefined;
        for (&opens, [_]shared_theme.Theme{ case.from, case.to }) |*open, theme| open.* = switch (case.slot) {
            .inline_code => theme.inline_code_open,
            .heading => theme.heading_open,
            .operator => theme.syntax.operator_style,
        };
        const shown = try std.mem.concat(alloc, u8, &.{ "a ", opens[0], "x" });
        defer alloc.free(shown);
        const direct = try std.mem.concat(alloc, u8, &.{ "a ", opens[1], "x" });
        defer alloc.free(direct);
        const after = try emittedAfterFlips(alloc, shown, &.{ case.from, case.to });
        defer alloc.free(after.emitted);
        const styles = try nextTextStyles(alloc, direct, after.emitted);
        errdefer std.debug.print("want {any}\ngot {any}\n", .{ styles[0], styles[1] });
        try std.testing.expect(!styles[0].eql(.{}));
        try std.testing.expect(styles[0].eql(styles[1]));
    }
}

test "the restore log, the SGR tracker, and the terminal engine read an SGR's reset alike" {
    // From #5375's deep review: the log read `ESC[38;05;0m` as a reset and
    // dropped the style the tracker kept, and read a color cut short, as in
    // `ESC[38;0m`, as no reset, though the tracker and fx's terminal engine
    // reset there. tmux 3.6 does not reset at `ESC[38;0m`: it takes the 0
    // as the color's mode and keeps the style (FXC-3778). The engine reads
    // a colon as a semicolon, so for a colon form the tracker, which reads
    // one as tmux does, is the reference.
    const alloc = std.testing.allocator;
    const prefix = "\x1b[1;3;38;5;9;48;5;10m";
    const Case = struct { escape: []const u8, resets: bool };
    for ([_]Case{
        .{ .escape = "\x1b[38;05;0m", .resets = false },
        .{ .escape = "\x1b[48;02;0;0;0m", .resets = false },
        .{ .escape = "\x1b[38;0m", .resets = true },
        .{ .escape = "\x1b[38;2;0m", .resets = true },
        .{ .escape = "\x1b[38;0;4m", .resets = true },
        .{ .escape = "\x1b[38;5:1;0m", .resets = true },
        .{ .escape = "\x1b[38;2;1:2;0;0m", .resets = true },
        .{ .escape = "\x1b[:1m", .resets = false },
        .{ .escape = "\x1b[0:1m", .resets = false },
        .{ .escape = "\x1b[4:0m", .resets = false },
    }) |case| {
        errdefer std.debug.print("escape \"{f}\"\n", .{@import("fuzz_seed").preview(case.escape)});
        const text = try std.mem.concat(alloc, u8, &.{ prefix, "A", case.escape });
        defer alloc.free(text);
        // The tracker: nothing of the prefix is left after a reset.
        var with_prefix: [SgrState.max_opens_bytes]u8 = undefined;
        var alone: [SgrState.max_opens_bytes]u8 = undefined;
        const tracker_opens = with_prefix[0..stateAfter(text).writeOpens(&with_prefix)];
        try std.testing.expectEqual(case.resets, std.mem.eql(u8, tracker_opens, alone[0..stateAfter(case.escape).writeOpens(&alone)]));
        // The log: a reset clears it, and its replay draws what the text drew.
        var pacer = AssistantPacer{};
        pacer.updateSgrFromEmitted(text);
        try std.testing.expectEqual(case.resets, !std.mem.startsWith(u8, pacer.restore_log.bytes[0..pacer.restore_log.len], prefix));
        var buf: [RestoreLog.max_bytes]u8 = undefined;
        try expectRestoreDrawsAsOriginal(alloc, text, buf[0..pacer.restore_log.writeRestore(&buf)]);
        if (std.mem.findScalar(u8, case.escape, ':') != null) continue;
        // The engine: a cell after the escape looks the same with the prefix
        // before it and without.
        const drawn = try std.mem.concat(alloc, u8, &.{ text, "X" });
        defer alloc.free(drawn);
        const drawn_alone = try std.mem.concat(alloc, u8, &.{ case.escape, "X" });
        defer alloc.free(drawn_alone);
        try std.testing.expectEqual(case.resets, (try cellStyleOf(alloc, drawn, 'X')).eql(try cellStyleOf(alloc, drawn_alone, 'X')));
    }
}

/// Flips a pacer that showed a heading's first letter, with the rest of the
/// heading still to show, from `from` to `to` on `alloc`, and checks that a
/// flip that fails leaves the tracked state, the restore log, and the tail
/// as they were. Test helper.
fn flipKeepsOldThemeOnFailure(alloc: Allocator, from: shared_theme.Theme, to: shared_theme.Theme) !void {
    var pacer = AssistantPacer{};
    defer pacer.deinit(std.testing.allocator);
    shared_theme.activate(from);
    pacer.updateSgrFromEmitted(from.heading_open);
    pacer.updateSgrFromEmitted("H");
    for ([_][]const u8{ "EAD ", from.inline_code_open, "code", shared_theme.closingFor(from.inline_code_open), " more", shared_theme.closingFor(from.heading_open) }) |part| {
        try pacer.enqueue(std.testing.allocator, part);
    }
    const sgr = pacer.sgr;
    const log = pacer.restore_log;
    const pending = try std.testing.allocator.dupe(u8, pacer.pending.items);
    defer std.testing.allocator.free(pending);
    shared_theme.activate(to);
    pacer.retintForTheme(alloc, from, to) catch |err| {
        var want: [SgrState.max_opens_bytes]u8 = undefined;
        var got: [SgrState.max_opens_bytes]u8 = undefined;
        try @import("fuzz_seed").expectEqualEscaped(want[0..sgr.writeOpens(&want)], got[0..pacer.sgr.writeOpens(&got)]);
        try @import("fuzz_seed").expectEqualEscaped(log.bytes[0..log.len], pacer.restore_log.bytes[0..pacer.restore_log.len]);
        try std.testing.expectEqual(log.collapsed, pacer.restore_log.collapsed);
        try @import("fuzz_seed").expectEqualEscaped(pending, pacer.pending.items);
        return err;
    };
}

test "a live flip that runs out of memory leaves the tracked state, the restore log, and the tail in the old theme" {
    // From #5375's deep review: the flip changed the state and the log
    // before it allocated the new tail, so a failed allocation left them in
    // the new theme and the tail, which the caller keeps, in the old one.
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const a = probeTheme("probe-a", "\x1b[1;38;5;196m", "\x1b[38;5;94m");
    const b = probeTheme("probe-b", "\x1b[1;38;5;21m", "\x1b[1;38;5;30m");
    try @import("../../core/shared/testing_allocator.zig").expectEachAllocationFailureReturned(flipKeepsOldThemeOnFailure, .{ a, b });
}

test "words a tick shows after the restore log collapsed take the new theme on a live flip" {
    // From #5444's live run: a collapsed log held the state's opens, with a
    // slot's bold and color as two escapes, and the restore before each
    // later tick wrote them into the transcript, whose retint maps only a
    // slot's whole escape. After /theme the words of those ticks kept the
    // old color. fx before #5375 restored each slot's whole escape.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var themes: [2]shared_theme.Theme = .{ shared_theme.fx_dark, shared_theme.fx_dark };
    themes[0].name = "probe-a";
    themes[0].inline_code_open = "\x1b[1;38;5;94m";
    themes[1].name = "probe-b";
    themes[1].inline_code_open = "\x1b[1;38;5;30m";
    // Eleven bold code spans of 22 SGR bytes and an emphasis of 9 fill 251
    // of the log's 256 bytes, so the long span's open collapses it.
    var texts: [2][]u8 = undefined;
    for (&texts, themes, 0..) |*text, theme, made| {
        errdefer for (texts[0..made]) |done| alloc.free(done);
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(alloc);
        const code = theme.inline_code_open;
        const close = shared_theme.closingFor(code);
        for (0..11) |index| try bytes.print(alloc, "{s}c{d:0>2}{s} ", .{ code, index, close });
        try bytes.print(alloc, "\x1b[3mi\x1b[23m {s}", .{code});
        for (1..31) |index| try bytes.print(alloc, "CODE{d:0>2} ", .{index});
        try bytes.appendSlice(alloc, close);
        text.* = try bytes.toOwnedSlice(alloc);
    }
    defer for (texts) |text| alloc.free(text);

    // A flip at any tick draws what a render in the new theme draws.
    for (1..13) |at| {
        errdefer std.debug.print("flip at tick {d}\n", .{at});
        const drawn = try pacedAcrossFlips(alloc, texts[0], &themes, &[_]usize{at});
        defer alloc.free(drawn);
        try expectSameCells(alloc, texts[1], drawn);
    }

    // The collapsed log restores the slot's whole escape, which the
    // transcript's retint maps.
    shared_theme.activate(themes[0]);
    var probe = AssistantPacer{};
    probe.updateSgrFromEmitted(texts[0][0..std.mem.find(u8, texts[0], "CODE01").?]);
    try std.testing.expect(probe.restore_log.collapsed);
    var restore: [RestoreLog.max_bytes]u8 = undefined;
    try @import("fuzz_seed").expectEqualEscaped(themes[0].inline_code_open, restore[0..probe.restore_log.writeRestore(&restore)]);
}

/// An italic that stays on, `spans` closed spans opened with `open`, then a
/// span opened with `open` around twenty words, its close, and words after
/// it. Caller owns the returned bytes. Test helper.
fn closedSpansThenLongSpan(alloc: Allocator, spans: usize, open: []const u8) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    const close = shared_theme.closingFor(open);
    try bytes.appendSlice(alloc, "\x1b[3m");
    for (0..spans) |index| {
        try bytes.print(alloc, "{s}c{d:0>2}{s} ", .{ open, index, close });
    }
    try bytes.appendSlice(alloc, open);
    for (1..21) |index| try bytes.print(alloc, "SPAN{d:0>2} ", .{index});
    try bytes.appendSlice(alloc, close);
    for (1..6) |index| try bytes.print(alloc, " AFTER{d}", .{index});
    return bytes.toOwnedSlice(alloc);
}

test "a live flip on a collapsed restore log draws the rest of the span in the new open, whatever it sets, and nothing past its close" {
    // From #5444's deep review (FXC-3798, B1): a flip mapped a collapsed
    // log's state color by color, while the tail's closes took the spans
    // of the retinted log. So a span whose open moved from a background to
    // a foreground, or back, drew the rest of its words in no style; one
    // whose new open dropped bold kept it, past the span's close too; and
    // one whose new open added a background or bold missed it.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const Slot = enum { inline_code, heading };
    const Case = struct { name: []const u8, slot: Slot, from: []const u8, to: []const u8 };
    for ([_]Case{
        .{ .name = "inline code from a background to a foreground", .slot = .inline_code, .from = "\x1b[48;5;94m", .to = "\x1b[38;5;30m" },
        .{ .name = "inline code from a foreground to a background", .slot = .inline_code, .from = "\x1b[38;5;94m", .to = "\x1b[48;5;24m" },
        .{ .name = "inline code that drops bold", .slot = .inline_code, .from = "\x1b[1;38;5;94m", .to = "\x1b[38;5;30m" },
        .{ .name = "inline code that adds a background", .slot = .inline_code, .from = "\x1b[38;5;94m", .to = "\x1b[38;5;30;48;5;236m" },
        .{ .name = "a heading that adds bold", .slot = .heading, .from = "\x1b[38;5;196m", .to = "\x1b[1;38;5;21m" },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        // Enough closed spans in the first theme to pass the log's bound.
        const spans = RestoreLog.max_bytes / (case.from.len + shared_theme.closingFor(case.from).len) + 1;
        var themes: [2]shared_theme.Theme = undefined;
        var texts: [2][]u8 = undefined;
        for (&themes, &texts, [_][]const u8{ case.from, case.to }, [_][]const u8{ "probe-a", "probe-b" }, 0..) |*theme, *text, open, name, made| {
            errdefer for (texts[0..made]) |done| alloc.free(done);
            theme.* = switch (case.slot) {
                .inline_code => probeTheme(name, "\x1b[38;5;160m", open),
                .heading => probeTheme(name, open, "\x1b[38;5;94m"),
            };
            text.* = try closedSpansThenLongSpan(alloc, spans, open);
        }
        defer for (texts) |text| alloc.free(text);
        // The log collapsed before the long span's words show.
        shared_theme.activate(themes[0]);
        var probe = AssistantPacer{};
        probe.updateSgrFromEmitted(texts[0][0..std.mem.find(u8, texts[0], "SPAN01").?]);
        try std.testing.expect(probe.restore_log.collapsed);
        for (1..20) |at| {
            errdefer std.debug.print("flip at tick {d}\n", .{at});
            const drawn = try pacedAcrossFlips(alloc, texts[0], &themes, &[_]usize{at});
            defer alloc.free(drawn);
            try expectSameCells(alloc, texts[1], drawn);
        }
    }
}

test "a collapsed restore writes each color's whole escape in the text's order, so a flip retints it as it retints the text" {
    // From #5444's deep review (FXC-3798, follow-up 3): a collapsed log
    // wrote an escape apart, as opens, when the text had ended something it
    // set or set its background apart, and no escape of a flip's map
    // matched those opens, so the rest of the span kept the old colors.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const Case = struct {
        name: []const u8,
        from: [2][]const u8,
        to: [2][]const u8,
        text: []const u8,
        restore: []const u8,
    };
    for ([_]Case{
        .{
            .name = "an attribute the text ended",
            .from = .{ "\x1b[1;38;5;141m", "\x1b[38;5;94m" },
            .to = .{ "\x1b[1;3;38;5;21m", "\x1b[38;5;30m" },
            .text = "\x1b[1;38;5;141mh\x1b[22mx",
            .restore = "\x1b[1;38;5;141m\x1b[22m",
        },
        .{
            .name = "an attribute set apart, opened first",
            .from = .{ "\x1b[38;5;141m", "\x1b[38;5;94m" },
            .to = .{ "\x1b[38;5;21m", "\x1b[1;38;5;30m" },
            .text = "\x1b[1mb\x1b[38;5;94mc",
            .restore = "\x1b[1m\x1b[38;5;94m",
        },
        .{
            .name = "a background set before the foreground",
            .from = .{ "\x1b[38;5;141;48;5;235m", "\x1b[38;5;94m" },
            .to = .{ "\x1b[38;5;21;48;5;17m", "\x1b[38;5;30m" },
            .text = "\x1b[38;5;141;48;5;235mh\x1b[38;5;94mc",
            .restore = "\x1b[38;5;141;48;5;235m\x1b[38;5;94m",
        },
        .{
            .name = "a background set after the foreground",
            .from = .{ "\x1b[38;5;141m", "\x1b[1;48;5;236m" },
            .to = .{ "\x1b[38;5;21m", "\x1b[48;5;237m" },
            .text = "\x1b[38;5;141mh\x1b[1;48;5;236mc",
            .restore = "\x1b[38;5;141m\x1b[1;48;5;236m",
        },
        .{
            .name = "a background the text ended",
            .from = .{ "\x1b[38;5;141;48;5;235m", "\x1b[38;5;94m" },
            .to = .{ "\x1b[38;5;21;48;5;17m", "\x1b[38;5;30m" },
            .text = "\x1b[38;5;141;48;5;235mh\x1b[49mx",
            .restore = "\x1b[38;5;141;48;5;235m\x1b[49m",
        },
        .{
            .name = "an attribute an off code ended with another, opened again",
            .from = .{ "\x1b[1;2;38;5;141m", "\x1b[38;5;94m" },
            .to = .{ "\x1b[2;38;5;21m", "\x1b[38;5;30m" },
            .text = "\x1b[1;2;38;5;141mh\x1b[22m\x1b[2mx",
            .restore = "\x1b[2m\x1b[1;2;38;5;141m\x1b[22m\x1b[2m",
        },
    }) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        const from = probeTheme("probe-a", case.from[0], case.from[1]);
        const to = probeTheme("probe-b", case.to[0], case.to[1]);
        shared_theme.activate(from);
        var buf: [RestoreLog.max_bytes]u8 = undefined;
        const restore = buf[0..stateAfter(case.text).writeRestore(&buf)];
        try @import("fuzz_seed").expectEqualEscaped(case.restore, restore);
        try expectRestoreDrawsAsOriginal(alloc, case.text, restore);
        // A flip retints the restore, as the transcript holds it, and the
        // text alike.
        shared_theme.activate(to);
        var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
        const map = theme_retint.tokens(from, to, &token_buf);
        const text = (try theme_retint.rewrite(alloc, case.text, map)) orelse try alloc.dupe(u8, case.text);
        defer alloc.free(text);
        const retinted = (try theme_retint.rewrite(alloc, restore, map)) orelse try alloc.dupe(u8, restore);
        defer alloc.free(retinted);
        try expectRestoreDrawsAsOriginal(alloc, text, retinted);
    }
}

test "an off code ends an attribute's place apart, so a color's SGR that turns it on again sets it with the color" {
    // From #5444's deep review (FXC-3798, follow-up 4): `set_apart` was
    // cleared only for an attribute that was off after the whole SGR, so
    // bold that `ESC[22;1;38;5;94m` ended and set again with its color
    // still read as set apart from any color.
    var sgr: SgrState = .{};
    sgr.apply("\x1b[1m");
    try std.testing.expect(sgr.set_apart.bold);
    sgr.apply("\x1b[22;1;38;5;94m");
    try std.testing.expect(sgr.bold);
    try std.testing.expect(!sgr.set_apart.bold);
    // An SGR with no color that turns it on again sets it apart again.
    sgr.apply("\x1b[22;1m");
    try std.testing.expect(sgr.set_apart.bold);
    // The colon form of the underline's off code ends its place too.
    sgr.apply("\x1b[4m");
    sgr.apply("\x1b[4:0;4;38;5;95m");
    try std.testing.expect(sgr.underline);
    try std.testing.expect(!sgr.set_apart.underline);
}

test "the SGR tracker and the retint read a colon parameter alike" {
    // From #5444's deep review (FXC-3798, B2): the retint took any 38, 48,
    // or 58 colon form for a color, so after a reset it read
    // `ESC[0;38:5m` as setting one, while the tracker, as tmux 3.6, reads
    // a color form only with its mode and all its parts.
    const Case = struct { form: []const u8, sets: bool };
    for ([_]Case{
        .{ .form = "38:5", .sets = false },
        .{ .form = "38:", .sets = false },
        .{ .form = "38:2:1:2", .sets = false },
        .{ .form = "38:7:1", .sets = false },
        .{ .form = "48:5", .sets = false },
        .{ .form = "58:2:1:2", .sets = false },
        .{ .form = "38:2:1:2:3:4:5:6", .sets = false },
        .{ .form = "38:2:1:256:3", .sets = false },
        .{ .form = "4:0", .sets = false },
        .{ .form = "4:9", .sets = false },
        .{ .form = "1:0", .sets = false },
        .{ .form = ":1", .sets = false },
        .{ .form = "38:5:1", .sets = true },
        .{ .form = "38:5:", .sets = true },
        .{ .form = "48:2::1:2:3", .sets = true },
        .{ .form = "38:2:1:2:3", .sets = true },
        .{ .form = "58:5:1", .sets = true },
        .{ .form = "4:3", .sets = true },
    }) |case| {
        errdefer std.debug.print("form {s}\n", .{case.form});
        var buf: [64]u8 = undefined;
        const escape = try std.mem.print(&buf, "\x1b[0;{s}m", .{case.form});
        try std.testing.expectEqual(if (case.sets) theme_retint.Reset.reset_then_sets else .reset_only, theme_retint.resetOf(escape));
        // The tracker keeps no underline color.
        if (std.mem.startsWith(u8, case.form, "58:")) continue;
        var sgr: SgrState = .{};
        sgr.apply(escape);
        try std.testing.expectEqual(case.sets, sgr.isActive());
    }
}

test "an attributed theme style retints on a live flip, and the restore draws what the retinted text draws" {
    // From #4835's review: the foreground kept only its color parameters,
    // but a live theme flip still looked them up by each slot's whole
    // escape, so a heading or keyword style that also sets bold kept the
    // old color for the rest of the span. The restore replays the retinted
    // log (FXC-3667), so a flip into a style that sets bold gives the rest
    // of the span that bold, as the transcript's retint gives the shown
    // part and a render in the new theme draws it; a bold the text ended
    // stays off.
    const alloc = std.testing.allocator;
    const Case = struct { slot: enum { heading, keyword }, before: []const u8, after: []const u8, first: []const u8, want: []const u8, old: []const u8, fg: vt_emulator.Color, bold: bool };
    for ([_]Case{
        // The text keeps the bold, so the new escape restores whole.
        .{ .slot = .heading, .before = "\x1b[1;38;2;0;255;0m", .after = "\x1b[1;38;2;255;0;0m", .first = "\x1b[1;38;2;0;255;0mA", .want = "\x1b[0m\x1b[1;38;2;255;0;0mB", .old = "0;255;0", .fg = .{ .rgb = .{ .r = 255, .g = 0, .b = 0 } }, .bold = true },
        .{ .slot = .keyword, .before = "\x1b[1;38;2;130;210;206m", .after = "\x1b[1;38;2;1;2;3m", .first = "\x1b[1;38;2;130;210;206mA", .want = "\x1b[0m\x1b[1;38;2;1;2;3mB", .old = "130;210;206", .fg = .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } }, .bold = true },
        // The old style set no bold and the new one does: the bold comes
        // with the new color, as in the retinted text.
        .{ .slot = .heading, .before = "\x1b[38;5;200m", .after = "\x1b[1;38;5;100m", .first = "\x1b[38;5;200mA", .want = "\x1b[0m\x1b[1;38;5;100mB", .old = "38;5;200", .fg = .{ .indexed = 100 }, .bold = true },
        // The text ended the bold: the replay ends it again.
        .{ .slot = .heading, .before = "\x1b[1;38;5;200m", .after = "\x1b[1;38;5;100m", .first = "\x1b[1;38;5;200mA\x1b[22m", .want = "\x1b[0m\x1b[1;38;5;100m\x1b[22mB", .old = "38;5;200", .fg = .{ .indexed = 100 }, .bold = false },
    }) |case| {
        errdefer std.debug.print("{t} {s} -> {s}\n", .{ case.slot, case.before[1..], case.after[1..] });
        var before = shared_theme.fx_dark;
        var after = shared_theme.fx_light;
        switch (case.slot) {
            .heading => {
                before.heading_open = case.before;
                after.heading_open = case.after;
            },
            .keyword => {
                before.syntax.keyword_style = case.before;
                after.syntax.keyword_style = case.after;
            },
        }
        const emitted = try emittedAfterLiveFlip(alloc, before, after, case.first);
        defer alloc.free(emitted);
        try std.testing.expectEqualStrings(case.want, emitted);
        try std.testing.expect(std.mem.find(u8, emitted, case.old) == null);
        const drawn = try std.mem.concat(alloc, u8, &.{ case.first, emitted });
        defer alloc.free(drawn);
        const style = try cellStyleOf(alloc, drawn, 'B');
        try std.testing.expect(style.fg.eql(case.fg));
        try std.testing.expectEqual(case.bold, style.flags.bold);
    }
}

test "a colon color form that a terminal ignores leaves the foreground" {
    // From #4835's review: a colon parameter set the foreground to its own
    // bytes whatever its form, so `ESC[38:5m` replaced red, and the next
    // row opened no red where tmux kept it. tmux 3.6 applies a colon color
    // only with an index after its 5, or three values up to 255 after its
    // 2, alone or after a color space, in at most seven parts
    // (`input_csi_dispatch_sgr_colon`), and ignores any other form whole.
    const Case = struct { then: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .then = "\x1b[38:5m", .want = "\x1b[31m" },
        .{ .then = "\x1b[38:m", .want = "\x1b[31m" },
        .{ .then = "\x1b[38:2:1:2m", .want = "\x1b[31m" },
        .{ .then = "\x1b[38:2:1:2:300m", .want = "\x1b[31m" },
        .{ .then = "\x1b[38:2:9:1:2:3:4:5m", .want = "\x1b[31m" },
        .{ .then = "\x1b[38:7:1m", .want = "\x1b[31m" },
        .{ .then = "\x1b[38:2:99999999999:1:2:3m", .want = "\x1b[31m" },
        // The forms tmux applies restore as written, so a terminal reads
        // them again as it read them first: an empty or too large index is
        // its default color.
        .{ .then = "\x1b[38:5:1m", .want = "\x1b[38:5:1m" },
        .{ .then = "\x1b[38:05:2m", .want = "\x1b[38:05:2m" },
        .{ .then = "\x1b[38:5:m", .want = "\x1b[38:5:m" },
        .{ .then = "\x1b[38:2:1:2:3m", .want = "\x1b[38:2:1:2:3m" },
        .{ .then = "\x1b[38:2::1:2:3m", .want = "\x1b[38:2::1:2:3m" },
        .{ .then = "\x1b[38:2:9:1:2:3:4m", .want = "\x1b[38:2:9:1:2:3:4m" },
    }) |case| {
        errdefer std.debug.print("then {s}\n", .{case.then[1..]});
        var sgr: SgrState = .{};
        sgr.apply("\x1b[31m");
        sgr.apply(case.then);
        var opens: [96]u8 = undefined;
        try std.testing.expectEqualStrings(case.want, opens[0..sgr.writeOpens(&opens)]);
    }
}

test "a colon underline or attribute form reads as a terminal reads it" {
    // From #4835's review: a colon parameter read as the value before its
    // colon, so `ESC[4:0m`, underline off in T.416, xterm, and tmux, turned
    // underline on, and the next row opened it. tmux 3.6 reads `4:0` as
    // off and `4:1` to `4:5` as an underline style, and ignores any other
    // colon form whole, such as `4:6`, `4:0:0`, `0:1`, or `3:1`.
    const Case = struct { opens: []const u8, then: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .opens = "\x1b[4;31m", .then = "\x1b[4:0m", .want = "\x1b[31m" },
        .{ .opens = "\x1b[4m", .then = "\x1b[04:00m", .want = "" },
        .{ .opens = "", .then = "\x1b[4:3m", .want = "\x1b[4m" },
        .{ .opens = "\x1b[4m", .then = "\x1b[4:6m", .want = "\x1b[4m" },
        .{ .opens = "\x1b[4m", .then = "\x1b[4:m", .want = "\x1b[4m" },
        .{ .opens = "\x1b[4m", .then = "\x1b[4:0:0m", .want = "\x1b[4m" },
        .{ .opens = "\x1b[1m", .then = "\x1b[0:1m", .want = "\x1b[1m" },
        .{ .opens = "", .then = "\x1b[3:1m", .want = "" },
    }) |case| {
        errdefer std.debug.print("opens {s} then {s}\n", .{ case.opens[@min(1, case.opens.len)..], case.then[1..] });
        var sgr: SgrState = .{};
        if (case.opens.len > 0) sgr.apply(case.opens);
        sgr.apply(case.then);
        var opens: [96]u8 = undefined;
        try std.testing.expectEqualStrings(case.want, opens[0..sgr.writeOpens(&opens)]);
    }

    // A slot that sets underline leaves it off once the text turned it off.
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var underlined_link = shared_theme.fx_dark;
    underlined_link.link_style = "\x1b[4;38;5;141m";
    shared_theme.activate(underlined_link);
    var sgr: SgrState = .{};
    sgr.apply(underlined_link.link_style);
    sgr.apply("\x1b[4:0m");
    var opens: [96]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[38;5;141m", opens[0..sgr.writeOpens(&opens)]);
}

test "theme change retints queued custom inline code and links to their own colors" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    var dark = shared_theme.fx_dark;
    dark.name = "probe-dark";
    dark.inline_code_open = "\x1b[38;2;136;192;208m";
    dark.link_style = "\x1b[38;2;129;161;193m";
    var light = shared_theme.fx_light;
    light.name = "probe-light";
    light.inline_code_open = "\x1b[38;2;23;108;116m";
    light.link_style = "\x1b[38;2;0;100;176m";

    try pacer.enqueue(alloc, "x\x1b[38;2;136;192;208mcode\x1b[39m \x1b[38;2;129;161;193mlink\x1b[39m");
    try pacer.retintForTheme(alloc, dark, light);
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.tick(alloc, 100_000_000, cap.callbacks());

    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "\x1b[38;2;23;108;116mcode") != null);
    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "\x1b[38;2;0;100;176mlink") != null);
    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "136;192;208") == null);
    try std.testing.expect(std.mem.find(u8, cap.emitted.items, "129;161;193") == null);
}

test "underline style is restored across rendered blocks" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[4mHeading");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.enqueue(alloc, "\x1b[24m");
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    try std.testing.expect(std.mem.find(
        u8,
        cap.emitted.items,
        "Heading\x1b[0m\x1b[4m\x1b[24m",
    ) != null);
    try std.testing.expect(!pacer.hasPending());
    try expectNoSplitEscapeInEmits(&cap);

    var sgr: SgrState = .{};
    sgr.apply("\x1b[4m");
    try std.testing.expect(sgr.isActive());
    var opens: [16]u8 = undefined;
    const opens_len = sgr.writeOpens(&opens);
    try std.testing.expectEqualStrings("\x1b[4m", opens[0..opens_len]);
    sgr.apply("\x1b[24m");
    try std.testing.expect(!sgr.isActive());
}

test "no sgr prefix emitted when state is clean" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "hello");
    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.tick(alloc, 100_000_000, cap.callbacks());
    try std.testing.expectEqualStrings("hello", cap.emitted.items);
}

test "sgr state clears after closing code" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "\x1b[1mA\x1b[22mB");
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expect(!pacer.sgr.bold);
}

test "sgr state reads each parameter by its value, as a terminal does" {
    // From #4802's ship gate: an off code in a multi-parameter SGR, and a
    // reset with a leading zero, left the style on, so a wrapped tool
    // status row opened again a style its text had ended.
    const Case = struct { opens: []const u8, then: []const u8, bold: bool, dim: bool = false, italic: bool = false, underline: bool = false, fg: bool = false };
    for ([_]Case{
        // From #4802's review: a color introducer takes its operands only
        // after a 5 or a 2 that as many parameters follow, so the 0 of
        // `48;0` and `58;0` resets, and a mode is read by its value.
        .{ .opens = "\x1b[1m", .then = "\x1b[48;0m", .bold = false },
        .{ .opens = "\x1b[1m", .then = "\x1b[58;0m", .bold = false },
        .{ .opens = "\x1b[1m", .then = "\x1b[38;0m", .bold = false },
        .{ .opens = "\x1b[1m", .then = "\x1b[38;5m", .bold = true },
        .{ .opens = "", .then = "\x1b[038;5;1m", .bold = false, .fg = true },
        .{ .opens = "", .then = "\x1b[38;02;1;2;3m", .bold = false, .fg = true },
        .{ .opens = "", .then = "\x1b[38:5:1m", .bold = false, .fg = true },
        // Too few operands for `38;2`: the introducer stands alone, and
        // the 2, 1, and 2 after it are dim and bold.
        .{ .opens = "", .then = "\x1b[38;2;1;2m", .bold = true, .dim = true },
        // Only digits and separators make an SGR.
        .{ .opens = "\x1b[1m", .then = "\x1b[0;>1m", .bold = true },
        .{ .opens = "", .then = "\x1b[+1m", .bold = false },
        // `parseUnsigned` reads `_` as a digit separator, so `0_1` would
        // read as 1.
        .{ .opens = "", .then = "\x1b[0_1m", .bold = false },
        .{ .opens = "\x1b[1;38;5;1m", .then = "\x1b[22;39m", .bold = false },
        .{ .opens = "\x1b[1m", .then = "\x1b[1;22m", .bold = false },
        .{ .opens = "\x1b[4;1m", .then = "\x1b[24;39m", .bold = true },
        .{ .opens = "\x1b[1;3m", .then = "\x1b[00m", .bold = false },
        .{ .opens = "\x1b[1;3m", .then = "\x1b[0;3m", .bold = false, .italic = true },
        .{ .opens = "\x1b[1m", .then = "\x1b[;4m", .bold = false, .underline = true },
        // A color's parameters are not attributes, and a private marker
        // makes no SGR.
        .{ .opens = "", .then = "\x1b[38;5;1;1m", .bold = true, .fg = true },
        .{ .opens = "", .then = "\x1b[48;2;1;3;4m", .bold = false },
        .{ .opens = "\x1b[1m", .then = "\x1b[>4;0m", .bold = true },
    }) |case| {
        errdefer std.debug.print("opens {s} then {s}\n", .{ case.opens[@min(1, case.opens.len)..], case.then[1..] });
        var sgr: SgrState = .{};
        if (case.opens.len > 0) sgr.apply(case.opens);
        sgr.apply(case.then);
        try std.testing.expectEqual(case.bold, sgr.bold);
        try std.testing.expectEqual(case.dim, sgr.dim);
        try std.testing.expectEqual(case.italic, sgr.italic);
        try std.testing.expectEqual(case.underline, sgr.underline);
        try std.testing.expectEqual(case.fg, sgr.fg != .none);
    }
}

test "a foreground set with an attribute opens again without it once the attribute ends" {
    // From #4802's review: the foreground kept the whole SGR that set it, so
    // after `ESC[1;31m` and `ESC[22m` a wrapped row opened bold again.
    const Case = struct { opens: []const u8, end: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .opens = "\x1b[1;31m", .end = "\x1b[22m", .want = "\x1b[31m" },
        .{ .opens = "\x1b[1;38;5;245m", .end = "\x1b[22m", .want = "\x1b[38;5;245m" },
        .{ .opens = "\x1b[2;31m", .end = "\x1b[22m", .want = "\x1b[31m" },
        .{ .opens = "\x1b[3;31m", .end = "\x1b[23m", .want = "\x1b[31m" },
        .{ .opens = "\x1b[4;31m", .end = "\x1b[24m", .want = "\x1b[31m" },
        .{ .opens = "\x1b[9;38;2;1;2;3m", .end = "\x1b[29m", .want = "\x1b[38;2;1;2;3m" },
        .{ .opens = "\x1b[1;38:5:1m", .end = "\x1b[22m", .want = "\x1b[38:5:1m" },
        // A later color in the same SGR is the one that holds.
        .{ .opens = "\x1b[31;1;38;5;2m", .end = "\x1b[22m", .want = "\x1b[38;5;2m" },
    }) |case| {
        errdefer std.debug.print("opens {s} end {s}\n", .{ case.opens[1..], case.end[1..] });
        var sgr: SgrState = .{};
        sgr.apply(case.opens);
        sgr.apply(case.end);
        var opens: [64]u8 = undefined;
        try std.testing.expectEqualStrings(case.want, opens[0..sgr.writeOpens(&opens)]);
    }
}

test "tick on empty pacer without deferred finish is a no-op" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.tick(alloc, 0, cap.callbacks());
    try pacer.tick(alloc, 1_000_000_000, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.emitted.items.len);
    try std.testing.expectEqual(@as(usize, 0), cap.finish_count);
}

test "link color is tracked and restored like the themed inline-code color" {
    const link_open = shared_theme.current().link_style;
    var sgr: SgrState = .{};
    sgr.apply("\x1b[4m");
    sgr.apply(link_open);
    try std.testing.expect(sgr.fg == .link);
    try std.testing.expect(sgr.isActive());

    var opens: [96]u8 = undefined;
    const opens_len = sgr.writeOpens(&opens);
    const serialized = opens[0..opens_len];
    try std.testing.expect(std.mem.find(u8, serialized, "\x1b[4m") != null);
    try std.testing.expect(std.mem.find(u8, serialized, link_open) != null);

    sgr.apply("\x1b[39m");
    try std.testing.expect(sgr.fg == .none);
    sgr.apply("\x1b[24m");
    try std.testing.expect(!sgr.isActive());
}

test "any foreground color restores after a row reset, not just known opens" {
    var sgr: SgrState = .{};
    sgr.apply("\x1b[38;5;204m");
    try std.testing.expect(sgr.fg == .other);

    var opens: [32]u8 = undefined;
    const opens_len = sgr.writeOpens(&opens);
    try std.testing.expectEqualStrings("\x1b[38;5;204m", opens[0..opens_len]);

    // Combined forms carry the color with the attribute; the color restores
    // on its own.
    sgr.apply("\x1b[1;38;2;255;0;0m");
    try std.testing.expect(sgr.fg == .other);
    try std.testing.expect(sgr.bold);
    const combined_len = sgr.writeOpens(&opens);
    try std.testing.expectEqualStrings("\x1b[1m\x1b[38;2;255;0;0m", opens[0..combined_len]);

    sgr.apply("\x1b[39m");
    try std.testing.expect(sgr.fg == .none);
    try std.testing.expect(sgr.bold);
}

test "a tail is due only once the bytes enqueued before it have left" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // Ten bytes enqueued; the last two are an incomplete UTF-8 sequence, so
    // only eight leave on the first tick.
    try pacer.enqueue(alloc, "abcdefgh\xe2\x82");
    try pacer.setTail(alloc, 1);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);
    try std.testing.expectEqual(@as(usize, 2), pacer.pending.items.len);

    try pacer.enqueue(alloc, "\xac");
    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
    try expectNoSplitEscapeInEmits(&cap);
}

test "a tail set with nothing pending is due on the next tick" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.setTail(alloc, 5);
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 5), cap.tail_ids[0]);
}

test "dropTail cancels the tail" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "abc");
    try pacer.setTail(alloc, 1);
    pacer.dropTail();

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("abc", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);
}

test "tail FIFO reveal reaching a newer slot reports only the newest id and never reports older ones" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // Warm up arrival rate (>= 80/s) inside the 100ms window so a 2-slot burst reveals both in one tick.
    for (101..109) |warmup_id| {
        try pacer.enqueue(alloc, "w ");
        try pacer.setTail(alloc, warmup_id);
    }
    const next_ns = try drainPacerWithFrameTicks(&pacer, alloc, 0, cap.callbacks());
    cap.tail_count = 0;

    try pacer.enqueue(alloc, "abc");
    try pacer.setTail(alloc, 1);
    try pacer.enqueue(alloc, "def");
    try pacer.setTail(alloc, 2);
    try std.testing.expectEqual(@as(usize, 2), pacer.tail_slots.items.len);

    try pacer.tick(alloc, next_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 2), cap.tail_ids[0]);
    try std.testing.expectEqual(@as(usize, 0), pacer.tail_slots.items.len);

    try pacer.tick(alloc, next_ns + reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expect(!pacer.hasPending());
}

test "bytes enqueued after a tail do not delay it" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "abc");
    try pacer.setTail(alloc, 1);
    try pacer.enqueue(alloc, "\xe2\x82");

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("abc", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
    try std.testing.expectEqual(@as(usize, 2), pacer.pending.items.len);
}

test "clear drops the tail with the text before it" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "abc");
    try pacer.setTail(alloc, 1);
    pacer.clear(alloc);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);
}

test "discardPendingText drops the tail with the text before it" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.enqueue(alloc, "abc");
    try pacer.setTail(alloc, 1);
    pacer.discardPendingText();

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);
}

test "a theme retint that changes the pending length makes the tail wait for all pending text" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    var light = shared_theme.fx_light;
    light.name = "tail-light";
    light.inline_code_open = "\x1b[38;5;1m";
    var dark = shared_theme.fx_dark;
    dark.name = "tail-dark";
    dark.inline_code_open = "\x1b[38;2;136;192;208m";

    // The last two bytes are an incomplete UTF-8 sequence that stays pending.
    try pacer.enqueue(alloc, "x\x1b[38;5;1mcode\xe2\x82");
    try pacer.setTail(alloc, 1);
    try pacer.retintForTheme(alloc, light, dark);

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);
    try std.testing.expectEqual(@as(usize, 2), pacer.pending.items.len);

    try pacer.enqueue(alloc, "\xac");
    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
    try expectNoSplitEscapeInEmits(&cap);
}

test "windowRate computes sliding-window arrival rate over reveal_rate_window_ns" {
    const samples = [_]RateSample{
        .{ .at_ns = 0, .arrived = 10 },
        .{ .at_ns = 50 * std.time.ns_per_ms, .arrived = 4 },
        .{ .at_ns = 100 * std.time.ns_per_ms, .arrived = 5 },
        .{ .at_ns = 150 * std.time.ns_per_ms, .arrived = 3 },
    };
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), windowRate(&.{}, 100 * std.time.ns_per_ms), 0.001);
    // At 100ms, cutoff is 0ms so t=0 is excluded; t=50ms and t=100ms (9 steps) are inside.
    try std.testing.expectApproxEqAbs(@as(f64, 90.0), windowRate(&samples, 100 * std.time.ns_per_ms), 0.001);
    // At 150ms, t=50ms is excluded; t=100ms and t=150ms (8 steps) are inside.
    try std.testing.expectApproxEqAbs(@as(f64, 80.0), windowRate(&samples, 150 * std.time.ns_per_ms), 0.001);
    // After 300ms idle gap, all samples are outside the window.
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), windowRate(&samples, 450 * std.time.ns_per_ms), 0.001);
}

test "revealSteps computes backlog-proportional steps, rate-elapsed steps, and deadline finish steps" {
    try std.testing.expectEqual(@as(usize, 0), revealSteps(0, 0.0, reveal_frame_ns, null));
    try std.testing.expectEqual(@as(usize, 0), revealSteps(0, 100.0, reveal_frame_ns, 0));

    try std.testing.expectEqual(@as(usize, 1), revealSteps(1, 0.0, reveal_frame_ns, null));
    try std.testing.expectEqual(@as(usize, 1), revealSteps(6, 0.0, reveal_frame_ns, null));
    try std.testing.expectEqual(@as(usize, 4), revealSteps(20, 0.0, reveal_frame_ns, null));
    try std.testing.expectEqual(@as(usize, 160), revealSteps(1000, 0.0, reveal_frame_ns, null));
    try std.testing.expectEqual(@as(usize, 8), revealSteps(44, 0.0, reveal_frame_ns, null));
    try std.testing.expectEqual(@as(usize, 15), revealSteps(44, 0.0, 32 * std.time.ns_per_ms, null));
    try std.testing.expectEqual(@as(usize, 39), revealSteps(100, 1200.0, 32 * std.time.ns_per_ms, null));
    try std.testing.expectEqual(@as(usize, 100), revealSteps(100, 700.0, 100 * std.time.ns_per_ms, null));
    // Deadline finish: rem=68ms -> frames_left=4 -> ceil(100/4)=25; rem<=0 releases all.
    try std.testing.expectEqual(@as(usize, 25), revealSteps(100, 0.0, reveal_frame_ns, 68 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(usize, 100), revealSteps(100, 0.0, 32 * std.time.ns_per_ms, 0));
    try std.testing.expectEqual(@as(usize, 100), revealSteps(100, 0.0, 32 * std.time.ns_per_ms, -5 * std.time.ns_per_ms));
}

test "rate matching drains 24-step burst at 218/s and backlog 134 at rate 0" {
    // Burst of 24 steps with rate ~218/s drains in <= 7 ticks.
    {
        var backlog: usize = 24;
        var ticks: usize = 0;
        while (backlog > 0) : (ticks += 1) {
            const k = revealSteps(backlog, 218.0, reveal_frame_ns, null);
            try std.testing.expect(k >= 1);
            backlog -= k;
        }
        try std.testing.expect(ticks <= 7);
    }

    // Backlog 134 at rate 0: window step starts at ceil(134 * 16 / 100) = 22 and drains monotonically.
    {
        try std.testing.expectEqual(@as(usize, 22), revealSteps(134, 0.0, reveal_frame_ns, null));
        var backlog: usize = 134;
        var ticks: usize = 0;
        while (backlog > 0) : (ticks += 1) {
            const k = revealSteps(backlog, 0.0, reveal_frame_ns, null);
            try std.testing.expect(k >= 1);
            backlog -= k;
        }
        try std.testing.expectEqual(@as(usize, 0), backlog);
        try std.testing.expect(ticks > 0);
    }

    try std.testing.expectEqual(@as(usize, 0), revealSteps(0, 218.0, reveal_frame_ns, null));
}

test "hasPending is true with only tail slots queued" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);

    try std.testing.expect(!pacer.hasPending());
    try pacer.setTail(alloc, 1);
    try std.testing.expect(pacer.hasPending());
    pacer.dropTail();
    try std.testing.expect(!pacer.hasPending());
}

test "holdModelCall holds while only tail slots are queued and writes after they drain" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.setTail(alloc, 1);
    try pacer.setTail(alloc, 2);
    try std.testing.expect(try pacer.holdModelCall(alloc, held_call));
    try std.testing.expect(pacer.hasPending());

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(usize, 0), cap.call_count);
    try std.testing.expect(pacer.hasPending());

    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 2), cap.tail_count);
    try std.testing.expectEqual(@as(usize, 1), cap.call_count);
    try std.testing.expect(!pacer.hasPending());
}

test "deferred finish waits while only tail slots are queued and fires after they are revealed" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    try pacer.setTail(alloc, 1);
    try pacer.setTail(alloc, 2);
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
    try std.testing.expectEqual(@as(usize, 0), cap.finish_count);
    try std.testing.expect(pacer.hasPending());

    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, 2), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 2), cap.tail_ids[1]);
    try std.testing.expectEqual(@as(usize, 1), cap.finish_count);
    try std.testing.expect(!pacer.hasPending());
}

test "tail FIFO paces multiple slots and reports only the k-th slot due" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const k1 = revealSteps(7, 0.0, reveal_frame_ns, null);
    for (1..8) |step| {
        try pacer.enqueue(alloc, "w ");
        try pacer.setTail(alloc, step);
    }

    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(usize, k1 * 2), cap.emitted.items.len);
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, k1), cap.tail_ids[0]);
    try std.testing.expectEqual(7 - k1, pacer.tail_slots.items.len);

    // Below frame threshold: releases nothing.
    try pacer.tick(alloc, reveal_frame_ns - 1, cap.callbacks());
    try std.testing.expectEqual(@as(usize, k1 * 2), cap.emitted.items.len);
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);

    // At frame threshold: releases k2 steps according to revealSteps(remaining, windowRate, frame).
    const k2 = revealSteps(pacer.tail_slots.items.len, pacer.currentWindowRate(reveal_frame_ns), reveal_frame_ns, null);
    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    try std.testing.expectEqual(@as(usize, (k1 + k2) * 2), cap.emitted.items.len);
    try std.testing.expectEqual(@as(usize, 2), cap.tail_count);
    try std.testing.expectEqual(@as(u64, k1 + k2), cap.tail_ids[1]);
}

test "tail FIFO overflow drops the oldest slot" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);

    for (1..max_tail_slots + 3) |id| {
        try pacer.setTail(alloc, id);
    }
    try std.testing.expectEqual(max_tail_slots, pacer.tail_slots.items.len);
    try std.testing.expectEqual(@as(u64, 3), pacer.tailAt(0).id);
    try std.testing.expectEqual(@as(u64, max_tail_slots + 2), pacer.tailAt(max_tail_slots - 1).id);
}

test "without tail slots, tick releases whole words at revealSteps pace" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    const words = [_][]const u8{ "one ", "two ", "three ", "four ", "five ", "six ", "seven " };
    for (words) |w| try pacer.enqueue(alloc, w);

    const k1 = revealSteps(words.len, 0.0, reveal_frame_ns, null);
    try pacer.tick(alloc, 0, cap.callbacks());
    var expected_len: usize = 0;
    for (words[0..k1]) |w| expected_len += w.len;
    try std.testing.expectEqual(expected_len, cap.emitted.items.len);
    try std.testing.expect(pacer.hasPending());

    const k2 = revealSteps(words.len - k1, pacer.currentWindowRate(reveal_frame_ns), reveal_frame_ns, null);
    try pacer.tick(alloc, reveal_frame_ns, cap.callbacks());
    for (words[k1 .. k1 + k2]) |w| expected_len += w.len;
    try std.testing.expectEqual(expected_len, cap.emitted.items.len);
}

/// Each queued step's age in reveals, oldest first, as the trace check of
/// `tests/tla/assistant_stream/StreamTailTrace.tla` reads a run. Test helper.
const RevealAges = struct {
    ages: [64]usize = undefined,
    len: usize = 0,

    fn queue(self: *RevealAges, count: usize) void {
        for (0..count) |_| {
            self.ages[self.len] = 0;
            self.len += 1;
        }
    }

    /// Fails unless a reveal of `k` queued steps keeps `RevealInBounds`: at
    /// least ceil(backlog / W), at least the steps that waited W - 1
    /// reveals, and at most the backlog. Then the rest wait one reveal more.
    fn reveal(self: *RevealAges, k: usize) !void {
        // The spec's W, as the paced-trace driver's `StreamTailTrace.cfg`
        // sets it, not the constant, so the check does not move with the
        // pacer (FXC-4020).
        const w: usize = 7;
        var expired: usize = 0;
        for (self.ages[0..self.len]) |age| {
            if (age < w - 1) break;
            expired += 1;
        }
        try std.testing.expect(k <= self.len);
        try std.testing.expect(k >= @divCeil(self.len, w));
        try std.testing.expect(k >= expired);
        @memmove(self.ages[0 .. self.len - k], self.ages[k..self.len]);
        self.len -= k;
        for (self.ages[0..self.len]) |*age| age.* += 1;
    }
};

test "words with no tail slot show by their seventh reveal, as StreamTail.tla's age cap says, also when the frame timer fires just short of a frame" {
    // FXC-3823: paced-trace fixture (b) broke `RevealInBounds` under load. A
    // frame tick that came 15.9 ms after a reveal waited for the next wake,
    // the burst's rate left its 100 ms window, and words with no tail slot
    // had no age cap, so the last two waited eight reveals.
    const alloc = std.testing.allocator;
    const burst = "pb01 pb02 pb03 pb04 pb05 pb06 pb07 pb08 pb09 pb10 pb11 pb12\n\n";
    const Reveal = struct { at_us: i128, k: usize };
    var regular: [14]i128 = undefined;
    for (&regular, 0..) |*at, index| at.* = @as(i128, @intCast(index)) * 16_000;
    var short_frames: [24]i128 = undefined;
    for (0..12) |index| {
        const reveal_us = @as(i128, @intCast(index)) * (15_900 + 13_000);
        short_frames[2 * index] = reveal_us;
        short_frames[2 * index + 1] = reveal_us + 15_900;
    }
    const Schedule = struct { name: []const u8, ticks_us: []const i128, reveals: []const Reveal };
    for ([_]Schedule{
        // One tick a frame: the same reveals as before the age cap.
        .{ .name = "one tick a frame", .ticks_us = &regular, .reveals = &.{
            .{ .at_us = 0, .k = 2 },      .{ .at_us = 16_000, .k = 2 }, .{ .at_us = 32_000, .k = 2 },
            .{ .at_us = 48_000, .k = 2 }, .{ .at_us = 64_000, .k = 2 }, .{ .at_us = 80_000, .k = 2 },
        } },
        // The frame timer fires 15.9 ms after each reveal, and the next wake
        // comes 13 ms later: the words that waited 96 ms show at once.
        .{ .name = "timer short of a frame", .ticks_us = &short_frames, .reveals = &.{
            .{ .at_us = 0, .k = 2 },      .{ .at_us = 28_900, .k = 2 },  .{ .at_us = 57_800, .k = 2 },
            .{ .at_us = 86_700, .k = 2 }, .{ .at_us = 115_600, .k = 4 },
        } },
    }) |schedule| {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();
        try pacer.enqueue(alloc, burst);
        var ages = RevealAges{};
        ages.queue(12);
        var reveals: [12]Reveal = undefined;
        var reveal_count: usize = 0;
        var shown: usize = 0;
        errdefer std.debug.print("{s}: reveal {d}\n", .{ schedule.name, reveal_count + 1 });
        for (schedule.ticks_us) |at_us| {
            try pacer.tick(alloc, at_us * std.time.ns_per_us, cap.callbacks());
            const now_shown = std.mem.count(u8, cap.emitted.items, "pb");
            if (now_shown == shown) continue;
            try ages.reveal(now_shown - shown);
            reveals[reveal_count] = .{ .at_us = at_us, .k = now_shown - shown };
            reveal_count += 1;
            shown = now_shown;
        }
        try std.testing.expectEqual(@as(usize, 12), shown);
        try std.testing.expectEqualSlices(Reveal, schedule.reveals, reveals[0..reveal_count]);
    }
}

test "a tail slot that waited six frames shows on this reveal, as StreamTail.tla's age cap says" {
    // FXC-3823: the cap was the 100 ms drain window, a frame past W - 1
    // reveals, so at one reveal a frame a slot that waited six reveals,
    // 96 ms, could stay hidden on its seventh.
    const alloc = std.testing.allocator;
    const now_ns: i128 = 10 * std.time.ns_per_s;
    // The spec's numbers, not the constants, so a change to the cap fails
    // here (FXC-3861).
    for ([_]struct { waited_ns: i128, shown: u64 }{
        .{ .waited_ns = 96 * std.time.ns_per_ms, .shown = 3 },
        .{ .waited_ns = 80 * std.time.ns_per_ms, .shown = 1 },
    }) |case| {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = StepJumpCapture{};
        // A tail that grows by a word each time, so each is a step of its own.
        for (1..4) |id| try pacer.setTailAt(alloc, id, now_ns - case.waited_ns, .{ .words = id });
        try pacer.tick(alloc, now_ns, cap.callbacks());
        try std.testing.expectEqual(case.shown, cap.last_tail_id);
    }
}

test "every reveal of words with no tail slot stays inside the window, rate, and cap terms" {
    // FXC-3861, from #5553's gate: words left in the arrival list after a
    // reveal, or every word stamped with the first arrival, passed every
    // other test and showed more words than any term allows.
    const alloc = std.testing.allocator;
    var reply: [100 * 5]u8 = undefined;
    for (0..100) |index| _ = try std.mem.print(reply[index * 5 ..][0..5], "w{d:0>3} ", .{index});
    for ([_]RevealClock{ .frame, .short, .random }) |clock| {
        const seeds: u64 = if (clock == .random) 20 else 1;
        for (1..seeds + 1) |seed| {
            var prng = std.Random.DefaultPrng.init(seed);
            for ([_]usize{ 6, 12, 24, 48, 64, 100 }) |words| {
                for (1..6) |parts| {
                    if (words == 6 and parts > 1) continue;
                    try expectRevealsInTerms(alloc, &reply, words, parts, clock, prng.random());
                }
            }
        }
    }
}

/// When a test ticks the pacer: once a frame; 15.9 ms after a reveal and
/// 13 ms after any other tick, as a frame timer that fires just short of a
/// frame; or 5 to 60 ms apart. Test helper.
const RevealClock = enum { frame, short, random };

/// Sends `words` of `reply`, five-byte words, in `parts` parts, ticks the
/// pacer by `clock`, and fails on a reveal outside StreamTail.tla's terms,
/// with its numbers: 16 ms frames, a 100 ms window, and a 96 ms cap,
/// counted from the tick that first saw a word. A reveal shows at least the
/// window term and the words that waited the cap, and at most the largest
/// of the window, rate, and cap terms. Test helper.
fn expectRevealsInTerms(alloc: Allocator, reply: []const u8, words: usize, parts: usize, clock: RevealClock, random: std.Random) !void {
    const ms = std.time.ns_per_ms;
    const frame_ns: i128 = 16 * ms;
    const window_ns: i128 = 100 * ms;
    const cap_ns: i128 = 96 * ms;
    var part_at: [5]i128 = undefined;
    for (part_at[0..parts], 0..) |*at, index| at.* = if (parts == 1)
        0
    else if (clock == .random)
        @as(i128, random.intRangeAtMost(u8, 0, 150)) * ms
    else
        @as(i128, @intCast(index)) * 25 * ms;
    sort_utils.sort(i128, part_at[0..parts], {}, std.sort.asc(i128));

    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    var seen_ns: [100]i128 = undefined;
    var sent: usize = 0;
    var next_part: usize = 0;
    var shown: usize = 0;
    var now_ns: i128 = 0;
    var last_tick_ns: ?i128 = null;
    var last_reveal_ns: ?i128 = null;
    while (shown < words) {
        try std.testing.expect(now_ns < 10 * std.time.ns_per_s);
        while (next_part < parts and part_at[next_part] <= now_ns) : (next_part += 1) {
            const end = if (next_part + 1 == parts) words else (next_part + 1) * (words / parts);
            try pacer.enqueue(alloc, reply[sent * 5 .. end * 5]);
            for (seen_ns[sent..end]) |*at| at.* = now_ns;
            sent = end;
        }

        const backlog = sent - shown;
        const elapsed_ns = std.math.clamp(if (last_tick_ns) |at| now_ns - at else frame_ns, frame_ns, std.time.ns_per_s);
        var recent: usize = 0;
        var waited: usize = 0;
        for (seen_ns[0..sent], 0..) |at, index| {
            if (at < now_ns and at > now_ns - window_ns) recent += 1;
            if (index >= shown and now_ns - at >= cap_ns) waited += 1;
        }
        const window_term: usize = @intCast(@min(@as(i128, @intCast(backlog)), @divCeil(@as(i128, @intCast(backlog)) * elapsed_ns, window_ns)));
        const ns_per_s: f64 = @floatFromInt(std.time.ns_per_s);
        const rate_per_s = @as(f64, @floatFromInt(recent)) / (@as(f64, @floatFromInt(window_ns)) / ns_per_s);
        const rate_term: usize = @intFromFloat(@min(@as(f64, @floatFromInt(backlog)), @ceil(rate_per_s * (@as(f64, @floatFromInt(elapsed_ns)) / ns_per_s))));
        const cap_term = @min(backlog, waited);
        const may_reveal = if (last_reveal_ns) |at| now_ns - at >= frame_ns else true;

        try pacer.tick(alloc, now_ns, cap.callbacks());
        const k = std.mem.count(u8, cap.emitted.items, "w") - shown;
        errdefer std.debug.print(
            "{t} {d} words in {d} parts, tick at {d} us: showed {d} of {d}; window {d}, rate {d}, cap {d}\n",
            .{ clock, words, parts, @divFloor(now_ns, std.time.ns_per_us), k, backlog, window_term, rate_term, cap_term },
        );
        if (backlog == 0 or !may_reveal) {
            try std.testing.expectEqual(@as(usize, 0), k);
        } else {
            try std.testing.expect(k >= @max(window_term, cap_term));
            try std.testing.expect(k <= @max(@max(window_term, rate_term), cap_term));
        }

        shown += k;
        if (k > 0) last_reveal_ns = now_ns;
        last_tick_ns = now_ns;
        now_ns += switch (clock) {
            .frame => frame_ns,
            .short => if (k > 0) 15_900 * std.time.ns_per_us else 13 * ms,
            .random => @as(i128, random.intRangeAtMost(u32, 5_000, 60_000)) * std.time.ns_per_us,
        };
    }
}

fn appendReplyLines(alloc: Allocator, pacer: *AssistantPacer, out: *std.ArrayList(u8), count: usize) !void {
    for (0..count) |i| {
        var line_buf: [32]u8 = undefined;
        const line = try std.mem.print(&line_buf, "item {d} of the reply\n", .{i + 1});
        try pacer.enqueue(alloc, line);
        try out.appendSlice(alloc, line);
    }
}

test "a backlog with more lines than the screen shows is revealed in one tick" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try appendReplyLines(alloc, &pacer, &expected, 50);

    var cb = cap.callbacks();
    cb.screen_rows = 40;
    cb.screen_cols = 80;
    try pacer.tick(alloc, 0, cb);
    try std.testing.expectEqualStrings(expected.items, cap.emitted.items);
    try std.testing.expect(!pacer.hasPendingText());
}

test "a chunk whose text holds more lines than the screen shows is due in one tick" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try appendReplyLines(alloc, &pacer, &expected, 50);
    try pacer.setTailAt(alloc, 1, 0, .{ .words = AssistantPacer.countPendingWords(expected.items) });

    var cb = cap.callbacks();
    cb.screen_rows = 40;
    cb.screen_cols = 80;
    try pacer.tick(alloc, reveal_frame_ns, cb);
    try std.testing.expectEqualStrings(expected.items, cap.emitted.items);
    try std.testing.expect(!pacer.hasTail());
    try std.testing.expectEqual(@as(usize, 1), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
}

test "a paragraph that wraps past the screen's rows is revealed in one tick" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    // 500 words of 6 cells wrap to 38 rows of 80 columns, with no line break.
    for (0..500) |_| try expected.appendSlice(alloc, "words ");
    try expected.appendSlice(alloc, "end\n");
    try pacer.enqueue(alloc, expected.items);

    var cb = cap.callbacks();
    cb.screen_rows = 30;
    cb.screen_cols = 80;
    try pacer.tick(alloc, 0, cb);
    try std.testing.expectEqualStrings(expected.items, cap.emitted.items);
    try std.testing.expect(!pacer.hasPendingText());
}

test "a backlog that fits on the screen keeps its word-by-word reveal" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(alloc);
    try appendReplyLines(alloc, &pacer, &lines, 10);

    var cb = cap.callbacks();
    cb.screen_rows = 40;
    cb.screen_cols = 80;
    try pacer.tick(alloc, 0, cb);
    try std.testing.expect(cap.emitted.items.len > 0);
    try std.testing.expect(pacer.hasPendingText());
}

const StepJumpCapture = struct {
    reveals: usize = 0,
    last_tail_id: u64 = 0,
    max_jump: u64 = 0,

    fn emit(_: *anyopaque, _: []const u8) anyerror!void {}

    fn finish(_: *anyopaque, _: DeferredPresentation) anyerror!FinishResult {
        return .committed;
    }

    fn tailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *StepJumpCapture = @ptrCast(@alignCast(ctx));
        const jump = tail_id - self.last_tail_id;
        if (jump > self.max_jump) self.max_jump = jump;
        self.last_tail_id = tail_id;
        self.reveals += 1;
    }

    fn callbacks(self: *StepJumpCapture) TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = StepJumpCapture.emit,
            .finish_ctx = self,
            .finish_fn = StepJumpCapture.finish,
            .tail_due_fn = StepJumpCapture.tailDue,
        };
    }
};

test "after 300ms idle gap, burst of 44 steps caps first reveal at 8 when rate has decayed" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = StepJumpCapture{};

    var next_id: u64 = 1;
    try pacer.setTail(alloc, next_id);
    next_id += 1;
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqual(@as(u64, 1), cap.last_tail_id);

    // Seed an active rate (> 30/s) so the 300ms idle gap exercises window expiry.
    var t_ms: i128 = 16;
    while (t_ms <= 64) : (t_ms += 16) {
        for (0..2) |_| {
            try pacer.setTail(alloc, next_id);
            next_id += 1;
        }
        try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
    }
    try std.testing.expect(pacer.currentWindowRate(t_ms * std.time.ns_per_ms) > 30.0);

    // 300ms of idle 8ms ticks expire all samples from the 100ms window.
    const idle_end_ms = t_ms + 300;
    while (t_ms <= idle_end_ms) : (t_ms += 8) {
        try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
    }
    try std.testing.expect(pacer.currentWindowRate((idle_end_ms + 8) * std.time.ns_per_ms) < 30.0);

    cap.max_jump = 0;
    const prev_reveals = cap.reveals;
    const base_id = cap.last_tail_id;
    for (0..44) |_| {
        try pacer.setTail(alloc, next_id);
        next_id += 1;
    }
    try pacer.tick(alloc, (idle_end_ms + 8) * std.time.ns_per_ms, cap.callbacks());
    const first_jump = cap.last_tail_id - base_id;
    try std.testing.expect(first_jump >= 1 and first_jump <= 8);
    try std.testing.expect(pacer.tail_slots.items.len > 0);

    var drain_ms = idle_end_ms + 8;
    while (pacer.tail_slots.items.len > 0) {
        drain_ms += 16;
        try pacer.tick(alloc, drain_ms * std.time.ns_per_ms, cap.callbacks());
    }
    try std.testing.expectEqual(next_id - 1, cap.last_tail_id);
    try std.testing.expect(cap.reveals - prev_reveals > 1);
}

test "steady 85 steps/s keeps backlog bounded across 8ms, 16ms, and 32ms ticks" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        tick_ms: i128,
        total_ticks: usize,
        settle_after: usize,
        max_backlog: usize,
    }{
        .{ .tick_ms = 8, .total_ticks = 120, .settle_after = 25, .max_backlog = 2 },
        .{ .tick_ms = 16, .total_ticks = 80, .settle_after = 10, .max_backlog = 2 },
        .{ .tick_ms = 32, .total_ticks = 100, .settle_after = 10, .max_backlog = 4 },
    };
    for (cases) |case| {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = StepJumpCapture{};

        var next_id: u64 = 1;
        var accum: f64 = 0.0;
        const per_tick: f64 = 85.0 * (@as(f64, @floatFromInt(case.tick_ms)) / 1000.0);
        for (0..case.total_ticks) |idx| {
            accum += per_tick;
            const arrived: usize = @intFromFloat(@floor(accum));
            accum -= @floatFromInt(arrived);
            for (0..arrived) |_| {
                try pacer.setTail(alloc, next_id);
                next_id += 1;
            }
            try pacer.tick(alloc, @as(i128, @intCast(idx)) * case.tick_ms * std.time.ns_per_ms, cap.callbacks());
            if (idx >= case.settle_after) {
                try std.testing.expect(pacer.tail_slots.items.len <= case.max_backlog);
            }
        }
    }
}

test "steady 700 steps/s from nothing with 32ms ticks keeps backlog <= 60 and finishes within 130ms" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = StepJumpCapture{};

    var next_id: u64 = 1;
    var accum: f64 = 0.0;
    var t_ms: i128 = 0;
    for (0..20) |idx| {
        t_ms = @as(i128, @intCast(idx)) * 32;
        accum += 700.0 * 0.032;
        const arrived: usize = @intFromFloat(@floor(accum));
        accum -= @floatFromInt(arrived);
        for (0..arrived) |_| {
            try pacer.setTail(alloc, next_id);
            next_id += 1;
        }
        try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
        try std.testing.expect(pacer.tail_slots.items.len <= 60);
    }

    const last_arrival_ms = t_ms;
    const turn = try makeAssistantTurn(alloc);
    defer types.freeHistoryTurn(alloc, turn);
    if (pacer.tail_slots.items.len > 0) {
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));
    }
    while (pacer.tail_slots.items.len > 0) {
        t_ms += 32;
        try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
    }
    try std.testing.expect(t_ms - last_arrival_ms <= 130);
    try std.testing.expectEqual(next_id - 1, cap.last_tail_id);
}

test "finish deferred with backlog 100 and 32ms ticks reveals all within 130ms" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |after_quiet| {
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = StepJumpCapture{};

        var t_ms: i128 = 0;
        if (after_quiet) {
            while (t_ms <= 1000) : (t_ms += 32) {
                try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
            }
            try std.testing.expectApproxEqAbs(@as(f64, 0.0), pacer.currentWindowRate(t_ms * std.time.ns_per_ms), 0.001);
        }

        for (1..101) |id| {
            try pacer.setTail(alloc, id);
        }
        const turn = try makeAssistantTurn(alloc);
        defer types.freeHistoryTurn(alloc, turn);
        try std.testing.expect(pacer.deferFinish(DeferredPresentation.fromFinishedPrompt(.{ .turn = turn })));

        const start_ms = t_ms;
        while (pacer.hasPending()) {
            try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
            if (!pacer.hasPending()) break;
            t_ms += 32;
        }
        try std.testing.expect(t_ms - start_ms <= 130);
        try std.testing.expectEqual(@as(u64, 100), cap.last_tail_id);
    }
}

test "Gemini-like bursts (24 steps every 110ms, 8ms ticks) release <= 8 steps per reveal" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = StepJumpCapture{};

    var next_id: u64 = 1;
    var next_burst_ms: i128 = 0;
    var t_ms: i128 = 0;
    while (t_ms <= 2000) : (t_ms += 8) {
        while (next_burst_ms <= t_ms) : (next_burst_ms += 110) {
            for (0..24) |_| {
                try pacer.setTail(alloc, next_id);
                next_id += 1;
            }
        }
        try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
    }
    try std.testing.expect(cap.reveals > 0);
    try std.testing.expect(cap.max_jump <= 8);
}

test "a 32ms tick interval releases twice the burst term of a 16ms tick at the same backlog and rate 0" {
    const alloc = std.testing.allocator;

    var pacer_16 = AssistantPacer{};
    defer pacer_16.deinit(alloc);
    var cap_16 = StepJumpCapture{};

    var pacer_32 = AssistantPacer{};
    defer pacer_32.deinit(alloc);
    var cap_32 = StepJumpCapture{};

    try pacer_16.setTail(alloc, 1);
    try pacer_32.setTail(alloc, 1);
    try pacer_16.tick(alloc, 0, cap_16.callbacks());
    try pacer_32.tick(alloc, 0, cap_32.callbacks());

    var next_id: u64 = 2;
    for (0..50) |_| {
        try pacer_16.setTail(alloc, next_id);
        try pacer_32.setTail(alloc, next_id);
        next_id += 1;
    }

    try pacer_16.tick(alloc, 16 * std.time.ns_per_ms, cap_16.callbacks());
    try pacer_32.tick(alloc, 32 * std.time.ns_per_ms, cap_32.callbacks());

    try std.testing.expectEqual(@as(u64, 8), cap_16.last_tail_id - 1);
    try std.testing.expectEqual(@as(u64, 16), cap_32.last_tail_id - 1);
    try std.testing.expectEqual((cap_16.last_tail_id - 1) * 2, cap_32.last_tail_id - 1);
}

test "1s ticks with a 65-step backlog drain within 2 ticks" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = StepJumpCapture{};

    for (1..66) |id| {
        try pacer.setTail(alloc, id);
    }

    // Tick 1 uses default 1-frame elapsed (last_tick_ns is null); tick 2 sees 1s elapsed and drains the rest.
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expect(pacer.hasPending());

    try pacer.tick(alloc, 1 * std.time.ns_per_s, cap.callbacks());
    try std.testing.expect(!pacer.hasPending());
    try std.testing.expectEqual(@as(u64, 65), cap.last_tail_id);
}

test "a 24-step burst with 16ms frame gate reveals every slot within the 100 ms window plus one frame" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = StepJumpCapture{};

    for (1..25) |id| {
        try pacer.setTail(alloc, id);
    }

    var t_ms: i128 = 0;
    while (pacer.hasPending()) : (t_ms += 10) {
        try std.testing.expect(t_ms <= 500);
        try pacer.tick(alloc, t_ms * std.time.ns_per_ms, cap.callbacks());
    }
    try std.testing.expectEqual(@as(u64, 24), cap.last_tail_id);
    // The final reveal, at `t_ms - 10`, comes within the spec's 100 ms window
    // and one 16 ms frame, not the constants, so a longer window fails here
    // (FXC-4020).
    try std.testing.expect(t_ms - 10 <= 116);
}

test "multi-byte UTF-8 sequence straddling a tail slot released_target drains cleanly without splitting" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // First two bytes of "中" (\xe4\xb8\xad) sit before the tail; final byte arrives after.
    try pacer.enqueue(alloc, "ab\xe4\xb8");
    try pacer.setTail(alloc, 1);
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("ab", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);

    try pacer.enqueue(alloc, "\xadxyz");
    try pacer.setTail(alloc, 2);
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    try std.testing.expect(!pacer.hasPending());
    try std.testing.expectEqualStrings("ab\xe4\xb8\xadxyz", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 2), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
    try std.testing.expectEqual(@as(u64, 2), cap.tail_ids[1]);
    try expectNoSplitEscapeInEmits(&cap);
}

test "ANSI SGR sequence straddling a tail slot released_target drains cleanly without splitting" {
    const alloc = std.testing.allocator;
    var pacer = AssistantPacer{};
    defer pacer.deinit(alloc);
    var cap = TestCapture{};
    defer cap.deinit();

    // Prefix of "\x1b[0m" sits before the tail; terminator arrives after.
    try pacer.enqueue(alloc, "ab\x1b[0");
    try pacer.setTail(alloc, 1);
    try pacer.tick(alloc, 0, cap.callbacks());
    try std.testing.expectEqualStrings("ab", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 0), cap.tail_count);

    try pacer.enqueue(alloc, "mhi");
    try pacer.setTail(alloc, 2);
    _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());

    try std.testing.expect(!pacer.hasPending());
    try std.testing.expectEqualStrings("ab\x1b[0mhi", cap.emitted.items);
    try std.testing.expectEqual(@as(usize, 2), cap.tail_count);
    try std.testing.expectEqual(@as(u64, 1), cap.tail_ids[0]);
    try std.testing.expectEqual(@as(u64, 2), cap.tail_ids[1]);
    try expectNoSplitEscapeInEmits(&cap);
}

/// The longest foreground and background opens the SGR tracker restores, of
/// `shared_theme.max_restorable_open_bytes` each, and a foreground one byte
/// longer.
const sgr_longest_foreground = "38;2;00255;0255;00255";
const sgr_longest_background = "48;2;00255;0255;00255";
const sgr_oversized_foreground = "38;2;00255;0255;000255";

/// Custom themes for the SGR tracker's flip tests. Each gives inline code,
/// the link, and the heading foregrounds of their own, which the tracker
/// needs to tell the slots apart. A's heading escape is
/// `shared_theme.max_slot_escape_bytes` long. Like a theme file's slots,
/// theirs set only a foreground, a background, bold, and italic, which a
/// slot's close ends (`theme_retint.fullest_open`).
const sgr_flip_theme_a: shared_theme.Theme = theme: {
    var theme = shared_theme.fx_dark;
    theme.inline_code_open = "\x1b[38;2;255;255;255;48;2;51;68;85m";
    theme.link_style = "\x1b[3;38;5;75;48;5;236m";
    theme.heading_open = "\x1b[1;3;38;2;254;254;254;48;2;255;0255;0255m";
    break :theme theme;
};
const sgr_flip_theme_b: shared_theme.Theme = theme: {
    var theme = shared_theme.fx_light;
    theme.inline_code_open = "\x1b[38;2;0;0;0;48;2;204;221;238m";
    theme.link_style = "\x1b[1;38;5;25;48;5;254m";
    theme.heading_open = "\x1b[1;3;38;2;1;2;3;48;2;4;5;6m";
    break :theme theme;
};
const sgr_flip_theme_c: shared_theme.Theme = theme: {
    var theme = shared_theme.fx_dark;
    theme.inline_code_open = "\x1b[3;38;5;100;48;5;200m";
    theme.link_style = "\x1b[38;2;7;8;9m";
    theme.heading_open = "\x1b[1;38;5;160m";
    break :theme theme;
};
/// Only a flip's target: its link sets no color, and its heading's
/// foreground is too long to restore.
const sgr_flip_theme_d: shared_theme.Theme = theme: {
    var theme = shared_theme.fx_light;
    theme.link_style = "\x1b[1m";
    theme.heading_open = "\x1b[1;" ++ sgr_oversized_foreground ++ "m";
    break :theme theme;
};

/// The most bytes of text the SGR tracker's fuzz target reads.
const max_sgr_fuzz_bytes = 512;

/// Twenty closed spans, whose 280 SGR bytes pass the restore log's bound.
const sgr_fuzz_closed_spans = @import("../../core/shared/text_utils.zig").repeat("\x1b[38;5;1mw\x1b[39m ", 20);

/// A line that opens theme b's inline code, sixteen short spans over it,
/// which push it off the retint's stack, and enough foreground SGRs to pass
/// the restore log's bound, then closes the short spans and the slot with
/// its own close.
const sgr_fuzz_dropped_slot = sgr_flip_theme_b.inline_code_open ++
    @import("../../core/shared/text_utils.zig").repeat("\x1b[31m\x1b[32m", 8) ++
    @import("../../core/shared/text_utils.zig").repeat("\x1b[32m", 30) ++
    @import("../../core/shared/text_utils.zig").repeat("\x1b[39m", 16) ++ "\x1b[39m\x1b[49m\n";

/// The theme flips the SGR tracker's fuzz target makes after it reads its
/// text under `from`.
const sgr_fuzz_flips = [_]struct { from: shared_theme.Theme, to: shared_theme.Theme }{
    .{ .from = shared_theme.fx_dark, .to = shared_theme.fx_light },
    .{ .from = shared_theme.fx_light, .to = shared_theme.fx_dark },
    .{ .from = sgr_flip_theme_a, .to = sgr_flip_theme_b },
    .{ .from = sgr_flip_theme_b, .to = sgr_flip_theme_c },
    .{ .from = sgr_flip_theme_c, .to = sgr_flip_theme_a },
    .{ .from = sgr_flip_theme_a, .to = sgr_flip_theme_d },
};

test "a theme switch restores bold on the next line after a link closes its underline and colors separately" {
    const alloc = std.testing.allocator;
    const link = "\x1b[4;38;5;75;48;5;236m";
    var before = sgr_flip_theme_a;
    before.link_style = link;
    var after = sgr_flip_theme_b;
    after.link_style = "\x1b[1;4;38;5;25;48;5;254m";
    const emitted = try emittedAfterLiveFlip(alloc, before, after, link ++ "link\x1b[24m\x1b[39;49m\n");
    defer alloc.free(emitted);
    try std.testing.expect((try cellStyleOf(alloc, emitted, 'B')).eql(.{ .flags = .{ .bold = true } }));
}

test "the SGR tracker's opens restore what it read from fuzzed text and fit their buffer, also after a theme flip" {
    try std.testing.fuzz({}, fuzzSgrState, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "plain text",
            "\x1b[1;2;3;4;5;7;8;9;" ++ sgr_longest_foreground ++ ";" ++ sgr_longest_background ++ "mx",
            "\x1b[" ++ sgr_oversized_foreground ++ "mx\x1b[31my",
            "\x1b[38;5;255mcode\x1b[39m \x1b[38;5;75mlink\x1b[39m",
            "\x1b[38;5;235mcode\x1b[39m \x1b[38;5;25mlink\x1b[39m",
            sgr_flip_theme_a.inline_code_open ++ "code " ++ sgr_flip_theme_a.link_style ++ "link\x1b[24m " ++ sgr_flip_theme_a.heading_open ++ "head\x1b[22m",
            sgr_flip_theme_b.inline_code_open ++ "code " ++ sgr_flip_theme_b.link_style ++ "link " ++ sgr_flip_theme_b.heading_open ++ "head\x1b[39;49m",
            sgr_flip_theme_c.inline_code_open ++ "code\x1b[23m " ++ sgr_flip_theme_c.link_style ++ "link " ++ sgr_flip_theme_c.heading_open,
            "\x1b[1;3;38;2;255;255;255;48;2;0255;0255;0255mlong",
            "\x1b[38:2::1:2:3;48:5:236mx\x1b[4:3my\x1b[4:0m\x1b[58:5:1mz",
            "\x1b[38:5m\x1b[38:2:1:2m\x1b[1:0m\x1b[38:2:1:2:3:4:5:6:7m",
            "\x1b[1;38;5:1;0m\x1b[38;2;1:2;0;0m\x1b[38;5;1;0m",
            "\x1b[1;38;05;0mx\x1b[38;0m\x1b[3;38;2;0;3m\x1b[1m\x1b[:1m\x1b[0:1m\x1b[4:0m\x1b[48;02;0;0;0my",
            "\x1b[00m\x1b[;1m\x1b[>4;1m\x1b[1_2m\x1b[38;5m\x1b[38;2;1;2m",
            "\x1b[2J\x1b[31m\x1b]8;;https://x.example\x1b\\\x1b[44mx\x1b]8;;\x1b\\\x1b[49m",
            "\x1b[7;31mx\x1b[5;8m\x1b[27;25;28m\x1b[22;39;49m",
            "\x1b[1;31",
            // Twenty closed spans collapse the log, then a slot opens.
            sgr_fuzz_closed_spans ++ sgr_flip_theme_c.heading_open ++ "head",
            sgr_fuzz_closed_spans ++ sgr_flip_theme_a.link_style ++ "link",
            // A line end between the open and its close, on a collapsed
            // log, ends the span for the retint.
            sgr_fuzz_closed_spans ++ sgr_flip_theme_a.link_style ++ "\n\x1b[39m\x1b[49m",
            // The same on a log that did not collapse (FXC-3844).
            sgr_flip_theme_a.link_style ++ "\n\x1b[39m\x1b[49m",
            // A slot that a combined close ends, before a line end: the
            // retint keeps the new open's italic past it, so the log stays,
            // also when it collapsed before (FXC-4409).
            sgr_flip_theme_b.inline_code_open ++ "\x1b[39;49m\n",
            sgr_fuzz_closed_spans ++ sgr_flip_theme_b.inline_code_open ++ "\x1b[39;49m\n",
            // The same, then a line with no SGR: the italic stays on past
            // it, so the log keeps the line before.
            sgr_flip_theme_b.inline_code_open ++ "\x1b[39;49m\nnext\n",
            // The same slot, then a collapse, whose passes keep the italic
            // that its restore drops: the collapsed log stays at the line
            // end.
            sgr_flip_theme_b.inline_code_open ++ "\x1b[39;49m" ++ sgr_fuzz_closed_spans ++ "\n",
            // Spans that their own closes end, past the log's bound: the
            // collapse keeps what a flip leaves, so the line end still
            // forgets the log.
            @import("../../core/shared/text_utils.zig").repeat(sgr_flip_theme_b.inline_code_open ++ "c\x1b[39m\x1b[49m ", 10) ++ "\nnext\n",
            // A slot that sixteen opens push off the retint's stack, a
            // collapse, then the slot's own close: the collapsed log closes
            // each span it holds, but the text's line leaves the new open's
            // italic on, so the collapsed log stays (FXC-4409).
            sgr_fuzz_dropped_slot,
            // An italic around a heading that its own close ends: the close
            // of a new heading with no italic leaves the italic on, so the
            // log stays (FXC-4409).
            "\x1b[3m" ++ sgr_flip_theme_b.heading_open ++ "h\x1b[39m\x1b[49m\x1b[22m\x1b[23m\n",
            // A foreground and a background, then bold on and off past the
            // log's bound: the collapsed log holds each color as an escape
            // of its own, and the restore writes both (FXC-3844).
            "\x1b[38;5;1m\x1b[48;5;2m" ++ @import("../../core/shared/text_utils.zig").repeat("\x1b[1m\x1b[22m", 40) ++ "x",
        }) ++ @import("fuzz_corpus").sgr_state.*),
    });
}

test "every saved input of the sgr_state fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").sgr_state, max_sgr_fuzz_bytes);
}

/// Reads fuzzed text as the pacer reads the text it emitted, under each
/// flip's `from` theme, and checks that the opens restore what the tracker
/// holds; then flips to the `to` theme and checks that the opens still fit,
/// and that the restore draws what the transcript's retint of the text
/// draws.
fn fuzzSgrState(_: void, smith: *std.testing.Smith) !void {
    var input: [max_sgr_fuzz_bytes]u8 = undefined;
    const text = input[0..smith.slice(&input)];
    errdefer std.debug.print("text: \"{f}\"\n", .{@import("fuzz_seed").preview(text)});
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    for (sgr_fuzz_flips) |flip| {
        shared_theme.activate(flip.from);
        var reader: AssistantPacer = .{};
        defer reader.deinit(std.testing.allocator);
        reader.updateSgrFromEmitted(text);
        try expectOpensRestoreSgrState(reader.sgr);
        try expectStateReadsLog(&reader);
        // The log before the flip, line ends kept, as the retint reads it:
        // a line end ends every span for the retint's close pairing.
        var before: [RestoreLog.max_bytes]u8 = undefined;
        const log_before = before[0..reader.restore_log.len];
        @memcpy(log_before, reader.restore_log.bytes[0..reader.restore_log.len]);
        const collapsed = reader.restore_log.collapsed;
        shared_theme.activate(flip.to);
        try reader.retintForTheme(std.testing.allocator, flip.from, flip.to);
        var opens: [SgrState.max_opens_bytes]u8 = undefined;
        _ = try expectWholeOpensWithin(reader.sgr, &opens);
        try expectRestoreDrawsRetint(&reader, if (collapsed) log_before else text, flip.from, flip.to);
    }
}

// From #6135's deep review (FXC-4409): the restore log dropped every line
// that ended with no style on, but a line that ends a slot's span with
// another close than the slot's own, or that opens more spans than the
// retint's stack holds, ends with the new open's style on after a live
// flip, which the restore then did not draw.
test "a live flip restores the style a line left on under the new theme, though it ended with none" {
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    // Sixteen short opens after the slot's push it off the retint's stack,
    // and the line still fits the log's bound.
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(std.testing.allocator);
    try nested.appendSlice(std.testing.allocator, sgr_flip_theme_b.inline_code_open);
    for (0..16) |index| try nested.appendSlice(std.testing.allocator, if (index % 2 == 0) "\x1b[31m" else "\x1b[32m");
    for (0..16) |_| try nested.appendSlice(std.testing.allocator, "\x1b[39m");
    try nested.appendSlice(std.testing.allocator, "\x1b[39m\x1b[49m\n");
    for ([_][]const u8{
        sgr_flip_theme_b.inline_code_open ++ "code\x1b[39;49m\n",
        sgr_flip_theme_b.inline_code_open ++ "code\x1b[49m\x1b[39m\n",
        // The style stays on past the lines after it too.
        sgr_flip_theme_b.inline_code_open ++ "code\x1b[39;49m\nnext line\n\n",
        nested.items,
    }) |text| {
        errdefer std.debug.print("text: \"{f}\"\n", .{std.zig.fmtString(text)});
        shared_theme.activate(sgr_flip_theme_b);
        var reader: AssistantPacer = .{};
        defer reader.deinit(std.testing.allocator);
        reader.updateSgrFromEmitted(text);
        try std.testing.expect(!reader.sgr.isActive());
        try std.testing.expect(!reader.restore_log.collapsed);
        shared_theme.activate(sgr_flip_theme_c);
        try reader.retintForTheme(std.testing.allocator, sgr_flip_theme_b, sgr_flip_theme_c);
        try expectRestoreDrawsRetint(&reader, text, sgr_flip_theme_b, sgr_flip_theme_c);
    }
}

// MarkdownProcessor ends each span a flip rewrites with the span's own
// close, or draws the open again and ends that, as a heading after a link,
// so its lines still forget the lines before them (FXC-4335), also after a
// line with more SGRs than the log holds. One close can end two of fx's
// own spans, as `ESC[22m` ends a heading's bold and dim, which leaves
// nothing for a flip to change (FXC-4409).
test "a markdown line that ends with no style on forgets the lines before it under each theme" {
    const alloc = std.testing.allocator;
    const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    const reply = "# Heading with `code` and [link](https://example.com) end\n\n" ++
        "#### [link](https://example.com) only\n\n" ++
        "Text with **bold**, *italic*, `code`, ~~strike~~, and [link](https://example.com).\n\n" ++
        // More SGR bytes than the log holds, so it collapses on this line.
        "Spans `a` `b` `c` `d` `e` `f` `g` `h` `i` `j` `k` `l` `m` `n` `o` `p` [q](https://example.com) **r**.\n\n" ++
        "> quote with `code` and **bold**\n> - item in a quote\n\n" ++
        "- item `x`\n  - nested **b**\n    1. ordered *i*\n- [ ] task\n- [x] done task\n\n" ++
        "| a | b |\n|---|---|\n| `x` | [l](https://example.com) |\n";
    for ([_]shared_theme.Theme{ shared_theme.fx_dark, shared_theme.fx_light, sgr_flip_theme_a, sgr_flip_theme_b, sgr_flip_theme_c }) |theme| {
        errdefer std.debug.print("theme: {s}\n", .{theme.name});
        shared_theme.activate(theme);
        var processor: assistant_presentation.MarkdownProcessor = .{};
        defer processor.deinit(alloc);
        var formatted: std.ArrayList(u8) = .empty;
        defer formatted.deinit(alloc);
        try processor.push(alloc, reply, &formatted);
        try processor.flush(alloc, &formatted);
        var reader: AssistantPacer = .{};
        defer reader.deinit(alloc);
        var styled_lines: usize = 0;
        var collapsed_lines: usize = 0;
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, formatted.items, start, '\n')) |line_end| {
            const line = formatted.items[start..line_end];
            start = line_end + 1;
            errdefer std.debug.print("line: \"{f}\"\n", .{std.zig.fmtString(line)});
            reader.updateSgrFromEmitted(line);
            if (reader.restore_log.collapsed) collapsed_lines += 1;
            reader.updateSgrFromEmitted("\n");
            try std.testing.expect(!reader.sgr.isActive());
            try std.testing.expectEqual(@as(usize, 0), reader.restore_log.len);
            if (std.mem.findScalar(u8, line, 0x1b) != null) styled_lines += 1;
        }
        try std.testing.expect(styled_lines >= 12);
        try std.testing.expect(collapsed_lines >= 1);
    }
}

// The restore log's line end reads each flip's new opens as setting at
// most what `theme_retint.fullest_open` sets, all of which a slot's close
// ends, as a theme file's slots do (FXC-4409).
test "each slot of the builtin and flip test themes is one that its own close ends" {
    const alloc = std.testing.allocator;
    const fullest = theme_retint.fullest_open ++ comptime shared_theme.closingFor(theme_retint.fullest_open);
    try std.testing.expect(!stateAfter(fullest).isActive());
    for ([_]shared_theme.Theme{ shared_theme.fx_dark, shared_theme.fx_light, shared_theme.off(false), shared_theme.off(true), sgr_flip_theme_a, sgr_flip_theme_b, sgr_flip_theme_c, sgr_flip_theme_d }) |theme| {
        for (0..shared_theme.style_slot_count) |index| {
            const open = shared_theme.styleSlot(theme, index);
            // The off theme's approval button reverses, and only the
            // approval buttons draw that slot, never a reply.
            if (theme.palette_only and std.mem.eql(u8, open, theme.approval_button_inactive_style)) continue;
            const closed = try std.mem.concat(alloc, u8, &.{ open, shared_theme.closingFor(open) });
            defer alloc.free(closed);
            errdefer std.debug.print("theme {s} slot {d}: \"{f}\"\n", .{ theme.name, index, std.zig.fmtString(open) });
            try std.testing.expect(!stateAfter(closed).isActive());
        }
    }
}

/// Fails unless the tracked state of `reader` is the state its log leaves,
/// also when the log collapsed, so the state's gate on the restore
/// (`emitLen`) and a later collapse agree with the log.
fn expectStateReadsLog(reader: *const AssistantPacer) !void {
    var want: [SgrState.max_opens_bytes]u8 = undefined;
    var got: [SgrState.max_opens_bytes]u8 = undefined;
    const from_log = stateAfter(reader.restore_log.bytes[0..reader.restore_log.len]);
    try @import("fuzz_seed").expectEqualEscaped(want[0..from_log.writeOpens(&want)], got[0..reader.sgr.writeOpens(&got)]);
    try std.testing.expectEqual(from_log.isActive(), reader.sgr.isActive());
}

/// Fails unless the restore `reader` writes after a flip from `from` to `to`
/// is whole SGRs within its buffer and, unless its tracked state is inactive
/// and the pacer writes no restore, leaves the state that
/// `theme_retint.rewrite` of `text` leaves, both read under the active theme
/// (`tests/tla/assistant_stream/RestoreReplay.tla` `RestoreMatchesRetint`).
/// `text` is the shown text, which the transcript retints, so a log that
/// lost part of it fails here. For a log that collapsed before the flip,
/// whose restore stands for the text before it, `text` is the log before
/// the flip, line ends kept, as `retintForTheme` reads it.
fn expectRestoreDrawsRetint(reader: *const AssistantPacer, text: []const u8, from: shared_theme.Theme, to: shared_theme.Theme) !void {
    const alloc = std.testing.allocator;
    var buf: [RestoreLog.max_bytes]u8 = undefined;
    const restore = buf[0..reader.restore_log.writeRestore(&buf)];
    errdefer std.debug.print("restore: \"{f}\"\n", .{@import("fuzz_seed").preview(restore)});
    var start: usize = 0;
    while (start < restore.len) {
        const end = (std.mem.findScalarPos(u8, restore, start, 'm') orelse return error.TestUnexpectedResult) + 1;
        try std.testing.expect(sgrBody(restore[start..end]) != null);
        start = end;
    }
    try expectStateReadsLog(reader);
    var token_buf: [theme_retint.max_tokens]theme_retint.Token = undefined;
    const tokens = theme_retint.tokens(from, to, &token_buf);
    const rewritten = (try theme_retint.rewrite(alloc, text, tokens)) orelse try alloc.dupe(u8, text);
    defer alloc.free(rewritten);
    const replayed = try std.mem.concat(alloc, u8, &.{ "\x1b[0m", if (reader.sgr.isActive()) restore else "" });
    defer alloc.free(replayed);
    var want: [SgrState.max_opens_bytes]u8 = undefined;
    var got: [SgrState.max_opens_bytes]u8 = undefined;
    try @import("fuzz_seed").expectEqualEscaped(want[0..stateAfter(rewritten).writeOpens(&want)], got[0..stateAfter(replayed).writeOpens(&got)]);
}

/// `state`'s opens, written into `buf`. Fails unless they are whole SGR
/// escapes and a larger buffer gets the same bytes, so the size of every
/// reopen buffer leaves no open out.
fn expectWholeOpensWithin(state: SgrState, buf: *[SgrState.max_opens_bytes]u8) ![]const u8 {
    var roomy: [2 * SgrState.max_opens_bytes]u8 = undefined;
    const opens = buf[0..state.writeOpens(buf)];
    try @import("fuzz_seed").expectEqualEscaped(roomy[0..state.writeOpens(&roomy)], opens);
    var start: usize = 0;
    while (start < opens.len) {
        const end = (std.mem.findScalarPos(u8, opens, start, 'm') orelse return error.TestUnexpectedResult) + 1;
        try std.testing.expect(sgrBody(opens[start..end]) != null);
        start = end;
    }
    return opens;
}

/// Fails unless `state`'s opens, read by a new tracker as the pacer reads
/// the text it emitted, give it the same attributes, foreground, and
/// background, or, for a foreground whose color alone is a slot's, that
/// slot with the same opens.
fn expectOpensRestoreSgrState(state: SgrState) !void {
    var buf: [SgrState.max_opens_bytes]u8 = undefined;
    const opens = try expectWholeOpensWithin(state, &buf);
    errdefer std.debug.print("opens: \"{f}\"\n", .{@import("fuzz_seed").preview(opens)});
    var reader: AssistantPacer = .{};
    defer reader.deinit(std.testing.allocator);
    reader.updateSgrFromEmitted(opens);
    const restored = reader.sgr;
    inline for (SgrState.attribute_opens) |attribute| {
        try std.testing.expectEqual(@field(state, attribute[0]), @field(restored, attribute[0]));
    }
    if (state.fg == .other and restored.fg != .other) {
        // A color that came in one escape with more than itself, such as a
        // heading's `ESC[1;38;5;75m` with the link's color, opens again
        // alone, and alone it reads as that slot (`setForeground`). It
        // draws the same, so the restored state writes the same opens.
        var again: [SgrState.max_opens_bytes]u8 = undefined;
        try @import("fuzz_seed").expectEqualEscaped(opens, again[0..restored.writeOpens(&again)]);
    } else {
        try std.testing.expectEqual(state.fg, restored.fg);
        if (state.fg == .other) try @import("fuzz_seed").expectEqualEscaped(state.fg_color.open(), restored.fg_color.open());
    }
    try @import("fuzz_seed").expectEqualEscaped(state.bg.open(), restored.bg.open());
}

test "every attribute with the longest foreground and background writes exactly max_opens_bytes" {
    // From #5182's review: no test reached the worst case that sizes
    // every reopen buffer.
    const foreground_open = "\x1b[" ++ sgr_longest_foreground ++ "m";
    const background_open = "\x1b[" ++ sgr_longest_background ++ "m";
    try std.testing.expectEqual(shared_theme.max_restorable_open_bytes, foreground_open.len);
    try std.testing.expectEqual(shared_theme.max_restorable_open_bytes, background_open.len);
    const want = "\x1b[1m\x1b[2m\x1b[3m\x1b[4m\x1b[5m\x1b[7m\x1b[8m\x1b[9m" ++ foreground_open ++ background_open;
    try std.testing.expectEqual(SgrState.max_opens_bytes, want.len);
    var sgr: SgrState = .{};
    sgr.apply("\x1b[1;2;3;4;5;7;8;9;" ++ sgr_longest_foreground ++ ";" ++ sgr_longest_background ++ "m");
    var opens: [SgrState.max_opens_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(want, opens[0..sgr.writeOpens(&opens)]);
    // One byte short, the background is left out whole, not cut.
    try std.testing.expectEqualStrings(want[0 .. want.len - background_open.len], opens[0..sgr.writeOpens(opens[0 .. opens.len - 1])]);
}

test "a paced block restores every shipped theme slot in either color depth, padded ones whole" {
    // From FXC-3660: a slot that shares its color with earlier slots now
    // takes as many leading zeros as fit, so its escape grows; the restore
    // after a block boundary still draws it, and writes a one-SGR slot with
    // its own bytes, which the transcript's retint maps.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    for (shared_theme.named_themes) |named| {
        for ([_]bool{ false, true }) |light| {
            for ([_]bool{ false, true }) |truecolor| {
                const theme = try shared_theme.parse(arena.allocator(), named.bytes(light), .{ .truecolor = truecolor });
                shared_theme.activate(theme);
                for (0..shared_theme.style_slot_count) |index| {
                    const escape = shared_theme.styleSlot(theme, index);
                    if (escape.len == 0) continue;
                    var buf: [RestoreLog.max_bytes]u8 = undefined;
                    const restore = logRestoreAfter(escape, &buf);
                    errdefer std.debug.print("{s} light={} truecolor={} slot {d}: {f} restores as {f}\n", .{ named.name, light, truecolor, index, std.ascii.hexEscape(escape, .lower), std.ascii.hexEscape(restore, .lower) });
                    try expectRestoreDrawsAsOriginal(alloc, escape, restore);
                    const one_sgr = std.mem.findScalar(u8, escape, 'm').? == escape.len - 1;
                    if (one_sgr) try std.testing.expect(std.mem.find(u8, restore, escape) != null);
                }
            }
        }
    }
}

test "a slot escape of max_slot_escape_bytes, or longer, retints its background on a live flip, as the restore log draws it" {
    // From #5182's review and ship gate. A loaded theme gives no slot an
    // escape longer than `max_slot_escape_bytes`, so the tracker keeps no
    // longer escape to look up in a flip's map, and the 44-byte slot, set by
    // hand, kept its old background. Since #5375's deep review a flip takes
    // the tracked state from the retinted restore log, which maps the whole
    // escape, so both take the new theme's background, as the restore draws.
    const alloc = std.testing.allocator;
    const at_limit = "\x1b[1;3;38;2;255;255;255;48;2;255;0255;0255m";
    const past_limit = "\x1b[1;3;38;2;255;255;255;48;2;0255;0255;0255m";
    try std.testing.expectEqual(shared_theme.max_slot_escape_bytes, at_limit.len);
    try std.testing.expectEqual(shared_theme.max_slot_escape_bytes + 1, past_limit.len);
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    for ([_][]const u8{ at_limit, past_limit }) |slot| {
        errdefer std.debug.print("slot of {d} bytes\n", .{slot.len});
        var before = shared_theme.fx_dark;
        var after = shared_theme.fx_light;
        before.inline_code_open = slot;
        after.inline_code_open = "\x1b[38;5;235;48;5;254m";
        shared_theme.activate(before);
        var pacer: AssistantPacer = .{};
        defer pacer.deinit(alloc);
        pacer.updateSgrFromEmitted(slot);
        try std.testing.expect(pacer.sgr.fg == .inline_code);
        shared_theme.activate(after);
        try pacer.retintForTheme(alloc, before, after);
        try std.testing.expect(pacer.sgr.fg == .inline_code);
        try std.testing.expectEqualStrings("\x1b[48;5;254m", pacer.sgr.bg.open());
        var opens: [SgrState.max_opens_bytes]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, opens[0..pacer.sgr.writeOpens(&opens)], "38;5;235") != null);
    }
}

test "a foreground too long to restore leaves no foreground, read or retinted" {
    // From #4835's review: an open longer than
    // `max_restorable_open_bytes` keeps no foreground, so a row never opens
    // a color its text did not set, or the old color the text replaced.
    const oversized_open = "\x1b[" ++ sgr_oversized_foreground ++ "m";
    try std.testing.expectEqual(shared_theme.max_restorable_open_bytes + 1, oversized_open.len);
    var opens: [SgrState.max_opens_bytes]u8 = undefined;
    var sgr: SgrState = .{};
    sgr.apply(oversized_open);
    try std.testing.expect(sgr.fg == .none);
    try std.testing.expect(!sgr.isActive());
    sgr.apply("\x1b[31m");
    sgr.apply("\x1b[1;" ++ sgr_oversized_foreground ++ "m");
    try std.testing.expect(sgr.fg == .none);
    try std.testing.expectEqualStrings("\x1b[1m", opens[0..sgr.writeOpens(&opens)]);

    // A live flip into a slot whose foreground is too long drops the
    // foreground the same way.
    const alloc = std.testing.allocator;
    const previous = shared_theme.current();
    defer shared_theme.activate(previous);
    var before = shared_theme.fx_dark;
    before.heading_open = "\x1b[1;38;5;200m";
    shared_theme.activate(before);
    var pacer: AssistantPacer = .{};
    defer pacer.deinit(alloc);
    pacer.updateSgrFromEmitted(before.heading_open);
    try std.testing.expect(pacer.sgr.fg == .other);
    shared_theme.activate(sgr_flip_theme_d);
    try pacer.retintForTheme(alloc, before, sgr_flip_theme_d);
    try std.testing.expect(pacer.sgr.fg == .none);
    try std.testing.expectEqualStrings("\x1b[1m", opens[0..pacer.sgr.writeOpens(&opens)]);
}

test "repeated live flips retint a slot's colors to each new theme" {
    // From #5182's review: a flip keeps the new slot's escape, so the
    // next flip finds it in its map. Inline code takes its foreground from
    // the active theme and retints its background; the heading retints both.
    // The restore writes the slot's whole escape or its pieces, so the
    // colors are checked as parameters, not as whole escapes.
    const alloc = std.testing.allocator;
    const Case = struct { first: []const u8, after_b: []const []const u8, after_c: []const []const u8, gone: []const []const u8 };
    for ([_]Case{
        .{
            .first = sgr_flip_theme_a.inline_code_open ++ "A",
            .after_b = &.{ "38;2;0;0;0", "48;2;204;221;238" },
            .after_c = &.{ "38;5;100", "48;5;200" },
            .gone = &.{ "255;255;255", "51;68;85", "38;2;0;0;0", "204;221;238" },
        },
        .{
            .first = sgr_flip_theme_a.heading_open ++ "A",
            .after_b = &.{ "38;2;1;2;3", "48;2;4;5;6" },
            .after_c = &.{"38;5;160"},
            .gone = &.{ "254;254;254", "0255", "1;2;3", "4;5;6", "48;" },
        },
    }) |case| {
        errdefer std.debug.print("first: \"{f}\"\n", .{std.zig.fmtString(case.first)});
        const previous = shared_theme.current();
        defer shared_theme.activate(previous);
        var pacer = AssistantPacer{};
        defer pacer.deinit(alloc);
        var cap = TestCapture{};
        defer cap.deinit();
        shared_theme.activate(sgr_flip_theme_a);
        try pacer.enqueue(alloc, case.first);
        try pacer.tick(alloc, 0, cap.callbacks());
        const before_b = cap.emitted.items.len;
        shared_theme.activate(sgr_flip_theme_b);
        try pacer.retintForTheme(alloc, sgr_flip_theme_a, sgr_flip_theme_b);
        try pacer.enqueue(alloc, "B");
        _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());
        const before_c = cap.emitted.items.len;
        shared_theme.activate(sgr_flip_theme_c);
        try pacer.retintForTheme(alloc, sgr_flip_theme_b, sgr_flip_theme_c);
        try pacer.enqueue(alloc, "C");
        _ = try drainPacerWithFrameTicks(&pacer, alloc, reveal_frame_ns, cap.callbacks());
        const emitted_b = cap.emitted.items[before_b..before_c];
        const emitted_c = cap.emitted.items[before_c..];
        errdefer std.debug.print("after B: \"{f}\"\nafter C: \"{f}\"\n", .{ std.zig.fmtString(emitted_b), std.zig.fmtString(emitted_c) });
        for (case.after_b) |color| try std.testing.expect(std.mem.find(u8, emitted_b, color) != null);
        for (case.after_c) |color| try std.testing.expect(std.mem.find(u8, emitted_c, color) != null);
        for (case.gone) |color| try std.testing.expect(std.mem.find(u8, emitted_c, color) == null);
    }
}
