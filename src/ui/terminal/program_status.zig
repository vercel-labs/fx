//! Program Status Protocol (OSC 7501) reports for the interactive shell.
//!
//! fx tells the terminal whether it is idle, working, waiting on the user,
//! finished, or failed. Terminals that do not implement the protocol ignore
//! the sequence, so reports need no feature detection. Specification:
//! https://www.superlogical.com/rex/docs/build/program-status

const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const compaction_activity = @import("../../core/output/compaction_activity.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");

/// Removes every record on the terminal, not only fx's. fx reports on the
/// root record and on one record for each subagent while it owns the
/// terminal, and writes this when it exits or suspends.
pub const clear_sequence = prefix ++ "state=clear" ++ terminator;

/// Removes every subagent record and leaves the root record: each subagent
/// record's id sits under `subagent/`, and a clear also removes the records
/// beneath its id. An update restart writes it, since the next fx holds no
/// subagent record and could never clear one.
pub const subagent_records_clear_sequence = prefix ++ "state=clear:id=" ++ subagent_id_root ++ terminator;

/// The variable an update restart hands the root record to the next fx in,
/// as the record's state (`Held`).
pub const relaunch_env_name = "FX_RELAUNCH_PROGRAM_STATUS";
const relaunch_entry_prefix = relaunch_env_name ++ "=";

/// `takeRelaunchRecord` sets this once at startup, before any thread starts.
var relaunch_record: ?Held = null;

const prefix = "\x1b]7501;";
const terminator = "\x1b\\";
const app_name = "fx";
/// The protocol's limits: a terminal discards a report that breaks one.
const protocol_max_message_bytes = 2048;
const protocol_max_encoded_message_bytes = 2732;
const protocol_max_report_bytes = 4096;
const max_message_bytes = protocol_max_message_bytes;
const base64 = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
const max_report_bytes = prefix.len +
    "state=blocked:kind=permission:app=".len + app_name.len + ":msg=".len +
    base64.calcSize(max_message_bytes) + terminator.len;
/// Ends text that was cut to fit.
pub const cut_marker = "...";
const protocol_max_title_bytes = 192;
const protocol_max_id_segment_bytes = 32;
const subagent_id_root = "subagent";
const subagent_id_prefix = subagent_id_root ++ "/";
const max_subagent_report_bytes = prefix.len +
    "state=blocked:kind=permission:id=".len + subagent_id_prefix.len + protocol_max_id_segment_bytes +
    ":app=".len + app_name.len + ":title=".len + base64.calcSize(protocol_max_title_bytes) +
    ":msg=".len + base64.calcSize(max_message_bytes) + terminator.len;

comptime {
    std.debug.assert(base64.calcSize(max_message_bytes) <= protocol_max_encoded_message_bytes);
    std.debug.assert(max_report_bytes <= protocol_max_report_bytes);
    std.debug.assert(max_subagent_report_bytes <= protocol_max_report_bytes);
}

const BlockedKind = enum { permission, question };

pub const Activity = union(enum) {
    /// Waiting on the user. `message` borrows untrusted text for this call
    /// and is reduced to one line without control characters before encoding.
    blocked: struct { kind: BlockedKind, message: []const u8 },
    working,
    /// Nothing is running; the last finished turn decides what to report.
    settled,
};

const Settled = enum { idle, done, @"error" };

/// The root record a terminal still holds when an update restart hands it to
/// the next fx: a state fx reports without a message. A record that waits on
/// the person is never handed over, since its message belongs to the prompt
/// on screen.
pub const Held = enum { idle, working, done, @"error" };

/// Owned by the UI thread. Keeps the last report so unchanged activity is
/// not written to the terminal again on every loop iteration.
pub const Reporter = struct {
    settled: Settled = .idle,
    /// Set once a settled report carried `settled`. Work that starts no turn,
    /// such as `/compact`, then settles as idle instead of repeating a result
    /// the user already saw.
    settled_reported: bool = false,
    /// The activity snapshot keeps a settled `/compact` until the footer
    /// dismisses it, so each operation's result is noted once.
    noted_compaction: ?compaction_activity.OperationId = null,
    last: [max_report_bytes]u8 = undefined,
    last_len: usize = 0,
    /// The record the last report left in the terminal, while an update
    /// restart can hand it to the next fx.
    held: ?Held = null,

    /// A new turn must not report an earlier turn's result once it settles.
    pub fn noteTurnStarted(self: *Reporter) void {
        self.settle(.idle);
    }

    pub fn noteTurnFinished(self: *Reporter, outcome: types.TurnPresentationOutcome) void {
        self.settle(switch (outcome) {
            .completed => .done,
            .failed => .@"error",
            // A cancelled or paused turn, usually paused by the user during a
            // recovery, waits for the next instruction. The protocol reports
            // that as idle.
            .interrupted, .paused => .idle,
        });
    }

    /// Records a request failure that ended without a turn outcome.
    pub fn noteFailure(self: *Reporter) void {
        self.settle(.@"error");
    }

    /// Records the result of a manual `/compact`, which runs without a turn.
    /// Compaction inside a turn is part of that turn's outcome.
    pub fn noteCompaction(self: *Reporter, snapshot: compaction_activity.Snapshot) void {
        const operation = snapshot.operation orelse return;
        if (operation.origin != .manual) return;
        const feedback = switch (operation.phase) {
            .terminal => |value| value,
            .preparing, .running, .stopping => return,
        };
        if (self.noted_compaction == operation.id) return;
        self.noted_compaction = operation.id;
        switch (feedback.outcome) {
            .succeeded => self.settle(.done),
            .failed => self.settle(.@"error"),
            .cancelled => self.settle(.idle),
            // Nothing ran, so there is no result to report.
            .no_op, .busy => {},
        }
    }

    /// Sends the next report even when it matches the last one, after the
    /// terminal lost fx's record: fx cleared it while suspended, or a full
    /// reset (RIS) removed it. A result that was already reported comes back
    /// as idle, so a host does not notify again for it.
    pub fn invalidate(self: *Reporter) void {
        self.last_len = 0;
        self.held = null;
        if (self.settled_reported) self.settle(.idle);
    }

    /// The record the terminal holds from fx's last report, for the next fx
    /// that an update restart starts; null when it holds none, or a wait.
    pub fn heldRecord(self: *const Reporter) ?Held {
        return self.held;
    }

    /// Starts from the record that the fx before an update restart left in
    /// the terminal, so a report that matches it is not written again. A
    /// terminal stamps every report with its arrival, and Rex sorts sessions
    /// by that time, so a repeat would show an untouched session as active
    /// (`tests/e2e/tui-program-resume.test.ts` "an idle update restart leaves
    /// the terminal's status record as the last fx left it").
    pub fn continueHeldRecord(self: *Reporter, held: Held) void {
        switch (held) {
            .working => self.settle(.idle),
            .idle => self.settleReported(.idle),
            .done => self.settleReported(.done),
            .@"error" => self.settleReported(.@"error"),
        }
        const activity: Activity = if (held == .working) .working else .settled;
        var buffer: [max_report_bytes]u8 = undefined;
        // A report without a message always fits.
        self.remember(encode(&buffer, activity, self.settled).?);
        self.held = held;
    }

    /// Returns the report to write when it differs from the last one. The
    /// slice borrows `self` until the next call.
    pub fn update(self: *Reporter, activity: Activity) ?[]const u8 {
        // A new result is news even when it matches the last report, such as
        // a second failure in a row.
        var new_result = false;
        switch (activity) {
            .settled => {
                new_result = !self.settled_reported and self.settled != .idle;
                self.settled_reported = true;
            },
            .working, .blocked => if (self.settled_reported) self.settle(.idle),
        }
        var buffer: [max_report_bytes]u8 = undefined;
        const report = encode(&buffer, activity, self.settled) orelse {
            debug_trace.logf("program_status", "report dropped activity={s} reason=too_long", .{@tagName(activity)});
            return null;
        };
        if (!new_result and std.mem.eql(u8, self.last[0..self.last_len], report)) return null;
        self.remember(report);
        self.held = heldOf(activity, self.settled);
        return self.last[0..self.last_len];
    }

    /// The report to write while fx exits, or while its restart lets the
    /// held turns go: only a turn's new result. A held turn returns only to
    /// go on after the relaunch, so anything else leaves the record as the
    /// terminal holds it, for the next fx to take over.
    pub fn updateWhileExiting(self: *Reporter, activity: Activity) ?[]const u8 {
        switch (activity) {
            .settled => if (self.settled_reported or self.settled == .idle) return null,
            .working, .blocked => return null,
        }
        return self.update(activity);
    }

    fn remember(self: *Reporter, report: []const u8) void {
        @memcpy(self.last[0..report.len], report);
        self.last_len = report.len;
    }

    fn settle(self: *Reporter, next: Settled) void {
        self.settled = next;
        self.settled_reported = false;
    }

    /// A result the terminal already holds, which is not news again.
    fn settleReported(self: *Reporter, result: Settled) void {
        self.settled = result;
        self.settled_reported = true;
    }
};

fn heldOf(activity: Activity, settled: Settled) ?Held {
    return switch (activity) {
        .blocked => null,
        .working => .working,
        .settled => switch (settled) {
            .idle => .idle,
            .done => .done,
            .@"error" => .@"error",
        },
    };
}

/// Removes every FX_RELAUNCH_PROGRAM_STATUS entry from `envp`, in place, and
/// keeps the first valid one, so no program fx starts inherits it. Runs once
/// at startup, before any thread starts.
pub fn takeRelaunchRecord(envp: [*:null]?[*:0]c_char) void {
    var read: usize = 0;
    var write: usize = 0;
    while (envp[read]) |item| : (read += 1) {
        const text = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(item)), 0);
        if (std.mem.startsWith(u8, text, relaunch_entry_prefix)) {
            if (relaunch_record == null) relaunch_record = std.meta.stringToEnum(Held, text[relaunch_entry_prefix.len..]);
            continue;
        }
        envp[write] = item;
        write += 1;
    }
    envp[write] = null;
}

/// The record the fx before an update restart left in the terminal, as
/// `takeRelaunchRecord` found it; null when there was none.
pub fn relaunchRecord() ?Held {
    return relaunch_record;
}

/// Hands `held` to the next fx in the environment of its update restart.
pub fn putRelaunchRecord(environ: *std.process.Environ.Map, held: Held) !void {
    try environ.put(relaunch_env_name, @tagName(held));
}

fn resetRelaunchRecordForTest() void {
    comptime std.debug.assert(@import("builtin").is_test);
    relaunch_record = null;
}

pub const SubagentReportBuffer = [max_subagent_report_bytes]u8;

/// Terminals keep at least 64 records and drop the one updated least
/// recently to make room, so fx holds at most 63 subagent records and the
/// root record is never the one dropped.
pub const max_subagent_records = 63;

/// A subagent's own record, `id=subagent/<session id>`, beside the root
/// record, which follows the agent on screen. The id is flat, because
/// clearing a parent id would clear its children's records too. Owned by
/// the UI thread.
pub const SubagentRecord = struct {
    /// The last report written, so unchanged activity is not written again;
    /// null while the terminal holds no record for the subagent.
    last_hash: ?u64 = null,
    /// The next report goes out even when it matches the last one, and the
    /// terminal still holds the record, so the record's end still clears it.
    resend_due: bool = false,

    /// Returns the report to write when `activity` changes the record: the
    /// subagent's state while it works or waits on the user, and a clear
    /// once it does neither (`settled`). `id` and `title` are the
    /// subagent's session id and its name; an id that is not a valid record
    /// id segment gets no record. The slice borrows `buffer`.
    pub fn update(
        self: *SubagentRecord,
        buffer: *SubagentReportBuffer,
        id: []const u8,
        title: []const u8,
        activity: Activity,
    ) ?[]const u8 {
        if (activity == .settled) return self.clear(buffer, id);
        if (!validIdSegment(id)) return null;
        // A working report changes only with the title, so the main loop
        // finds an unchanged one without encoding it on every pass.
        const working_key: ?u64 = if (activity == .working) std.hash.Wyhash.hash(working_report_seed, title) else null;
        if (!self.resend_due and working_key != null and self.last_hash == working_key) return null;
        var writer: std.Io.Writer = .fixed(buffer);
        // `max_subagent_report_bytes` holds the largest report.
        writeRecord(&writer, activity, .idle, .{ .id = id, .title = title }) catch unreachable;
        const report = writer.buffered();
        const hash = working_key orelse std.hash.Wyhash.hash(0, report);
        if (!self.resend_due and self.last_hash == hash) return null;
        self.last_hash = hash;
        self.resend_due = false;
        return report;
    }

    /// Returns the clear for a record the terminal still holds, such as when
    /// the subagent is closed; null when it holds none.
    pub fn clear(self: *SubagentRecord, buffer: *SubagentReportBuffer, id: []const u8) ?[]const u8 {
        if (self.last_hash == null or !validIdSegment(id)) return null;
        self.last_hash = null;
        self.resend_due = false;
        var writer: std.Io.Writer = .fixed(buffer);
        fmt_rt.print(&writer, prefix ++ "state=clear:id=" ++ subagent_id_prefix ++ "{s}" ++ terminator, .{id}) catch unreachable; // A valid id fits.
        return writer.buffered();
    }

    /// The terminal dropped every record, as when fx suspends, so the next
    /// report is written even when it matches the last one.
    pub fn invalidate(self: *SubagentRecord) void {
        self.last_hash = null;
        self.resend_due = false;
    }

    /// A full reset (RIS) removed the terminal's records, so a record fx
    /// held is written again with its state, and fx still clears it when its
    /// subagent's work ends.
    pub fn resend(self: *SubagentRecord) void {
        self.resend_due = self.last_hash != null;
    }
};

/// Keeps the key of a working report apart from the hash of a blocked one.
const working_report_seed = 1;

/// The protocol's id segment: 1 to 32 bytes of `[A-Za-z0-9_.+-]`.
fn validIdSegment(id: []const u8) bool {
    if (id.len == 0 or id.len > protocol_max_id_segment_bytes) return false;
    for (id) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '+', '-' => {},
        else => return false,
    };
    return true;
}

/// The question on screen of a question prompt's `projection`, with its
/// place in the batch and its choices, in `message`'s form.
pub fn questionMessage(projection: question_prompt.Projection, message: *MessageBuilder) []const u8 {
    const entry = projection.current_entry orelse return "";
    for (entry.options) |option| message.addChoice(option.label, option.is_freeform_slot);
    return message.finish(.{ .number = projection.current_index + 1, .count = projection.entry_count }, entry.question);
}

/// Returns null when the report does not fit `max_report_bytes`.
fn encode(buffer: *[max_report_bytes]u8, activity: Activity, settled: Settled) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writeReport(&writer, activity, settled) catch return null;
    return writer.buffered();
}

fn writeReport(w: *std.Io.Writer, activity: Activity, settled: Settled) std.Io.Writer.Error!void {
    return writeRecord(w, activity, settled, null);
}

/// A subagent's record: its id under `subagent/` and its untrusted title.
const SubagentLabel = struct { id: []const u8, title: []const u8 };

/// Writes the root record's report, or `subagent`'s record's when given.
fn writeRecord(w: *std.Io.Writer, activity: Activity, settled: Settled, subagent: ?SubagentLabel) std.Io.Writer.Error!void {
    try w.writeAll(prefix ++ "state=");
    switch (activity) {
        .blocked => |blocked| try fmt_rt.print(w, "blocked:kind={s}", .{@tagName(blocked.kind)}),
        .working => try w.writeAll("working"),
        .settled => try w.writeAll(@tagName(settled)),
    }
    if (subagent) |label| try fmt_rt.print(w, ":id=" ++ subagent_id_prefix ++ "{s}", .{label.id});
    // Each report replaces its record, so every report repeats `app` and
    // `title`.
    try w.writeAll(":app=" ++ app_name);
    if (subagent) |label| {
        var title_buffer: [protocol_max_title_bytes]u8 = undefined;
        const title = oneLine(label.title, &title_buffer);
        if (title.len > 0) {
            var encoded: [base64.calcSize(protocol_max_title_bytes)]u8 = undefined;
            try w.writeAll(":title=");
            try w.writeAll(base64.encode(&encoded, title));
        }
    }
    if (activity == .blocked) {
        var message_buffer: [max_message_bytes]u8 = undefined;
        const message = oneLine(activity.blocked.message, &message_buffer);
        if (message.len > 0) {
            var encoded: [base64.calcSize(max_message_bytes)]u8 = undefined;
            try w.writeAll(":msg=");
            try w.writeAll(base64.encode(&encoded, message));
        }
    }
    try w.writeAll(terminator);
}

/// Where a question stands in its batch, counted from 1.
pub const Place = struct { number: usize, count: usize };

/// A longer choice label is shortened with "...", so a question with the
/// usual number of choices keeps every choice and most of its text.
pub const max_choice_label_bytes = 160;

/// Marks the choice where the user types an answer of their own.
const free_text_marker = " (free text)";

/// Builds a blocked report's message in one fixed form, so a reader of the
/// terminal's records can parse it: `Q1 of 3: Which branch? [1] main [2] dev
/// [3] Other (free text)` for a question, or `shell.run git push [1] Yes
/// [2] No` for a permission. Choices are numbered from 1 in the order they
/// are added. A message that is too long loses the end of its text first,
/// so the place and the choices stay whole while they fit.
pub const MessageBuilder = struct {
    choices: [max_message_bytes]u8 = undefined,
    choices_len: usize = 0,
    choice_count: usize = 0,
    choices_cut: bool = false,
    message: [max_message_bytes]u8 = undefined,

    /// `label` is untrusted and is reduced to one line.
    pub fn addChoice(self: *MessageBuilder, label: []const u8, free_text: bool) void {
        if (self.choices_cut) return;
        self.choice_count += 1;
        var number_buffer: [32]u8 = undefined;
        const separator: []const u8 = if (self.choices_len > 0) " " else "";
        const number = fmt_rt.bufPrint(&number_buffer, "{s}[{d}] ", .{ separator, self.choice_count }) catch unreachable; // 32 bytes hold any usize.
        var len = self.choices_len;
        if (appendBytes(&self.choices, &len, number)) {
            const label_room = @min(self.choices.len, len + max_choice_label_bytes);
            const cleaned = appendOneLine(self.choices[0..label_room], len, label);
            const label_cut = !cleaned.complete and label_room < self.choices.len;
            if (cleaned.complete or label_cut) {
                len = if (label_cut)
                    endWithMarker(self.choices[0..label_room], cleaned.len)
                else if (cleaned.len == len)
                    // An empty label leaves "[2]" without a trailing space.
                    len - 1
                else
                    cleaned.len;
                if (!free_text or appendBytes(&self.choices, &len, free_text_marker)) {
                    self.choices_len = len;
                    return;
                }
            } else len = cleaned.len;
        }
        self.choices_cut = true;
        self.choices_len = endWithMarker(&self.choices, len);
    }

    /// `text` is untrusted and is reduced to one line. The result borrows
    /// `self` until the next call.
    pub fn finish(self: *MessageBuilder, place: ?Place, text: []const u8) []const u8 {
        var len: usize = 0;
        if (place) |at| {
            const head = fmt_rt.bufPrint(&self.message, "Q{d} of {d}: ", .{ at.number, at.count }) catch unreachable; // Two numbers fit 2048 bytes.
            len = head.len;
        }
        const choices = self.choices[0..self.choices_len];
        const reserved = if (choices.len > 0) choices.len + 1 else 0;
        const text_end = self.message.len -| reserved;
        if (text_end > len + cut_marker.len) {
            const cleaned = appendOneLine(self.message[0..text_end], len, text);
            len = if (cleaned.complete) cleaned.len else endWithMarker(self.message[0..text_end], cleaned.len);
        }
        if (choices.len == 0) return std.mem.trimEnd(u8, self.message[0..len], " ");
        if (len > 0 and self.message[len - 1] != ' ') _ = appendBytes(&self.message, &len, " ");
        if (!appendBytes(&self.message, &len, choices)) {
            const room = self.message.len - len;
            @memcpy(self.message[len..][0..room], choices[0..room]);
            len = endWithMarker(&self.message, self.message.len);
        }
        return self.message[0..len];
    }
};

/// Terminals discard a report whose message or title contains a control
/// character, so whitespace and control runs collapse to one space and
/// invalid UTF-8 is dropped. Long text ends with "..." within `buffer`.
fn oneLine(raw: []const u8, buffer: []u8) []const u8 {
    const cleaned = appendOneLine(buffer, 0, raw);
    return buffer[0..if (cleaned.complete) cleaned.len else endWithMarker(buffer, cleaned.len)];
}

const Appended = struct { len: usize, complete: bool };

/// Appends `raw` to `buffer[start..]` as one line: whitespace and control
/// runs collapse to one space, leading and trailing ones are dropped, and
/// invalid UTF-8 is dropped. Stops before the first character that does not
/// fit, with `complete` false.
fn appendOneLine(buffer: []u8, start: usize, raw: []const u8) Appended {
    var written = start;
    var space_pending = false;
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[index]) catch {
            index += 1;
            continue;
        };
        if (raw.len - index < sequence_len) break;
        const sequence = raw[index .. index + sequence_len];
        const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
            index += 1;
            continue;
        };
        index += sequence_len;
        if (codepoint <= ' ' or (codepoint >= 0x7f and codepoint <= 0x9f)) {
            space_pending = written > start;
            continue;
        }
        const separator_len: usize = @intFromBool(space_pending);
        if (written + separator_len + sequence_len > buffer.len) return .{ .len = written, .complete = false };
        if (space_pending) {
            buffer[written] = ' ';
            written += 1;
            space_pending = false;
        }
        @memcpy(buffer[written .. written + sequence_len], sequence);
        written += sequence_len;
    }
    return .{ .len = written, .complete = true };
}

/// Returns false, writing nothing, when `bytes` does not fit.
fn appendBytes(buffer: []u8, len: *usize, bytes: []const u8) bool {
    if (buffer.len - len.* < bytes.len) return false;
    @memcpy(buffer[len.*..][0..bytes.len], bytes);
    len.* += bytes.len;
    return true;
}

/// Ends the first `len` bytes of `buffer` with "...", cutting them at a
/// UTF-8 boundary so the marker fits. Returns the new length.
fn endWithMarker(buffer: []u8, len: usize) usize {
    const end = text_utils.utf8BackwardBoundary(buffer[0..len], buffer.len - cut_marker.len);
    @memcpy(buffer[end..][0..cut_marker.len], cut_marker);
    return end + cut_marker.len;
}

fn expectReport(reporter: *Reporter, activity: Activity, expected: []const u8) !void {
    const report = reporter.update(activity) orelse return error.TestExpectedReport;
    try std.testing.expectEqualStrings(expected, report);
}

fn decodedMessage(report: []const u8, buffer: []u8) ![]const u8 {
    const start = (std.mem.find(u8, report, ":msg=") orelse return error.TestExpectedMessage) + ":msg=".len;
    const encoded = report[start .. report.len - terminator.len];
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(encoded);
    try decoder.decode(buffer[0..len], encoded);
    return buffer[0..len];
}

test "program status follows a turn from idle to its outcome" {
    var reporter = Reporter{};
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    reporter.noteTurnStarted();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    try expectReport(
        &reporter,
        .{ .blocked = .{ .kind = .permission, .message = "shell.run git push" } },
        "\x1b]7501;state=blocked:kind=permission:app=fx:msg=c2hlbGwucnVuIGdpdCBwdXNo\x1b\\",
    );
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");

    reporter.noteTurnStarted();
    try expectReport(&reporter, .{ .blocked = .{ .kind = .question, .message = "" } }, "\x1b]7501;state=blocked:kind=question:app=fx\x1b\\");
    reporter.noteTurnFinished(.interrupted);
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");

    reporter.noteTurnStarted();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    reporter.noteTurnFinished(.paused);
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    // A second failure in a row is reported again.
    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    try std.testing.expect(reporter.update(.settled) == null);
    reporter.noteTurnStarted();
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    reporter.noteFailure();
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
}

test "program status writes only changed reports until invalidated" {
    var reporter = Reporter{};
    try std.testing.expect(reporter.update(.working) != null);
    try std.testing.expect(reporter.update(.working) == null);
    reporter.invalidate();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");

    const question: Activity = .{ .blocked = .{ .kind = .question, .message = "First?" } };
    try std.testing.expect(reporter.update(question) != null);
    try std.testing.expect(reporter.update(question) == null);
    try std.testing.expect(reporter.update(.{ .blocked = .{ .kind = .question, .message = "Second?" } }) != null);
}

test "program status after its record was lost reports a wait again and a seen result as idle" {
    var reporter = Reporter{};
    const question: Activity = .{ .blocked = .{ .kind = .question, .message = "Which branch?" } };
    const blocked = "\x1b]7501;state=blocked:kind=question:app=fx:msg=V2hpY2ggYnJhbmNoPw==\x1b\\";
    try expectReport(&reporter, question, blocked);
    try std.testing.expect(reporter.update(question) == null);
    // A terminal that lost the record learns that fx waits on the user.
    reporter.invalidate();
    try expectReport(&reporter, question, blocked);
    try std.testing.expect(reporter.update(question) == null);

    // The user saw the result, so it does not come back as news.
    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");
    reporter.invalidate();
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    try std.testing.expect(reporter.update(.settled) == null);
}

test "program status does not repeat a result the user already saw" {
    const idle = "\x1b]7501;state=idle:app=fx\x1b\\";
    const working = "\x1b]7501;state=working:app=fx\x1b\\";
    const done = "\x1b]7501;state=done:app=fx\x1b\\";
    var reporter = Reporter{};

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    // `/compact` runs without starting a turn.
    try expectReport(&reporter, .working, working);
    try expectReport(&reporter, .settled, idle);

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, done);
    // `/permissions remember` asks for confirmation outside a turn.
    try expectReport(&reporter, .{ .blocked = .{ .kind = .permission, .message = "" } }, "\x1b]7501;state=blocked:kind=permission:app=fx\x1b\\");
    try expectReport(&reporter, .settled, idle);

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, done);
    reporter.invalidate();
    try expectReport(&reporter, .settled, idle);
}

test "program status keeps an outcome noted before the turn was seen running" {
    var reporter = Reporter{};
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    // A turn can start and fail within one drain of worker events.
    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
}

test "program status reports each manual compaction result once" {
    const working = "\x1b]7501;state=working:app=fx\x1b\\";
    var state = compaction_activity.State{};
    var reporter = Reporter{};

    const failed = state.begin(.manual, null, 0);
    try expectReport(&reporter, .working, working);
    state.settle(failed, compaction_activity.failure(error.ConnectionRefused, .summary, false), 1);
    reporter.noteCompaction(state.snapshot);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    // The snapshot keeps the failed operation after later work settles.
    try expectReport(&reporter, .working, working);
    reporter.noteCompaction(state.snapshot);
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");

    const succeeded = state.begin(.manual, null, 2);
    try expectReport(&reporter, .working, working);
    state.settle(succeeded, .{ .outcome = .succeeded }, 3);
    reporter.noteCompaction(state.snapshot);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");

    // Compaction inside a turn belongs to that turn's outcome.
    reporter.noteTurnStarted();
    const automatic = state.begin(.automatic, 7, 4);
    state.settle(automatic, compaction_activity.failure(error.ConnectionRefused, .summary, false), 5);
    reporter.noteCompaction(state.snapshot);
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .working, working);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");
}

test "program status messages are one bounded line without control characters" {
    var reporter = Reporter{};
    var decoded: [max_message_bytes]u8 = undefined;

    const hostile = "  Run\n\ttests?\x1b]2;owned\x07 \xc2\x9b now\xff\xe2 ok  ";
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = hostile } }).?;
    try std.testing.expectEqualStrings("Run tests? ]2;owned now ok", try decodedMessage(report, &decoded));
    // Only the OSC introducer and the string terminator carry ESC.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report, "\x1b"));
    try std.testing.expect(std.mem.endsWith(u8, report, terminator));

    const long = text_utils.repeat("é", 1500);
    const long_report = reporter.update(.{ .blocked = .{ .kind = .permission, .message = long } }).?;
    const message = try decodedMessage(long_report, &decoded);
    try std.testing.expect(message.len <= max_message_bytes);
    try std.testing.expect(std.mem.endsWith(u8, message, "..."));
    try std.testing.expect(std.unicode.utf8ValidateSlice(message));
    try std.testing.expect(long_report.len <= max_report_bytes);
}

test "program status reports a long question whole up to the protocol limit" {
    var reporter = Reporter{};
    var decoded: [max_message_bytes]u8 = undefined;

    const long = text_utils.repeat("Which branch should fx push? ", 50);
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = long } }).?;
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, long, " "), try decodedMessage(report, &decoded));

    const too_long = text_utils.repeat("é", 1500);
    const cut_report = reporter.update(.{ .blocked = .{ .kind = .permission, .message = too_long } }).?;
    const cut = try decodedMessage(cut_report, &decoded);
    try std.testing.expect(cut.len > 2000);
    try std.testing.expect(cut.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.endsWith(u8, cut, "..."));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    const encoded_start = std.mem.find(u8, cut_report, ":msg=").? + ":msg=".len;
    try std.testing.expect(cut_report.len - terminator.len - encoded_start <= protocol_max_encoded_message_bytes);
    try std.testing.expect(cut_report.len <= protocol_max_report_bytes);
}

test "program status question message lists its place and its choices" {
    var builder: MessageBuilder = .{};
    builder.addChoice("main", false);
    builder.addChoice("dev", false);
    builder.addChoice("Other", true);
    try std.testing.expectEqualStrings(
        "Q1 of 3: Which branch? [1] main [2] dev [3] Other (free text)",
        builder.finish(.{ .number = 1, .count = 3 }, "Which branch?"),
    );

    var closed: MessageBuilder = .{};
    closed.addChoice("Yes", false);
    closed.addChoice("No", false);
    try std.testing.expectEqualStrings("Q2 of 2: Ship it? [1] Yes [2] No", closed.finish(.{ .number = 2, .count = 2 }, "Ship it?"));

    var permission: MessageBuilder = .{};
    permission.addChoice("Yes", false);
    permission.addChoice("No", false);
    try std.testing.expectEqualStrings("shell.run git push [1] Yes [2] No", permission.finish(null, "shell.run git push"));

    var no_choices: MessageBuilder = .{};
    try std.testing.expectEqualStrings("Q1 of 1: Name?", no_choices.finish(.{ .number = 1, .count = 1 }, "Name?"));

    var no_text: MessageBuilder = .{};
    no_text.addChoice("a", false);
    try std.testing.expectEqualStrings("Q1 of 1: [1] a", no_text.finish(.{ .number = 1, .count = 1 }, " \n "));
}

test "program status choice labels are one line without control characters" {
    var builder: MessageBuilder = .{};
    builder.addChoice("  a\n[x]\x1b]2;t\x07 ", false);
    builder.addChoice("\t", false);
    builder.addChoice("b\xff", true);
    const message = builder.finish(.{ .number = 1, .count = 1 }, "Pick\r\none");
    try std.testing.expectEqualStrings("Q1 of 1: Pick one [1] a [x] ]2;t [2] [3] b (free text)", message);

    var reporter = Reporter{};
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = message } }).?;
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report, "\x1b"));
}

test "program status shortens a long question first so its choices stay whole" {
    var builder: MessageBuilder = .{};
    builder.addChoice("main", false);
    builder.addChoice("Other", true);
    const message = builder.finish(.{ .number = 2, .count = 3 }, text_utils.repeat("é", 1500));
    try std.testing.expect(message.len <= protocol_max_message_bytes);
    try std.testing.expect(message.len > protocol_max_message_bytes - 8);
    try std.testing.expect(std.mem.startsWith(u8, message, "Q2 of 3: é"));
    try std.testing.expect(std.mem.endsWith(u8, message, "é... [1] main [2] Other (free text)"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(message));

    // Long labels are each shortened, so the question and every choice,
    // with the free-text one, stay in the message.
    var long_labels: MessageBuilder = .{};
    for (0..6) |_| long_labels.addChoice(text_utils.repeat("w", 350), false);
    long_labels.addChoice("Other", true);
    const shortened = long_labels.finish(.{ .number = 1, .count = 1 }, "Which choice?");
    try std.testing.expect(shortened.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.startsWith(u8, shortened, "Q1 of 1: Which choice? [1] www"));
    try std.testing.expect(std.mem.find(u8, shortened, "w... [6] www") != null);
    try std.testing.expect(std.mem.endsWith(u8, shortened, "w... [7] Other (free text)"));

    // Choices that cannot all fit end the message with "...".
    var crowded: MessageBuilder = .{};
    for (0..64) |_| crowded.addChoice(text_utils.repeat("é", 50), false);
    const cut = crowded.finish(.{ .number = 1, .count = 1 }, "Which one?");
    try std.testing.expect(cut.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.startsWith(u8, cut, "Q1 of 1: "));
    try std.testing.expect(std.mem.endsWith(u8, cut, "..."));
    try std.testing.expect(std.mem.find(u8, cut, "[1] é") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));

    var reporter = Reporter{};
    var decoded: [max_message_bytes]u8 = undefined;
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = cut } }).?;
    try std.testing.expectEqualStrings(cut, try decodedMessage(report, &decoded));
    try std.testing.expect(report.len <= protocol_max_report_bytes);
}

fn expectSubagentReport(record: *SubagentRecord, id: []const u8, title: []const u8, activity: Activity, expected: []const u8) !void {
    var buffer: SubagentReportBuffer = undefined;
    const report = record.update(&buffer, id, title, activity) orelse return error.TestExpectedReport;
    try std.testing.expectEqualStrings(expected, report);
}

test "program status reports a subagent in its own record until its work ends" {
    var record = SubagentRecord{};
    var buffer: SubagentReportBuffer = undefined;
    // A subagent that has done nothing has no record to clear.
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .settled) == null);

    // "reviewer" is cmV2aWV3ZXI=.
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=\x1b\\");
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working) == null);
    // A subagent named after its first run gets its name as the new title.
    // "lead" is bGVhZA==.
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "lead", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=bGVhZA==\x1b\\");
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=\x1b\\");
    try expectSubagentReport(
        &record,
        "Ab3_x-9.zQ+w",
        "reviewer",
        .{ .blocked = .{ .kind = .question, .message = "Q1 of 1: Ship? [1] Yes" } },
        "\x1b]7501;state=blocked:kind=question:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=:msg=UTEgb2YgMTogU2hpcD8gWzFdIFllcw==\x1b\\",
    );
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=\x1b\\");
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .settled, "\x1b]7501;state=clear:id=subagent/Ab3_x-9.zQ+w\x1b\\");
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .settled) == null);

    // Closing a subagent clears a record the terminal holds, once.
    try std.testing.expect(record.clear(&buffer, "Ab3_x-9.zQ+w") == null);
    _ = record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working).?;
    try std.testing.expectEqualStrings("\x1b]7501;state=clear:id=subagent/Ab3_x-9.zQ+w\x1b\\", record.clear(&buffer, "Ab3_x-9.zQ+w").?);
    try std.testing.expect(record.clear(&buffer, "Ab3_x-9.zQ+w") == null);

    // After the terminal dropped every record, the same state is sent again.
    _ = record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working).?;
    record.invalidate();
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working) != null);
}

test "a subagent record sent again after a full reset is still cleared when its work ends" {
    var record = SubagentRecord{};
    var buffer: SubagentReportBuffer = undefined;
    const working = "\x1b]7501;state=working:id=subagent/w1:app=fx:title=cmV2aWV3ZXI=\x1b\\";
    try expectSubagentReport(&record, "w1", "reviewer", .working, working);
    try std.testing.expect(record.update(&buffer, "w1", "reviewer", .working) == null);

    // A full reset removed the record: the same state goes out once more.
    record.resend();
    try expectSubagentReport(&record, "w1", "reviewer", .working, working);
    try std.testing.expect(record.update(&buffer, "w1", "reviewer", .working) == null);

    // The terminal may still hold the record, so its end clears it.
    record.resend();
    try expectSubagentReport(&record, "w1", "reviewer", .settled, "\x1b]7501;state=clear:id=subagent/w1\x1b\\");
    try std.testing.expect(record.update(&buffer, "w1", "reviewer", .settled) == null);

    // A subagent with no record gets none from a full reset.
    record.resend();
    try std.testing.expect(record.update(&buffer, "w1", "reviewer", .settled) == null);
}

test "program status gives no record to an id the protocol does not allow" {
    var buffer: SubagentReportBuffer = undefined;
    for ([_][]const u8{ "", "a/b", "has space", "x:y", "é", text_utils.repeat("a", 33) }) |id| {
        var record = SubagentRecord{};
        try std.testing.expect(record.update(&buffer, id, "reviewer", .working) == null);
        try std.testing.expect(record.clear(&buffer, id) == null);
    }
    var record = SubagentRecord{};
    try std.testing.expect(record.update(&buffer, text_utils.repeat("a", 32), "reviewer", .working) != null);
}

test "program status subagent titles and messages stay within the protocol's limits" {
    var record = SubagentRecord{};
    var buffer: SubagentReportBuffer = undefined;
    var decoded: [max_message_bytes]u8 = undefined;
    const id = text_utils.repeat("z", 32);
    const report = record.update(&buffer, id, "a\nb\x1b]2;t\x07" ++ text_utils.repeat("é", 200), .{ .blocked = .{
        .kind = .permission,
        .message = text_utils.repeat("ü", 2000),
    } }).?;
    try std.testing.expect(report.len <= protocol_max_report_bytes);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report, "\x1b"));

    const title_start = std.mem.find(u8, report, ":title=").? + ":title=".len;
    const title_end = std.mem.find(u8, report, ":msg=").?;
    const decoder = std.base64.standard.Decoder;
    const title_len = try decoder.calcSizeForSlice(report[title_start..title_end]);
    try decoder.decode(decoded[0..title_len], report[title_start..title_end]);
    const title = decoded[0..title_len];
    try std.testing.expect(title.len <= protocol_max_title_bytes);
    try std.testing.expect(std.mem.startsWith(u8, title, "a b ]2;t é"));
    try std.testing.expect(std.mem.endsWith(u8, title, "..."));
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));

    const message = try decodedMessage(report, &decoded);
    try std.testing.expect(message.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.endsWith(u8, message, "..."));
}

test "program status clear removes every record" {
    try std.testing.expectEqualStrings("\x1b]7501;state=clear\x1b\\", clear_sequence);
}

test "program status subagent clear removes only the subagent records" {
    try std.testing.expectEqualStrings("\x1b]7501;state=clear:id=subagent\x1b\\", subagent_records_clear_sequence);
    var buffer: SubagentReportBuffer = undefined;
    var record: SubagentRecord = .{};
    const report = record.update(&buffer, "child-1", "Child", .working) orelse return error.TestExpectedReport;
    try std.testing.expect(std.mem.find(u8, report, ":id=" ++ subagent_id_root ++ "/child-1:") != null);
}

test "program status holds the record each report leaves, and a wait or a lost record none" {
    var reporter = Reporter{};
    try std.testing.expect(reporter.heldRecord() == null);
    _ = reporter.update(.settled);
    try std.testing.expectEqual(@as(?Held, .idle), reporter.heldRecord());
    reporter.noteTurnStarted();
    _ = reporter.update(.working);
    try std.testing.expectEqual(@as(?Held, .working), reporter.heldRecord());
    _ = reporter.update(.{ .blocked = .{ .kind = .question, .message = "Which branch?" } });
    try std.testing.expect(reporter.heldRecord() == null);
    reporter.noteTurnFinished(.completed);
    _ = reporter.update(.settled);
    try std.testing.expectEqual(@as(?Held, .done), reporter.heldRecord());
    // An unchanged report writes nothing and keeps the record.
    try std.testing.expect(reporter.update(.settled) == null);
    try std.testing.expectEqual(@as(?Held, .done), reporter.heldRecord());
    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    _ = reporter.update(.settled);
    try std.testing.expectEqual(@as(?Held, .@"error"), reporter.heldRecord());
    reporter.invalidate();
    try std.testing.expect(reporter.heldRecord() == null);
}

test "program status while fx exits writes only a turn's new result" {
    var reporter: Reporter = .{};
    reporter.noteTurnStarted();
    try std.testing.expectEqualStrings(prefix ++ "state=working:app=fx" ++ terminator, reporter.update(.working).?);

    // A held turn's return carries no result: the record stays working.
    try std.testing.expectEqual(@as(?[]const u8, null), reporter.updateWhileExiting(.settled));
    try std.testing.expectEqual(@as(?Held, .working), reporter.heldRecord());
    try std.testing.expectEqual(@as(?[]const u8, null), reporter.updateWhileExiting(.{ .blocked = .{ .kind = .question, .message = "Proceed?" } }));

    reporter.noteTurnFinished(.failed);
    try std.testing.expectEqualStrings(prefix ++ "state=error:app=fx" ++ terminator, reporter.updateWhileExiting(.settled).?);
    try std.testing.expectEqual(@as(?[]const u8, null), reporter.updateWhileExiting(.settled));
    try std.testing.expectEqual(@as(?Held, .@"error"), reporter.heldRecord());

    reporter.noteTurnStarted();
    try std.testing.expectEqual(@as(?[]const u8, null), reporter.updateWhileExiting(.working));
    reporter.noteTurnFinished(.completed);
    try std.testing.expectEqualStrings(prefix ++ "state=done:app=fx" ++ terminator, reporter.updateWhileExiting(.settled).?);
}

test "program status after an update restart writes nothing until the record changes" {
    const cases = [_]struct { held: Held, unchanged: Activity }{
        .{ .held = .idle, .unchanged = .settled },
        .{ .held = .working, .unchanged = .working },
        .{ .held = .done, .unchanged = .settled },
        .{ .held = .@"error", .unchanged = .settled },
    };
    for (cases) |case| {
        var reporter = Reporter{};
        reporter.continueHeldRecord(case.held);
        try std.testing.expect(reporter.update(case.unchanged) == null);
        try std.testing.expectEqual(@as(?Held, case.held), reporter.heldRecord());
    }

    // A result the person has not seen stays a result, and the next turn is reported.
    var reporter = Reporter{};
    reporter.continueHeldRecord(.done);
    try std.testing.expect(reporter.update(.settled) == null);
    reporter.noteTurnStarted();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");

    // A turn that held for the restart and did not go on settles as idle.
    var held_turn = Reporter{};
    held_turn.continueHeldRecord(.working);
    try expectReport(&held_turn, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
}

test "program status hands its record to the next fx through the restart's environment" {
    resetRelaunchRecordForTest();
    defer resetRelaunchRecordForTest();
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try putRelaunchRecord(&environ, .done);
    try std.testing.expectEqualStrings("done", environ.get(relaunch_env_name) orelse return error.TestUnexpectedResult);

    var entries = [_:null]?[*:0]c_char{
        @ptrCast(@constCast("A=1".ptr)),
        @ptrCast(@constCast(relaunch_entry_prefix ++ "busy")),
        @ptrCast(@constCast(relaunch_entry_prefix ++ "done")),
        @ptrCast(@constCast(relaunch_env_name ++ "X=keep")),
        @ptrCast(@constCast(relaunch_entry_prefix ++ "error")),
    };
    takeRelaunchRecord(&entries);
    try std.testing.expectEqual(@as(?Held, .done), relaunchRecord());
    const kept = [_][]const u8{ "A=1", relaunch_env_name ++ "X=keep" };
    for (kept, 0..) |want, index| {
        const got = entries[index] orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(want, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(got)), 0));
    }
    try std.testing.expect(entries[kept.len] == null);
}

test "program status takes no record from an environment without one" {
    resetRelaunchRecordForTest();
    defer resetRelaunchRecordForTest();
    var entries = [_:null]?[*:0]c_char{ @ptrCast(@constCast("A=1".ptr)), @ptrCast(@constCast(relaunch_entry_prefix ++ "blocked")) };
    takeRelaunchRecord(&entries);
    try std.testing.expect(relaunchRecord() == null);
    try std.testing.expect(entries[1] == null);
}
