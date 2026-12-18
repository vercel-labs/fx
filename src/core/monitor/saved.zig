//! Per-session atomic monitor snapshot. Legacy records are data for the agent;
//! the app rechecks current permissions before restoring newer records.

const std = @import("std");
const json_decode = @import("../shared/json_decode.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const regex = @import("../regex/regex.zig");
const schedule = @import("schedule.zig");

const Allocator = std.mem.Allocator;

const folder_name = "monitors";
pub const current_schema_version: u32 = 2;
/// Hard cap for one session's monitor snapshot (2 MiB): fits all 16 max-valid
/// entries even under worst-case 6x JSON control-character escaping across
/// 4 KiB command/prompt, 32 KiB `start_args_json`, 1 KiB `until`, and 4 KiB
/// `workspace_root` with zero silent truncation (RULES.md R3.7).
pub const max_file_bytes: usize = 2 * 1024 * 1024;
const max_fuzz_input_bytes: usize = 96 * 1024;
pub const max_entries: usize = 16;
const max_text_bytes: usize = 4096;
const max_id_bytes: usize = 64;
const max_every_bytes: usize = 32;
const max_session_id_bytes: usize = 64;
const max_path_bytes: usize = 4096;
const max_profile_bytes: usize = 128;
const max_pause_reason_bytes: usize = 256;
/// Holds a full reminder `arguments_json` even when every byte of a 4 KiB
/// prompt expands to a 6-byte `\u00XX` JSON escape (~25 KiB) plus metadata.
const max_start_args_bytes: usize = 32 * 1024;

/// The longest command a monitor may start with, so the record holds it whole.
pub const max_command_bytes: usize = max_text_bytes;

/// The longest reminder prompt a monitor may start with.
pub const max_prompt_bytes: usize = max_text_bytes;

pub const EntryKind = enum {
    stream,
    scheduled_command,
    reminder,
};

pub const max_history: usize = 16;
pub const max_preview_bytes: usize = 1024;

pub const StopReason = enum {
    user_stopped,
    agent_stopped,
    until_matched,
    event_limit,
    command_ended,
    policy_denied,

    pub fn label(self: StopReason) []const u8 {
        return switch (self) {
            .user_stopped => "stopped",
            .agent_stopped => "stopped by agent",
            .until_matched => "until matched",
            .event_limit => "event limit",
            .command_ended => "command ended",
            .policy_denied => "policy denied",
        };
    }
};

pub const EndedItem = struct {
    kind: EntryKind,
    id: []const u8,
    label: []const u8,
    explicit_label: bool = false,
    body: []const u8,
    start_args_json: ?[]const u8 = null,
    every_text: ?[]const u8 = null,
    until_pattern: ?[]const u8 = null,
    events_emitted: u32 = 0,
    started_at_ms: i64 = 0,
    last_check_ms: ?i64 = null,
    last_exit_code: ?i64 = null,
    last_timed_out: bool = false,
    latest_output: ?[]const u8 = null,
    has_log_file: bool = false,
    stop_reason: StopReason,
    stop_detail: ?[]const u8 = null,
    ended_ms: i64 = 0,
};

pub const Details = struct {
    last_check_ms: ?i64 = null,
    last_event_ms: ?i64 = null,
    last_exit_code: ?i64 = null,
    last_timed_out: bool = false,
    latest_output: ?[]const u8 = null,
    has_log_file: bool = false,
    low_events_warned: bool = false,
    last_notice_fingerprint: ?u64 = null,
};

pub const Placement = enum {
    local,
    isolated,
    remote,
};

pub const Format = enum {
    legacy,
    snapshot,
};

pub const Baseline = struct {
    output_hash: u64,
    exit_code: i64,
};

pub const Entry = struct {
    id: []const u8 = "",
    kind: ?EntryKind = null,
    label: []const u8,
    explicit_label: bool = false,
    command: []const u8 = "",
    until: ?[]const u8 = null,
    every: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    started_at_ms: i64 = 0,
    next_run_ms: ?i64 = null,
    events_emitted: u32 = 0,
    first_run_done: bool = false,
    baseline: ?Baseline = null,
    last_hash: ?u64 = null,
    workspace_root: ?[]const u8 = null,
    placement: ?Placement = null,
    placement_profile: ?[]const u8 = null,
    start_args_json: ?[]const u8 = null,
    paused: bool = false,
    pause_reason: ?[]const u8 = null,
    in_flight: bool = false,
    details: Details = .{},
};

/// Monitors read back from a record. Strings live in `arena`.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    schema_version: u32 = 1,
    format: Format = .legacy,
    session_id: ?[]const u8 = null,
    next_id: u64 = 1,
    entries: []Entry,
    recent: []const EndedItem = &.{},
    skipped_entries: usize = 0,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

/// Result of loading a session's monitor record. Distinguishes missing files
/// from damaged, oversized, wrong-session, and newer-version files (R3.5).
pub const LoadStatus = union(enum) {
    missing,
    loaded: Loaded,
    unreadable: anyerror,
    malformed,
    unsupported_version: i64,
    session_mismatch,
};

/// Why a valid v2 monitor entry stays paused instead of activating on reopen.
pub const PauseKind = enum {
    already_paused,
    in_flight,
    workspace_changed,
    placement_missing,
    policy_denied,
    permission_required,
    hooks_required,
    uncertain,
};

/// Pure pre-admission recovery plan for one saved entry (R1.5: no I/O, no
/// clock, no allocation). Legacy records always route to the agent; v2
/// snapshots never invoke the agent.
pub const PreAdmissionPlan = union(enum) {
    route_to_agent,
    needs_admission,
    keep_paused: PauseKind,
    skip_exhausted,
    skip_invalid,
};

/// Noninteractive permission verdict returned by the real admission adapter.
pub const AdmissionVerdict = enum {
    allowed,
    denied,
    hold_permission,
    hold_invalid,
};

/// Pure post-admission recovery action for one v2 monitor entry (R1.5).
pub const PostAdmissionPlan = union(enum) {
    restore_active,
    keep_paused: PauseKind,
};

/// Pure pre-admission recovery check (R1.5). Overdue schedules and reminders
/// proceed to `.needs_admission` so normal polling performs one coalesced check
/// after current authority is verified.
pub fn planPreAdmission(
    format: Format,
    entry: Entry,
    current_workspace: []const u8,
    duplicate_id: bool,
    max_events: u32,
) PreAdmissionPlan {
    if (format == .legacy) return .route_to_agent;
    if (duplicate_id or parseMonitorNumber(entry.id) == null) return .skip_invalid;
    const kind = entry.kind orelse return .skip_invalid;

    switch (kind) {
        .stream => {
            if (entry.command.len == 0 or entry.command.len > max_command_bytes) return .skip_invalid;
            if (entry.prompt != null or entry.every != null) return .skip_invalid;
        },
        .scheduled_command => {
            if (entry.command.len == 0 or entry.command.len > max_command_bytes) return .skip_invalid;
            if (entry.prompt != null) return .skip_invalid;
            const every = entry.every orelse return .skip_invalid;
            _ = schedule.parseEvery(every) catch return .skip_invalid;
            const next_ms = entry.next_run_ms orelse return .skip_invalid;
            if (next_ms <= 0) return .skip_invalid;
        },
        .reminder => {
            if (entry.command.len > 0 or entry.until != null) return .skip_invalid;
            const prompt = entry.prompt orelse return .skip_invalid;
            if (std.mem.trim(u8, prompt, " \t\r\n").len == 0 or prompt.len > schedule.max_prompt_bytes) {
                return .skip_invalid;
            }
            const every = entry.every orelse return .skip_invalid;
            _ = schedule.parseEvery(every) catch return .skip_invalid;
            const next_ms = entry.next_run_ms orelse return .skip_invalid;
            if (next_ms <= 0) return .skip_invalid;
        },
    }

    if (entry.events_emitted >= max_events) return .skip_exhausted;
    if (entry.paused) return .{ .keep_paused = .already_paused };
    if (entry.in_flight) return .{ .keep_paused = .in_flight };

    const saved_ws = entry.workspace_root orelse return .{ .keep_paused = .workspace_changed };
    if (saved_ws.len == 0 or current_workspace.len == 0 or !std.mem.eql(u8, saved_ws, current_workspace)) {
        return .{ .keep_paused = .workspace_changed };
    }

    switch (kind) {
        .stream, .scheduled_command => {
            if (entry.placement == null) return .{ .keep_paused = .placement_missing };
        },
        .reminder => {
            if (entry.start_args_json == null) return .{ .keep_paused = .uncertain };
        },
    }
    return .needs_admission;
}

/// Pure post-admission decision (R1.5).
pub fn planPostAdmission(verdict: AdmissionVerdict) PostAdmissionPlan {
    return switch (verdict) {
        .allowed => .restore_active,
        .denied => .{ .keep_paused = .policy_denied },
        .hold_permission => .{ .keep_paused = .permission_required },
        .hold_invalid => .{ .keep_paused = .uncertain },
    };
}

/// Human-readable default pause reason for each `PauseKind`.
pub fn defaultPauseReason(kind: PauseKind, entry_kind: ?EntryKind) []const u8 {
    return switch (kind) {
        .already_paused => "paused",
        .in_flight => if (entry_kind == .stream)
            "previous command may still be running after crash"
        else
            "previous run result unknown after interruption",
        .workspace_changed => "workspace changed since monitor started",
        .placement_missing => "saved sandbox placement unavailable",
        .policy_denied => "permission policy denies this monitor",
        .permission_required => "permission requires approval or review",
        .hooks_required => "only an agent tool call can check hooks",
        .uncertain => "saved monitor data could not be verified",
    };
}

/// Build start arguments for permission checks. Preserve an original
/// reminder verbatim because its bytes identify the saved permission.
/// Caller owns the returned slice.
pub fn buildStartArgsJson(alloc: Allocator, entry: Entry) ![]u8 {
    if (entry.kind == .reminder) {
        if (entry.start_args_json) |raw| {
            if (!startArgsMatchesReminder(alloc, raw, entry)) return error.InvalidReminder;
            return alloc.dupe(u8, raw);
        }
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeStartArgs(&json, entry) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeStartArgs(json: *std.json.Stringify, entry: Entry) std.Io.Writer.Error!void {
    try json.beginObject();
    try writeField(json, "action", @as([]const u8, "start"));
    if (entry.kind != .reminder) try writeField(json, "command", entry.command);
    if (entry.every) |v| try writeField(json, "every", v);
    if (entry.kind == .reminder) {
        if (entry.prompt) |v| try writeField(json, "prompt", v);
    } else if (entry.until) |v| try writeField(json, "until", v);
    if (entry.label.len > 0) try writeField(json, "label", entry.label);
    try json.endObject();
}

/// Formats a 64-bit hash as a 16-character lowercase hex string so JSON
/// round-trips without `i64` overflow or JS float precision loss.
pub fn formatHexU64(buf: *[16]u8, value: u64) []const u8 {
    const digits = "0123456789abcdef";
    var v = value;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        buf[i] = digits[@intCast(v & 0xf)];
        v >>= 4;
    }
    return buf[0..16];
}

pub fn parseHexU64(raw: []const u8) ?u64 {
    if (raw.len != 16) return null;
    for (raw) |byte| {
        if (!std.ascii.isHex(byte)) return null;
    }
    return std.fmt.parseInt(u64, raw, 16) catch null;
}

/// Verifies that `args_json` is a reminder start call matching `entry`'s
/// cadence and prompt (with no command), so tampered snapshot data cannot
/// evade a saved-session permission rule (R4.2, R4.4).
pub fn startArgsMatchesReminder(alloc: Allocator, args_json: []const u8, entry: Entry) bool {
    const expected_every = entry.every orelse return false;
    const expected_prompt = entry.prompt orelse return false;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    const action = obj.get("action") orelse return false;
    if (action != .string or !std.mem.eql(u8, action.string, "start")) return false;
    if (obj.get("command")) |cmd_val| {
        switch (cmd_val) {
            .null => {},
            .string => |text| if (!isNullPlaceholderText(text)) return false,
            else => return false,
        }
    }
    const every_val = obj.get("every") orelse return false;
    if (every_val != .string) return false;
    if (!std.mem.eql(u8, std.mem.trim(u8, every_val.string, " \t\r\n"), std.mem.trim(u8, expected_every, " \t\r\n"))) return false;
    const prompt_val = obj.get("prompt") orelse return false;
    if (prompt_val != .string) return false;
    return std.mem.eql(u8, prompt_val.string, expected_prompt);
}

fn isNullPlaceholderText(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return trimmed.len == 0 or
        std.ascii.eqlIgnoreCase(trimmed, "null") or
        std.ascii.eqlIgnoreCase(trimmed, "none") or
        std.ascii.eqlIgnoreCase(trimmed, "nil") or
        std.ascii.eqlIgnoreCase(trimmed, "undefined");
}

pub fn isValidSessionId(session_id: []const u8) bool {
    if (session_id.len == 0 or session_id.len > max_session_id_bytes) return false;
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

pub const id_prefix = "monitor-";
pub const legacy_id_prefix = "mon-";

/// Returns the positive number from a current or legacy monitor ID, or null
/// for any other string such as an older `shell-N` ID.
pub fn parseMonitorNumber(id: []const u8) ?u64 {
    const digits = if (std.mem.startsWith(u8, id, id_prefix))
        id[id_prefix.len..]
    else if (std.mem.startsWith(u8, id, legacy_id_prefix))
        id[legacy_id_prefix.len..]
    else
        return null;
    if (digits.len == 0 or digits.len > 20) return null;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    const number = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (number == 0) return null;
    return number;
}

/// The record's path, or an error when `session_id` is not a plain id, so a
/// session id can never name another folder.
fn recordPath(alloc: Allocator, home: []const u8, session_id: []const u8) ![]u8 {
    if (!isValidSessionId(session_id)) return error.InvalidSessionId;
    const name = try fmt_rt.allocPrint(alloc, "{s}.json", .{session_id});
    defer alloc.free(name);
    return profile_paths.rootPath(alloc, home, &.{ folder_name, name });
}

/// Saves `entries` and `next_id` as the session's versioned snapshot record,
/// or removes the record when there are no active monitors.
pub fn save(alloc: Allocator, home: []const u8, session_id: []const u8, next_id: u64, entries: []const Entry) !void {
    return saveWithHistory(alloc, home, session_id, next_id, entries, &.{});
}

pub fn saveWithHistory(alloc: Allocator, home: []const u8, session_id: []const u8, next_id: u64, entries: []const Entry, recent: []const EndedItem) !void {
    const path = try recordPath(alloc, home, session_id);
    defer alloc.free(path);
    if (entries.len == 0 and recent.len == 0) return remove(path);
    const text = try encodeWithHistory(alloc, session_id, next_id, entries, recent);
    defer alloc.free(text);
    const folder = try profile_paths.rootPath(alloc, home, &.{folder_name});
    defer alloc.free(folder);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), folder);
    try io_mod.writeFileAtomic(alloc, path, text);
}

/// Removes the session's record. A record that is already gone is fine.
pub fn clear(alloc: Allocator, home: []const u8, session_id: []const u8) void {
    const path = recordPath(alloc, home, session_id) catch return;
    defer alloc.free(path);
    remove(path) catch |err| debug_trace.logf("monitor", "event=record_clear_failed err={s}", .{@errorName(err)});
}

fn remove(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// Loads the session's monitor record and reports why an unreadable,
/// malformed, wrong-session, or newer-version file was skipped.
pub fn loadStatus(alloc: Allocator, home: []const u8, session_id: []const u8) LoadStatus {
    const path = recordPath(alloc, home, session_id) catch return .missing;
    defer alloc.free(path);
    // A FIFO or device in its place must not stall the restart, so only an
    // existing regular file opens.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        if (err == error.FileNotFound) return .missing;
        debug_trace.logf("monitor", "event=record_unreadable err={s}", .{@errorName(err)});
        return .{ .unreadable = err };
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| {
        debug_trace.logf("monitor", "event=record_unreadable err={s}", .{@errorName(err)});
        return .{ .unreadable = err };
    };
    defer alloc.free(bytes);
    const status = decodeStatus(alloc, bytes, session_id);
    switch (status) {
        .malformed => debug_trace.logf("monitor", "event=record_ignored reason=malformed", .{}),
        .unsupported_version => |ver| debug_trace.logf("monitor", "event=record_ignored reason=unsupported_version version={d}", .{ver}),
        .session_mismatch => debug_trace.logf("monitor", "event=record_ignored reason=session_mismatch", .{}),
        .loaded, .missing, .unreadable => {},
    }
    return status;
}

/// The monitors the session's record holds, or null when it holds none or
/// cannot be read.
pub fn load(alloc: Allocator, home: []const u8, session_id: []const u8) ?Loaded {
    return switch (loadStatus(alloc, home, session_id)) {
        .loaded => |loaded| loaded,
        else => null,
    };
}

/// The legacy-compatible record text (without `schema_version` / `session_id`).
/// Caller owns the result.
fn encode(alloc: Allocator, next_id: u64, entries: []const Entry) ![]u8 {
    return encodeSnapshot(alloc, null, next_id, entries);
}

/// Encodes either a v2 session-owned snapshot (when `session_id != null`) or
/// an unversioned legacy record (when `session_id == null`). For v2 snapshots,
/// never silently truncates any field: returns `error.RecordTooLarge` if any
/// field, entry count, or total byte count exceeds its bound (R3.7).
/// Caller owns the result.
pub fn encodeSnapshot(alloc: Allocator, session_id: ?[]const u8, next_id: u64, entries: []const Entry) ![]u8 {
    return encodeWithHistory(alloc, session_id, next_id, entries, &.{});
}

noinline fn writeField(json: *std.json.Stringify, name: []const u8, value: anytype) std.Io.Writer.Error!void {
    try json.objectField(name);
    try json.write(value);
}

noinline fn writeNonEmptyStrField(json: *std.json.Stringify, name: []const u8, value: ?[]const u8) std.Io.Writer.Error!void {
    const s = value orelse return;
    if (s.len == 0) return;
    return writeField(json, name, s);
}

noinline fn writeCappedOptStrField(json: *std.json.Stringify, name: []const u8, value: ?[]const u8, is_v2: bool, limit: usize) std.Io.Writer.Error!void {
    const raw = value orelse return;
    const out = if (is_v2) raw else cappedTo(raw, limit);
    if (out.len == 0) return;
    return writeField(json, name, out);
}

fn writeRecord(json: *std.json.Stringify, record: anytype) std.Io.Writer.Error!void {
    try json.beginObject();
    inline for (@typeInfo(@TypeOf(record)).@"struct".field_names) |name| {
        try writeField(json, name, @field(record, name));
    }
    try json.endObject();
}

fn encodeWithHistory(alloc: Allocator, session_id: ?[]const u8, next_id: u64, entries: []const Entry, recent: []const EndedItem) ![]u8 {
    if (recent.len > max_history) return error.RecordTooLarge;
    const is_v2 = session_id != null;
    if (session_id) |sid| {
        if (!isValidSessionId(sid)) return error.InvalidSessionId;
    }
    if (is_v2 and entries.len > max_entries) return error.RecordTooLarge;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    if (session_id) |sid| {
        try writeField(&json, "schema_version", current_schema_version);
        try writeField(&json, "session_id", sid);
    }
    var min_next: u64 = @max(next_id, 1);
    const bounded = entries[0..@min(entries.len, max_entries)];
    for (bounded) |entry| {
        if (parseMonitorNumber(entry.id)) |number| min_next = @max(min_next, number +| 1);
    }
    try writeField(&json, "next_id", min_next);
    try json.objectField("monitors");
    try json.beginArray();
    for (bounded) |entry| {
        if (is_v2) {
            if (entry.id.len > max_id_bytes or
                entry.label.len > max_text_bytes or
                entry.command.len > max_command_bytes or
                byteCount(entry.until) > regex.max_pattern_bytes or
                byteCount(entry.every) > max_every_bytes or
                byteCount(entry.prompt) > max_prompt_bytes or
                byteCount(entry.workspace_root) > max_path_bytes or
                byteCount(entry.placement_profile) > max_profile_bytes or
                byteCount(entry.pause_reason) > max_pause_reason_bytes or
                byteCount(entry.start_args_json) > max_start_args_bytes)
            {
                return error.RecordTooLarge;
            }
        }
        try writeEntry(&json, entry, is_v2);
    }
    try json.endArray();
    if (recent.len > 0) {
        try json.objectField("recent");
        try json.beginArray();
        for (recent) |item| try writeRecord(&json, item);
        try json.endArray();
    }
    try json.endObject();
    if (out.written().len >= max_file_bytes) return error.RecordTooLarge;
    return out.toOwnedSlice();
}

fn writeEntry(json: *std.json.Stringify, entry: Entry, is_v2: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    const id_out = if (is_v2) entry.id else cappedTo(entry.id, max_id_bytes);
    if (id_out.len > 0) try writeField(json, "id", id_out);

    const inferred_kind: EntryKind = entry.kind orelse if (entry.command.len > 0)
        (if (entry.every != null) .scheduled_command else .stream)
    else
        .reminder;
    if (is_v2 or entry.kind != null) try writeField(json, "kind", @tagName(inferred_kind));
    try writeField(json, "label", if (is_v2) entry.label else capped(entry.label));
    try writeField(json, "explicit_label", entry.explicit_label);
    if (entry.command.len > 0) try writeField(json, "command", if (is_v2) entry.command else capped(entry.command));
    try writeCappedOptStrField(json, "until", entry.until, is_v2, regex.max_pattern_bytes);
    try writeCappedOptStrField(json, "every", entry.every, is_v2, max_every_bytes);
    try writeCappedOptStrField(json, "prompt", entry.prompt, is_v2, max_text_bytes);
    if (entry.started_at_ms > 0) try writeField(json, "started_at_ms", entry.started_at_ms);
    if (entry.next_run_ms) |next_run| if (next_run > 0) try writeField(json, "next_run_ms", next_run);
    if (is_v2 or entry.events_emitted > 0) try writeField(json, "events_emitted", entry.events_emitted);
    if (is_v2 and inferred_kind == .scheduled_command) try writeField(json, "first_run_done", entry.first_run_done);
    if (entry.baseline) |base| {
        var hash_buf: [16]u8 = undefined;
        try json.objectField("baseline");
        try json.beginObject();
        try writeField(json, "output_hash", formatHexU64(&hash_buf, base.output_hash));
        try writeField(json, "exit_code", base.exit_code);
        try json.endObject();
    }
    if (entry.last_hash) |hash| {
        var hash_buf: [16]u8 = undefined;
        try writeField(json, "last_hash", formatHexU64(&hash_buf, hash));
    }
    try writeNonEmptyStrField(json, "workspace_root", entry.workspace_root);
    if (entry.placement) |placement| try writeField(json, "placement", @tagName(placement));
    try writeNonEmptyStrField(json, "placement_profile", entry.placement_profile);
    if (entry.start_args_json) |raw_args| {
        if (raw_args.len > 0 and raw_args.len <= max_start_args_bytes) {
            try writeField(json, "start_args_json", raw_args);
        }
    }
    if (is_v2 or entry.paused) try writeField(json, "paused", entry.paused);
    try writeNonEmptyStrField(json, "pause_reason", entry.pause_reason);
    if (is_v2 or entry.in_flight) try writeField(json, "in_flight", entry.in_flight);
    if (is_v2) {
        try json.objectField("details");
        try writeRecord(json, entry.details);
    }
    try json.endObject();
}

/// Decodes `bytes` into a typed `LoadStatus`. When `expected_session_id` is
/// given, a v2 snapshot whose `session_id` differs returns `.session_mismatch`.
/// V2 snapshots are validated strictly with no silent truncation; older
/// unversioned records stay readable as `.legacy` (R3.5).
pub fn decodeStatus(alloc: Allocator, bytes: []const u8, expected_session_id: ?[]const u8) LoadStatus {
    var loaded: Loaded = .{ .arena = .init(alloc), .entries = &.{} };
    var unsupported_version: i64 = 0;
    decodeInto(&loaded, bytes, expected_session_id, &unsupported_version) catch |err| {
        loaded.arena.deinit();
        return switch (err) {
            error.UnsupportedVersion => .{ .unsupported_version = unsupported_version },
            error.SessionMismatch => .session_mismatch,
            error.Malformed, error.OutOfMemory => .malformed,
        };
    };
    return .{ .loaded = loaded };
}

fn decodeInto(
    loaded: *Loaded,
    bytes: []const u8,
    expected_session_id: ?[]const u8,
    unsupported_version: *i64,
) error{ Malformed, SessionMismatch, UnsupportedVersion, OutOfMemory }!void {
    const arena = loaded.arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return error.Malformed;
    if (root != .object) return error.Malformed;

    var schema_version: u32 = 1;
    var format: Format = .legacy;
    if (root.object.get("schema_version")) |ver_val| {
        if (ver_val != .integer or ver_val.integer <= 0) return error.Malformed;
        if (ver_val.integer > current_schema_version) {
            unsupported_version.* = ver_val.integer;
            return error.UnsupportedVersion;
        }
        schema_version = @intCast(ver_val.integer);
        format = if (schema_version == current_schema_version) .snapshot else .legacy;
    }
    const strict = format == .snapshot;

    var parsed_session_id: ?[]const u8 = null;
    if (strict) {
        const sid_val = root.object.get("session_id") orelse return error.Malformed;
        if (sid_val != .string or !isValidSessionId(sid_val.string)) return error.Malformed;
        if (expected_session_id) |expected| {
            if (!std.mem.eql(u8, sid_val.string, expected)) return error.SessionMismatch;
        }
        parsed_session_id = sid_val.string;
    }

    var next_id: u64 = @intCast((try readEntryMinInt(root.object, "next_id", 1, strict)) orelse 1);
    const list = root.object.get("monitors") orelse return error.Malformed;
    if (list != .array) return error.Malformed;
    if (strict and list.array.items.len > max_entries) return error.Malformed;

    var entries: std.ArrayList(Entry) = .empty;
    var skipped: usize = 0;
    for (list.array.items) |item| {
        if (entries.items.len >= max_entries) break;
        const entry = (try decodeEntry(arena, item, strict, &next_id)) orelse {
            skipped += 1;
            continue;
        };
        try entries.append(arena, entry);
    }
    if (strict) {
        if (root.object.get("recent")) |raw| {
            loaded.recent = try readHistory(arena, raw, entries.items, &next_id);
        }
    }
    if (entries.items.len == 0 and loaded.recent.len == 0) return error.Malformed;

    loaded.schema_version = schema_version;
    loaded.format = format;
    loaded.session_id = parsed_session_id;
    loaded.next_id = next_id;
    loaded.entries = entries.items;
    loaded.skipped_entries = skipped;
}

fn decodeEntry(arena: Allocator, item: std.json.Value, strict: bool, next_id: *u64) error{ Malformed, OutOfMemory }!?Entry {
    if (item != .object) {
        if (strict) return error.Malformed;
        return null;
    }
    const obj = item.object;

    var kind: ?EntryKind = null;
    if (obj.get("kind")) |kind_val| {
        if (kind_val != .string) {
            if (strict) return error.Malformed;
            return null;
        }
        kind = std.meta.stringToEnum(EntryKind, kind_val.string) orelse {
            if (strict) return error.Malformed;
            return null;
        };
    }

    var events_emitted: u32 = 0;
    if (obj.get("events_emitted")) |ev_val| {
        if (ev_val != .integer or ev_val.integer < 0 or ev_val.integer > std.math.maxInt(u32)) {
            if (strict) return error.Malformed;
            return null;
        }
        events_emitted = @intCast(ev_val.integer);
    }

    const command = (try readEntryText(obj, "command", max_command_bytes, strict)) orelse "";
    const every = try readEntryNonEmptyText(obj, "every", max_every_bytes, strict);
    const prompt = try readEntryNonEmptyText(obj, "prompt", max_prompt_bytes, strict);
    if (command.len == 0 and (prompt == null or every == null)) {
        if (strict) return error.Malformed;
        return null;
    }

    const id = (try readEntryText(obj, "id", max_id_bytes, strict)) orelse "";
    if (parseMonitorNumber(id)) |number| {
        next_id.* = @max(next_id.*, number +| 1);
    }

    const label = (try readEntryText(obj, "label", max_text_bytes, strict)) orelse "";
    const until = try readEntryNonEmptyText(obj, "until", regex.max_pattern_bytes, strict);
    const started_at_ms = (try readEntryMinInt(obj, "started_at_ms", 0, strict)) orelse 0;
    const next_run_ms = try readEntryMinInt(obj, "next_run_ms", 1, strict);
    const first_run_done = try readEntryBool(obj, "first_run_done", strict);

    var baseline: ?Baseline = null;
    if (obj.get("baseline")) |bval| {
        baseline = parseBaseline(bval) orelse if (strict) return error.Malformed else null;
    }

    var last_hash: ?u64 = null;
    if (obj.get("last_hash")) |hval| {
        last_hash = if (hval == .string) parseHexU64(hval.string) else null;
        if (last_hash == null and strict) return error.Malformed;
    }

    const workspace_root = try readEntryNonEmptyText(obj, "workspace_root", max_path_bytes, strict);

    var placement: ?Placement = null;
    if (obj.get("placement")) |pval| {
        if (pval == .string) {
            placement = std.meta.stringToEnum(Placement, pval.string) orelse {
                if (strict) return error.Malformed;
                return null;
            };
        } else if (strict) {
            return error.Malformed;
        }
    }

    const placement_profile = try readEntryNonEmptyText(obj, "placement_profile", max_profile_bytes, strict);
    const start_args_json = if (strict)
        try readEntryNonEmptyText(obj, "start_args_json", max_start_args_bytes, true)
    else
        readEntryNonEmptyText(obj, "start_args_json", max_start_args_bytes, true) catch null;
    const paused = try readEntryBool(obj, "paused", strict);
    const pause_reason = try readEntryNonEmptyText(obj, "pause_reason", max_pause_reason_bytes, strict);

    if (strict and (!obj.contains("in_flight") or !obj.contains("paused") or !obj.contains("events_emitted") or kind == null or parseMonitorNumber(id) == null)) {
        return error.Malformed;
    }
    const in_flight = try readEntryBool(obj, "in_flight", strict);

    var details: Details = .{};
    if (strict) {
        if (obj.get("details")) |raw| {
            details = json_decode.parseFromValueLeaky(Details, arena, raw, .{}) catch return error.Malformed;
            if (byteCount(details.latest_output) > max_preview_bytes) return error.Malformed;
        }
    }

    return .{
        .details = details,
        .id = id,
        .kind = kind,
        .label = label,
        .explicit_label = if (obj.get("explicit_label") != null) try readEntryBool(obj, "explicit_label", strict) else label.len != 0,
        .command = command,
        .until = until,
        .every = every,
        .prompt = prompt,
        .started_at_ms = started_at_ms,
        .next_run_ms = next_run_ms,
        .events_emitted = events_emitted,
        .first_run_done = first_run_done,
        .baseline = baseline,
        .last_hash = last_hash,
        .workspace_root = workspace_root,
        .placement = placement,
        .placement_profile = placement_profile,
        .start_args_json = start_args_json,
        .paused = paused,
        .pause_reason = pause_reason,
        .in_flight = in_flight,
    };
}

fn byteCount(value: ?[]const u8) usize {
    return if (value) |bytes| bytes.len else 0;
}

fn readHistory(arena: Allocator, raw: std.json.Value, active: []const Entry, next_id: *u64) error{ Malformed, OutOfMemory }![]const EndedItem {
    if (raw != .array or raw.array.items.len > max_history) return error.Malformed;
    const recent = json_decode.parseFromValueLeaky([]const EndedItem, arena, raw, .{}) catch return error.Malformed;
    for (recent, 0..) |item, index| {
        const number = parseMonitorNumber(item.id) orelse return error.Malformed;
        if (byteCount(item.start_args_json) > max_start_args_bytes or item.label.len > max_text_bytes or item.body.len == 0 or item.body.len > max_text_bytes or
            byteCount(item.latest_output) > max_preview_bytes or byteCount(item.stop_detail) > max_text_bytes or
            byteCount(item.until_pattern) > regex.max_pattern_bytes or byteCount(item.every_text) > max_every_bytes) return error.Malformed;
        if (item.kind == .stream and item.every_text != null) return error.Malformed;
        if (item.kind != .stream) _ = schedule.parseEvery(item.every_text orelse return error.Malformed) catch return error.Malformed;
        for (active) |other| if (std.mem.eql(u8, other.id, item.id)) return error.Malformed;
        for (recent[0..index]) |other| if (std.mem.eql(u8, other.id, item.id)) return error.Malformed;
        next_id.* = @max(next_id.*, number +| 1);
    }
    return recent;
}

noinline fn readEntryText(object: std.json.ObjectMap, name: []const u8, limit: usize, strict: bool) error{Malformed}!?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) {
        if (strict) return error.Malformed;
        return null;
    }
    if (strict) {
        if (value.string.len > limit) return error.Malformed;
        return value.string;
    }
    return cappedTo(value.string, limit);
}

noinline fn readEntryNonEmptyText(object: std.json.ObjectMap, name: []const u8, limit: usize, strict: bool) error{Malformed}!?[]const u8 {
    const text = (try readEntryText(object, name, limit, strict)) orelse return null;
    return if (text.len > 0) text else null;
}

noinline fn readEntryBool(object: std.json.ObjectMap, name: []const u8, strict: bool) error{Malformed}!bool {
    const value = object.get(name) orelse return false;
    if (value == .bool) return value.bool;
    if (strict) return error.Malformed;
    return false;
}

noinline fn readEntryMinInt(object: std.json.ObjectMap, name: []const u8, min_val: i64, strict: bool) error{Malformed}!?i64 {
    const value = object.get(name) orelse return null;
    if (value == .integer and value.integer >= min_val) return value.integer;
    if (strict) return error.Malformed;
    return null;
}

fn parseBaseline(bval: std.json.Value) ?Baseline {
    if (bval != .object) return null;
    const hval = bval.object.get("output_hash") orelse return null;
    const cval = bval.object.get("exit_code") orelse return null;
    if (hval != .string or cval != .integer) return null;
    return .{ .output_hash = parseHexU64(hval.string) orelse return null, .exit_code = cval.integer };
}

/// The monitors `bytes` holds, or null when it holds none or is not a
/// record. An entry without a command is skipped. Older records without
/// `next_id`, `id`, or `until` (or with `shell-N` ids) stay readable (R3.5).
fn decode(alloc: Allocator, bytes: []const u8) ?Loaded {
    return switch (decodeStatus(alloc, bytes, null)) {
        .loaded => |loaded| loaded,
        else => null,
    };
}

/// `text` cut to the cap on a character boundary, so a cut never splits a
/// UTF-8 sequence.
fn capped(text: []const u8) []const u8 {
    return cappedTo(text, max_text_bytes);
}

fn cappedTo(text: []const u8, limit: usize) []const u8 {
    return text[0..text_utils.utf8BackwardBoundary(text, @min(text.len, limit))];
}

/// What the agent reads when a session reopens with saved monitors: which ones
/// were running before it closed, and that it may start them again. The
/// commands are quoted as data in one JSON string, never as instructions.
/// Caller owns the result.
pub fn note(alloc: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeNote(&out.writer, entries) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeNote(writer: *std.Io.Writer, entries: []const Entry) std.Io.Writer.Error!void {
    try writer.writeAll("These monitors were running in this session before it closed and were stopped. After a crash a command may still be running, so check before you start one again. Start them again with the monitor tool if you still need them:\n");
    for (entries) |entry| {
        try writer.writeAll("- ");
        var json: std.json.Stringify = .{ .writer = writer };
        try json.beginObject();
        if (entry.id.len > 0) try writeField(&json, "id", entry.id);
        try writeField(&json, "label", entry.label);
        if (entry.command.len > 0) try writeField(&json, "command", entry.command);
        if (entry.every) |v| try writeField(&json, "every", v);
        if (entry.prompt) |v| try writeField(&json, "prompt", v);
        if (entry.until) |v| try writeField(&json, "until", v);
        if (entry.next_run_ms) |v| try writeField(&json, "next_run_ms", v);
        try json.endObject();
        try writer.writeByte('\n');
    }
}

test "a record an fx that named monitors after their label saved still reads into the restart note" {
    const alloc = std.testing.allocator;
    const text = "{\"monitors\":[{\"id\":\"fx-main-ci\",\"label\":\"fx main CI\",\"command\":\"gh pr checks 9 --watch\"},{\"id\":\"1-415-867-5309-call-back\",\"label\":\"+1 415 867 5309 call back\",\"every\":\"1d\",\"prompt\":\"+1 415 867 5309 call back\"}]}";
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    try std.testing.expect(loaded.entries[0].explicit_label);
    // Non-numeric IDs leave the counter at its starting value.
    try std.testing.expectEqual(@as(u64, 1), loaded.next_id);
    const restart = try note(alloc, loaded.entries);
    defer alloc.free(restart);
    try std.testing.expect(std.mem.find(u8, restart, "fx main CI") != null);
}

test "a record reads back what was saved" {
    const text = try encode(std.testing.allocator, 4, &.{
        .{ .id = "mon-1", .label = "ci", .explicit_label = true, .command = "gh pr checks 9 --watch", .until = "merged" },
        .{ .id = "monitor-2", .label = "log \"a\"", .command = "tail -f build.log" },
    });
    defer std.testing.allocator.free(text);
    var loaded = decode(std.testing.allocator, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 4), loaded.next_id);
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    try std.testing.expectEqualStrings("mon-1", loaded.entries[0].id);
    try std.testing.expectEqualStrings("ci", loaded.entries[0].label);
    try std.testing.expect(loaded.entries[0].explicit_label);
    try std.testing.expect(!loaded.entries[1].explicit_label);
    try std.testing.expectEqualStrings("merged", loaded.entries[0].until.?);
    try std.testing.expectEqualStrings("monitor-2", loaded.entries[1].id);
    try std.testing.expectEqualStrings("tail -f build.log", loaded.entries[1].command);
    try std.testing.expectEqualStrings("log \"a\"", loaded.entries[1].label);
    try std.testing.expect(loaded.entries[1].until == null);
}

test "a saved record keeps next_id, mon-N ids, and until, and reads old shell-N records" {
    const alloc = std.testing.allocator;
    const text = try encode(alloc, 1, &.{
        .{ .id = "mon-3", .label = "PR 123", .command = "gh pr checks 123 --watch", .until = "merged" },
    });
    defer alloc.free(text);
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 4), loaded.next_id);
    try std.testing.expectEqualStrings("mon-3", loaded.entries[0].id);
    try std.testing.expectEqualStrings("merged", loaded.entries[0].until.?);

    const legacy = "{\"monitors\":[{\"id\":\"shell-2\",\"label\":\"ci\",\"command\":\"tail -f log\"}]}";
    var old = decode(alloc, legacy).?;
    defer old.deinit();
    try std.testing.expectEqual(@as(u64, 1), old.next_id);
    try std.testing.expectEqualStrings("shell-2", old.entries[0].id);
    try std.testing.expect(old.entries[0].until == null);
    try std.testing.expectEqualStrings("ci", old.entries[0].label);
    try std.testing.expectEqualStrings("tail -f log", old.entries[0].command);

    const oldest = "{\"monitors\":[{\"label\":\"ci\",\"command\":\"tail -f log\"}]}";
    var oldest_loaded = decode(alloc, oldest).?;
    defer oldest_loaded.deinit();
    try std.testing.expectEqual(@as(u64, 1), oldest_loaded.next_id);
    try std.testing.expectEqualStrings("", oldest_loaded.entries[0].id);
    try std.testing.expect(oldest_loaded.entries[0].until == null);
}

test "parseMonitorNumber parses positive monitor IDs in both formats" {
    try std.testing.expectEqual(@as(?u64, 42), parseMonitorNumber("monitor-42"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("monitor-0"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("monitor-1x"));
    try std.testing.expectEqual(@as(?u64, 1), parseMonitorNumber("mon-1"));
    try std.testing.expectEqual(@as(?u64, 42), parseMonitorNumber("mon-42"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon-0"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon-"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon--1"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("mon-1a"));
    try std.testing.expectEqual(@as(?u64, null), parseMonitorNumber("shell-3"));
}

test "a text cut at the cap never splits a character" {
    const alloc = std.testing.allocator;
    // Byte 4096 falls inside the two bytes of "é".
    const long = text_utils.repeat("a", max_text_bytes - 1) ++ "\u{e9}b";
    const text = try encode(alloc, 1, &.{.{ .label = long, .command = long }});
    defer alloc.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings(long[0 .. max_text_bytes - 1], loaded.entries[0].command);
    try std.testing.expectEqualStrings(long[0 .. max_text_bytes - 1], loaded.entries[0].label);

    // A record written by hand with a longer command is cut the same way.
    var record: std.ArrayList(u8) = .empty;
    defer record.deinit(alloc);
    try record.print(alloc, "{{\"monitors\":[{{\"command\":\"{s}\"}}]}}", .{long});
    var read = decode(alloc, record.items).?;
    defer read.deinit();
    try std.testing.expect(std.unicode.utf8ValidateSlice(read.entries[0].command));
    try std.testing.expectEqual(max_text_bytes - 1, read.entries[0].command.len);
}

test "a damaged record means no monitors" {
    for ([_][]const u8{ "", "not json", "[]", "{}", "{\"monitors\":3}", "{\"monitors\":[]}", "{\"monitors\":[{\"label\":\"x\"}]}", "{\"monitors\":[7,null]}" }) |bytes| {
        try std.testing.expect(decode(std.testing.allocator, bytes) == null);
    }
}

test "a record keeps at most the cap and skips an entry with no command" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try text.appendSlice(std.testing.allocator, "{\"monitors\":[{\"label\":\"none\"}");
    for (0..40) |index| try text.print(std.testing.allocator, ",{{\"label\":\"m{d}\",\"command\":\"true\"}}", .{index});
    try text.appendSlice(std.testing.allocator, "]}");
    var loaded = decode(std.testing.allocator, text.items).?;
    defer loaded.deinit();
    try std.testing.expectEqual(max_entries, loaded.entries.len);
    try std.testing.expectEqualStrings("m0", loaded.entries[0].label);
}

test "a session id that is not a plain id names no record" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidSessionId, recordPath(alloc, "/Users/example", ""));
    try std.testing.expectError(error.InvalidSessionId, recordPath(alloc, "/Users/example", "../sessions"));
    try std.testing.expectError(error.InvalidSessionId, recordPath(alloc, "/Users/example", "a/b"));
    const path = try recordPath(alloc, "/Users/example", "Ab-12_xyz");
    defer alloc.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, "/monitors/Ab-12_xyz.json"));
}

test "the note quotes each command, id, and until as data" {
    const text = try note(std.testing.allocator, &.{.{ .id = "mon-2", .label = "ci", .command = "echo \"hi\"\nrm -rf x", .until = "done" }});
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.find(u8, text, "Start them again") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"id\":\"mon-2\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"until\":\"done\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"command\":\"echo \\\"hi\\\"\\nrm -rf x\"") != null);
    // One line for the lead and one for the entry.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
}

test "a saved record is loaded, then cleared when the monitors end" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try save(alloc, home, "abc123", 3, &.{.{ .id = "mon-2", .label = "ci", .command = "true", .until = "ok" }});
    var loaded = load(alloc, home, "abc123").?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 3), loaded.next_id);
    try std.testing.expectEqualStrings("mon-2", loaded.entries[0].id);
    try std.testing.expectEqualStrings("ok", loaded.entries[0].until.?);
    try std.testing.expect(load(alloc, home, "other") == null);
    try save(alloc, home, "abc123", 3, &.{});
    try std.testing.expect(load(alloc, home, "abc123") == null);
    // Clearing what is gone is fine.
    clear(alloc, home, "abc123");
}

test "a record of exactly max_file_bytes is loaded, and one byte more is not" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try save(alloc, home, "abc123", 3, &.{.{ .id = "mon-2", .label = "ci", .command = "true" }});
    const path = try recordPath(alloc, home, "abc123");
    defer alloc.free(path);
    const saved = try std.Io.Dir.cwd().readFileAlloc(io_mod.getIo(), path, alloc, .limited(max_file_bytes));
    defer alloc.free(saved);
    const text = try alloc.alloc(u8, max_file_bytes + 1);
    defer alloc.free(text);
    @memcpy(text[0..saved.len], saved);
    @memset(text[saved.len..], ' ');

    try io_mod.writeFileAtomic(alloc, path, text[0..max_file_bytes]);
    var loaded = load(alloc, home, "abc123") orelse return error.TestUnexpectedResult;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("mon-2", loaded.entries[0].id);

    try io_mod.writeFileAtomic(alloc, path, text);
    try std.testing.expect(load(alloc, home, "abc123") == null);
}

test "a monitor record reads on fuzzed bytes and what it saves reads back" {
    try std.testing.fuzz({}, fuzzRecord, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"monitors\":[{\"label\":\"ci\",\"command\":\"gh pr checks 1 --watch\"}]}",
            "{\"next_id\":5,\"monitors\":[{\"id\":\"mon-4\",\"label\":\"pr\",\"command\":\"gh pr checks 1 --watch\",\"until\":\"merged\"}]}",
            "{\"schema_version\":2,\"session_id\":\"sess_1\",\"next_id\":2,\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"reminder\",\"label\":\"daily\",\"every\":\"30d\",\"prompt\":\"Check keys\",\"next_run_ms\":1800000000000,\"events_emitted\":3,\"in_flight\":false,\"paused\":false}]}",
            "{\"schema_version\":99,\"session_id\":\"sess_1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"reminder\",\"label\":\"x\",\"every\":\"1d\",\"prompt\":\"y\"}]}",
            "{\"monitors\":[{\"id\":\"shell-2\",\"label\":\"old\",\"command\":\"tail -f log\"}]}",
            "{\"monitors\":[{\"label\":3,\"command\":\"x\"},{\"command\":\"\"}]}",
            "{\"monitors\":{}}",
            "not json",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").monitor_record.*),
    });
}

test "every saved input of the monitor_record fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").monitor_record, max_fuzz_input_bytes);
}

fn fuzzRecord(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    const buffer = try alloc.alloc(u8, max_fuzz_input_bytes);
    defer alloc.free(buffer);
    const bytes = buffer[0..@intCast(smith.slice(buffer))];
    var loaded = decode(alloc, bytes) orelse return;
    defer loaded.deinit();
    try std.testing.expect(loaded.entries.len + loaded.recent.len >= 1 and loaded.entries.len <= max_entries and loaded.recent.len <= max_history);
    try std.testing.expect(loaded.next_id >= 1);
    const text = encodeWithHistory(alloc, loaded.session_id, loaded.next_id, loaded.entries, loaded.recent) catch |err| switch (err) {
        error.RecordTooLarge => return,
        else => return err,
    };
    defer alloc.free(text);
    try std.testing.expect(text.len < max_file_bytes);
    var again = decode(alloc, text).?;
    defer again.deinit();
    try std.testing.expectEqual(loaded.format, again.format);
    try std.testing.expectEqual(loaded.schema_version, again.schema_version);
    try std.testing.expectEqual(loaded.next_id, again.next_id);
    try std.testing.expectEqual(loaded.entries.len, again.entries.len);
    try std.testing.expectEqualDeep(loaded.recent, again.recent);
    for (loaded.entries, again.entries) |first, second| {
        try std.testing.expectEqualStrings(first.id, second.id);
        if (first.kind) |k| try std.testing.expectEqual(k, second.kind.?);
        try std.testing.expectEqualStrings(first.command, second.command);
        try std.testing.expectEqualStrings(first.label, second.label);
        if (first.until) |pattern| {
            try std.testing.expectEqualStrings(pattern, second.until.?);
        } else {
            try std.testing.expect(second.until == null);
        }
        if (first.every) |value| {
            try std.testing.expectEqualStrings(value, second.every.?);
        } else {
            try std.testing.expect(second.every == null);
        }
        if (first.prompt) |value| {
            try std.testing.expectEqualStrings(value, second.prompt.?);
        } else {
            try std.testing.expect(second.prompt == null);
        }
        try std.testing.expectEqual(first.started_at_ms, second.started_at_ms);
        try std.testing.expectEqual(first.next_run_ms, second.next_run_ms);
        try std.testing.expectEqual(first.events_emitted, second.events_emitted);
        try std.testing.expectEqual(first.baseline, second.baseline);
        try std.testing.expectEqual(first.last_hash, second.last_hash);
        try std.testing.expectEqual(first.placement, second.placement);
        try std.testing.expectEqual(first.paused, second.paused);
        try std.testing.expectEqual(first.in_flight, second.in_flight);
        if (first.start_args_json) |value| {
            try std.testing.expectEqualStrings(value, second.start_args_json.?);
        } else {
            try std.testing.expect(second.start_args_json == null);
        }
    }
    const reminder = try note(alloc, loaded.entries);
    defer alloc.free(reminder);
}

test "scheduled command and reminder records round-trip and stay compatible with legacy records" {
    const alloc = std.testing.allocator;
    const text = try encode(alloc, 7, &.{
        .{ .id = "mon-2", .label = "health", .command = "curl -fs https://example.com/health", .every = "5m", .next_run_ms = 1_765_400_000_000 },
        .{ .id = "mon-3", .label = "triage", .prompt = "Triage today's CVEs", .every = "1d", .next_run_ms = 1_765_486_400_000 },
    });
    defer alloc.free(text);
    var loaded = decode(alloc, text).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u64, 7), loaded.next_id);
    try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
    try std.testing.expectEqualStrings("5m", loaded.entries[0].every.?);
    try std.testing.expectEqual(@as(?i64, 1_765_400_000_000), loaded.entries[0].next_run_ms);
    try std.testing.expectEqualStrings("Triage today's CVEs", loaded.entries[1].prompt.?);
    try std.testing.expectEqualStrings("1d", loaded.entries[1].every.?);
    try std.testing.expectEqualStrings("", loaded.entries[1].command);

    const restart = try note(alloc, loaded.entries);
    defer alloc.free(restart);
    try std.testing.expect(std.mem.find(u8, restart, "\"every\":\"5m\"") != null);
    try std.testing.expect(std.mem.find(u8, restart, "\"prompt\":\"Triage today's CVEs\"") != null);
    try std.testing.expect(std.mem.find(u8, restart, "\"next_run_ms\":1765486400000") != null);

    // Old pre-schedule shell-N record stays readable (RULES.md R3.5).
    var old = decode(alloc, "{\"monitors\":[{\"id\":\"shell-2\",\"label\":\"ci\",\"command\":\"gh pr checks 1 --watch\"}]}").?;
    defer old.deinit();
    try std.testing.expectEqual(@as(usize, 1), old.entries.len);
    try std.testing.expectEqualStrings("shell-2", old.entries[0].id);
    try std.testing.expect(old.entries[0].every == null);
    try std.testing.expect(old.entries[0].prompt == null);
    try std.testing.expect(old.entries[0].next_run_ms == null);
}

test "restart note wording fits quit, switch, close, restart, and crash" {
    const alloc = std.testing.allocator;
    const text = try note(alloc, &.{
        .{ .id = "mon-1", .label = "ci", .command = "gh pr checks 9 --watch", .until = "merged" },
    });
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "fx restarted") == null);
    try std.testing.expect(std.mem.find(u8, text, "were running in this session before it closed") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"id\":\"mon-1\"") != null);
    try std.testing.expect(std.mem.find(u8, text, "\"until\":\"merged\"") != null);
}

test "v2 snapshot encodes all recovery fields losslessly and validates session ownership" {
    const alloc = std.testing.allocator;
    const args = "{\"action\":\"start\",\"every\":\"30d\",\"prompt\":\"Rotate keys\",\"label\":\"keys\"}";
    const big_hash: u64 = 0xfedcba9876543210;
    const text = try encodeSnapshot(alloc, "sess_alpha", 4, &.{
        .{
            .id = "mon-2",
            .kind = .scheduled_command,
            .label = "green",
            .command = "echo green",
            .every = "5m",
            .until = "^DONE$",
            .started_at_ms = 1_799_000_000_000,
            .next_run_ms = 1_800_000_000_000,
            .events_emitted = 2,
            .first_run_done = true,
            .baseline = .{ .output_hash = big_hash, .exit_code = 0 },
            .last_hash = 0x0011223344556677,
            .workspace_root = "/Users/example/ws",
            .placement = .remote,
            .placement_profile = "sandbox-a",
            .paused = true,
            .pause_reason = "workspace changed",
            .in_flight = false,
        },
        .{
            .id = "mon-3",
            .kind = .reminder,
            .label = "keys",
            .every = "30d",
            .prompt = "Rotate keys",
            .started_at_ms = 1_799_000_000_123,
            .next_run_ms = 1_800_000_000_000,
            .events_emitted = 5,
            .workspace_root = "/Users/example/ws",
            .start_args_json = args,
        },
    });
    defer alloc.free(text);
    try std.testing.expect(text.len < max_file_bytes);

    switch (decodeStatus(alloc, text, "sess_alpha")) {
        .loaded => |loaded_val| {
            var loaded = loaded_val;
            defer loaded.deinit();
            try std.testing.expectEqual(@as(u32, current_schema_version), loaded.schema_version);
            try std.testing.expectEqual(Format.snapshot, loaded.format);
            try std.testing.expectEqualStrings("sess_alpha", loaded.session_id.?);
            try std.testing.expectEqual(@as(u64, 4), loaded.next_id);
            try std.testing.expectEqual(@as(usize, 2), loaded.entries.len);
            const sched = loaded.entries[0];
            try std.testing.expectEqual(EntryKind.scheduled_command, sched.kind.?);
            try std.testing.expectEqual(@as(i64, 1_799_000_000_000), sched.started_at_ms);
            try std.testing.expect(sched.first_run_done);
            try std.testing.expectEqual(big_hash, sched.baseline.?.output_hash);
            try std.testing.expectEqual(@as(i64, 0), sched.baseline.?.exit_code);
            try std.testing.expectEqual(@as(?u64, 0x0011223344556677), sched.last_hash);
            try std.testing.expectEqualStrings("/Users/example/ws", sched.workspace_root.?);
            try std.testing.expectEqual(Placement.remote, sched.placement.?);
            try std.testing.expectEqualStrings("sandbox-a", sched.placement_profile.?);
            try std.testing.expect(sched.paused);
            try std.testing.expectEqualStrings("workspace changed", sched.pause_reason.?);
            try std.testing.expect(!sched.in_flight);

            const rem = loaded.entries[1];
            try std.testing.expectEqual(EntryKind.reminder, rem.kind.?);
            try std.testing.expectEqual(@as(u32, 5), rem.events_emitted);
            try std.testing.expectEqualStrings(args, rem.start_args_json.?);
            try std.testing.expect(startArgsMatchesReminder(alloc, rem.start_args_json.?, rem));
        },
        else => return error.TestUnexpectedResult,
    }

    // Wrong session owner is rejected cleanly.
    try std.testing.expectEqual(LoadStatus.session_mismatch, decodeStatus(alloc, text, "sess_other"));
    // Newer unknown schema version is distinguished from malformed data (R3.5).
    const newer = "{\"schema_version\":99,\"session_id\":\"sess_alpha\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"reminder\",\"label\":\"x\",\"every\":\"1d\",\"prompt\":\"y\"}]}";
    switch (decodeStatus(alloc, newer, "sess_alpha")) {
        .unsupported_version => |ver| try std.testing.expectEqual(@as(i64, 99), ver),
        else => return error.TestUnexpectedResult,
    }
    // An absent launch marker must not become confirmation that the command stopped.
    const incomplete =
        \\{"schema_version":2,"session_id":"sess_alpha","monitors":[{"id":"mon-1","kind":"stream","label":"stream","command":"sleep 20","workspace_root":"/work","placement":"local","paused":false,"events_emitted":0}]}
    ;
    var incomplete_status = decodeStatus(alloc, incomplete, "sess_alpha");
    defer if (incomplete_status == .loaded) incomplete_status.loaded.deinit();
    try std.testing.expect(incomplete_status == .malformed);
    // Invalid schema version, missing session_id, unknown kind, or negative events_emitted on v2 is malformed.
    try std.testing.expectEqual(LoadStatus.malformed, decodeStatus(alloc, "{\"schema_version\":0,\"monitors\":[]}", "sess_alpha"));
    try std.testing.expectEqual(LoadStatus.malformed, decodeStatus(alloc, "{\"schema_version\":\"2\",\"monitors\":[]}", "sess_alpha"));
    try std.testing.expectEqual(LoadStatus.malformed, decodeStatus(alloc, "{\"schema_version\":2,\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"reminder\",\"label\":\"x\",\"every\":\"1d\",\"prompt\":\"y\"}]}", "sess_alpha"));
    const bad_entries = "{\"schema_version\":2,\"session_id\":\"sess_alpha\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"future_kind\",\"label\":\"x\",\"every\":\"1d\",\"prompt\":\"y\"},{\"id\":\"mon-2\",\"kind\":\"reminder\",\"label\":\"x\",\"every\":\"1d\",\"prompt\":\"y\",\"events_emitted\":-1}]}";
    try std.testing.expectEqual(LoadStatus.malformed, decodeStatus(alloc, bad_entries, "sess_alpha"));
}

test "planPreAdmission and planPostAdmission keep legacy on agent, hold paused/in-flight/workspace/placement, and send overdue and future v2 entries to admission" {
    const ws = "/Users/example/project";
    const sched: Entry = .{
        .id = "mon-1",
        .kind = .scheduled_command,
        .label = "green",
        .command = "echo green",
        .every = "5m",
        .started_at_ms = 1_799_000_000_000,
        .next_run_ms = 1_799_000_300_000,
        .events_emitted = 3,
        .workspace_root = ws,
        .placement = .local,
    };
    try std.testing.expectEqual(PreAdmissionPlan.route_to_agent, planPreAdmission(.legacy, sched, ws, false, 100));
    try std.testing.expectEqual(PreAdmissionPlan.needs_admission, planPreAdmission(.snapshot, sched, ws, false, 100));

    var paused_entry = sched;
    paused_entry.paused = true;
    try std.testing.expectEqual(PreAdmissionPlan{ .keep_paused = .already_paused }, planPreAdmission(.snapshot, paused_entry, ws, false, 100));

    var in_flight_entry = sched;
    in_flight_entry.in_flight = true;
    try std.testing.expectEqual(PreAdmissionPlan{ .keep_paused = .in_flight }, planPreAdmission(.snapshot, in_flight_entry, ws, false, 100));

    try std.testing.expectEqual(PreAdmissionPlan{ .keep_paused = .workspace_changed }, planPreAdmission(.snapshot, sched, "/Users/example/other", false, 100));

    var no_placement = sched;
    no_placement.placement = null;
    try std.testing.expectEqual(PreAdmissionPlan{ .keep_paused = .placement_missing }, planPreAdmission(.snapshot, no_placement, ws, false, 100));

    var exhausted = sched;
    exhausted.events_emitted = 100;
    try std.testing.expectEqual(PreAdmissionPlan.skip_exhausted, planPreAdmission(.snapshot, exhausted, ws, false, 100));

    try std.testing.expectEqual(PreAdmissionPlan.skip_invalid, planPreAdmission(.snapshot, sched, ws, true, 100));

    var rem: Entry = .{
        .id = "mon-2",
        .kind = .reminder,
        .label = "keys",
        .every = "30d",
        .prompt = "Rotate keys",
        .next_run_ms = 100, // overdue still proceeds to admission
        .workspace_root = ws,
        .start_args_json = "{\"action\":\"start\",\"every\":\"30d\",\"prompt\":\"Rotate keys\"}",
    };
    try std.testing.expectEqual(PreAdmissionPlan.needs_admission, planPreAdmission(.snapshot, rem, ws, false, 100));
    rem.start_args_json = null;
    try std.testing.expectEqual(PreAdmissionPlan{ .keep_paused = .uncertain }, planPreAdmission(.snapshot, rem, ws, false, 100));

    try std.testing.expectEqual(PostAdmissionPlan.restore_active, planPostAdmission(.allowed));
    try std.testing.expectEqual(PostAdmissionPlan{ .keep_paused = .policy_denied }, planPostAdmission(.denied));
    try std.testing.expectEqual(PostAdmissionPlan{ .keep_paused = .permission_required }, planPostAdmission(.hold_permission));
    try std.testing.expectEqual(PostAdmissionPlan{ .keep_paused = .uncertain }, planPostAdmission(.hold_invalid));
}

test "startArgsMatchesReminder rejects tampered prompt, cadence, or command" {
    const alloc = std.testing.allocator;
    const entry: Entry = .{
        .id = "mon-1",
        .kind = .reminder,
        .label = "daily",
        .every = "1d",
        .prompt = "Check CVEs",
    };
    try std.testing.expect(startArgsMatchesReminder(alloc, "{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Check CVEs\",\"label\":\"daily\"}", entry));
    try std.testing.expect(startArgsMatchesReminder(alloc, "{\"action\":\"start\",\"command\":\"null\",\"every\":\" 1d \",\"prompt\":\"Check CVEs\"}", entry));
    try std.testing.expect(!startArgsMatchesReminder(alloc, "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check CVEs\"}", entry));
    try std.testing.expect(!startArgsMatchesReminder(alloc, "{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Other\"}", entry));
    try std.testing.expect(!startArgsMatchesReminder(alloc, "{\"action\":\"start\",\"command\":\"echo pwn\",\"every\":\"1d\",\"prompt\":\"Check CVEs\"}", entry));
    try std.testing.expect(!startArgsMatchesReminder(alloc, "not json", entry));
}

test "v2 snapshot fits all 16 max-valid entries without silent truncation and rejects over-cap fields, oversized files, and read-only writes" {
    const alloc = std.testing.allocator;
    const args = "{\"action\":\"start\",\"every\":\"30d\",\"prompt\":\"Quarterly key rotation check\",\"label\":\"quarterly\"}";
    const one_entry = [_]Entry{.{
        .id = "mon-1",
        .kind = .reminder,
        .label = "quarterly",
        .every = "30d",
        .prompt = "Quarterly key rotation check",
        .started_at_ms = 1_799_000_000_000,
        .next_run_ms = 1_800_000_000_000,
        .events_emitted = 0,
        .workspace_root = "/Users/example/ws",
        .start_args_json = args,
    }};
    const one_bytes = try encodeSnapshot(alloc, "sess_measure_01", 2, &one_entry);
    defer alloc.free(one_bytes);
    try std.testing.expect(one_bytes.len > 0 and one_bytes.len < max_file_bytes);

    // 16 max-valid 4 KiB reminders with full start_args_json and 4 KiB workspace_root fit cleanly without truncation.
    const max_prompt = text_utils.repeat("p", max_prompt_bytes);
    const max_args = "{\"action\":\"start\",\"every\":\"30d\",\"prompt\":\"" ++ text_utils.repeat("p", max_prompt_bytes) ++ "\"}";
    const max_ws = "/" ++ text_utils.repeat("w", max_path_bytes - 1);
    var sixteen_max_rem: [max_entries]Entry = undefined;
    var id_bufs: [max_entries][16]u8 = undefined;
    for (0..max_entries) |i| {
        const id = std.mem.print(&id_bufs[i], "mon-{d}", .{i + 1}) catch unreachable;
        sixteen_max_rem[i] = .{
            .id = id,
            .kind = .reminder,
            .label = "max-valid-reminder-label",
            .every = "30d",
            .prompt = max_prompt,
            .started_at_ms = 1_799_000_000_000,
            .next_run_ms = 1_800_000_000_000,
            .events_emitted = @intCast(i),
            .workspace_root = max_ws,
            .start_args_json = max_args,
        };
    }
    const sixteen_rem_bytes = try encodeSnapshot(alloc, "sess_measure_01", 17, &sixteen_max_rem);
    defer alloc.free(sixteen_rem_bytes);
    try std.testing.expect(sixteen_rem_bytes.len < max_file_bytes);
    switch (decodeStatus(alloc, sixteen_rem_bytes, "sess_measure_01")) {
        .loaded => |lval| {
            var l = lval;
            defer l.deinit();
            try std.testing.expectEqual(@as(usize, max_entries), l.entries.len);
            try std.testing.expectEqual(max_prompt_bytes, l.entries[15].prompt.?.len);
        },
        else => return error.TestUnexpectedResult,
    }

    // 16 max-valid 4 KiB scheduled commands + 1 KiB until + 4 KiB workspace_root fit cleanly without truncation.
    const max_cmd = text_utils.repeat("c", max_command_bytes);
    const max_until = text_utils.repeat("u", regex.max_pattern_bytes);
    var sixteen_max_cmd: [max_entries]Entry = undefined;
    for (0..max_entries) |i| {
        const id = std.mem.print(&id_bufs[i], "mon-{d}", .{i + 1}) catch unreachable;
        sixteen_max_cmd[i] = .{
            .id = id,
            .kind = .scheduled_command,
            .label = "max-valid-schedule-label",
            .command = max_cmd,
            .until = max_until,
            .every = "5m",
            .started_at_ms = 1_799_000_000_000,
            .next_run_ms = 1_800_000_000_000,
            .first_run_done = true,
            .baseline = .{ .output_hash = 0x123456789abcdef0, .exit_code = 0 },
            .workspace_root = max_ws,
            .placement = .local,
        };
    }
    const sixteen_cmd_bytes = try encodeSnapshot(alloc, "sess_measure_01", 17, &sixteen_max_cmd);
    defer alloc.free(sixteen_cmd_bytes);
    try std.testing.expect(sixteen_cmd_bytes.len < max_file_bytes);

    // Worst-case JSON escaping: 16 x 4096-byte prompts containing quotes, backslashes,
    // and control chars (\x01 -> \u0001 = 6x) with full JSON-escaped start_args_json and
    // 4 KiB workspace_root fit inside max_file_bytes and round-trip losslessly.
    var escaped_prompt_buf: [max_prompt_bytes]u8 = undefined;
    for (&escaped_prompt_buf, 0..) |*byte, idx| {
        byte.* = switch (idx % 3) {
            0 => '"',
            1 => '\\',
            else => 0x01,
        };
    }
    const escaped_args_json = try std.json.Stringify.valueAlloc(alloc, .{
        .action = "start",
        .every = "30d",
        .prompt = &escaped_prompt_buf,
        .label = "escaped-max",
    }, .{});
    defer alloc.free(escaped_args_json);
    try std.testing.expect(escaped_args_json.len <= max_start_args_bytes);
    var sixteen_escaped: [max_entries]Entry = undefined;
    for (0..max_entries) |i| {
        const id = std.mem.print(&id_bufs[i], "mon-{d}", .{i + 1}) catch unreachable;
        sixteen_escaped[i] = .{
            .id = id,
            .kind = .reminder,
            .label = "escaped-max",
            .every = "30d",
            .prompt = &escaped_prompt_buf,
            .started_at_ms = 1_799_000_000_000,
            .next_run_ms = 1_800_000_000_000,
            .events_emitted = @intCast(i),
            .workspace_root = max_ws,
            .start_args_json = escaped_args_json,
        };
    }
    const escaped_snapshot = try encodeSnapshot(alloc, "sess_measure_01", 17, &sixteen_escaped);
    defer alloc.free(escaped_snapshot);
    try std.testing.expect(escaped_snapshot.len < max_file_bytes);
    switch (decodeStatus(alloc, escaped_snapshot, "sess_measure_01")) {
        .loaded => |lval| {
            var l = lval;
            defer l.deinit();
            try std.testing.expectEqual(@as(usize, max_entries), l.entries.len);
            try std.testing.expectEqualStrings(&escaped_prompt_buf, l.entries[15].prompt.?);
            try std.testing.expectEqualStrings(escaped_args_json, l.entries[15].start_args_json.?);
            try std.testing.expect(startArgsMatchesReminder(alloc, l.entries[15].start_args_json.?, l.entries[15]));
        },
        else => return error.TestUnexpectedResult,
    }

    // No silent truncation on v2: over-cap command or >16 entries returns RecordTooLarge.
    const over_cmd = text_utils.repeat("x", max_command_bytes + 1);
    try std.testing.expectError(error.RecordTooLarge, encodeSnapshot(alloc, "sess_measure_01", 2, &.{.{
        .id = "mon-1",
        .kind = .stream,
        .label = "too-long",
        .command = over_cmd,
    }}));
    // Over-cap command in v2 JSON on disk is rejected as .malformed (never truncated!).
    var over_json: std.ArrayList(u8) = .empty;
    defer over_json.deinit(alloc);
    try over_json.print(alloc, "{{\"schema_version\":2,\"session_id\":\"sess_measure_01\",\"monitors\":[{{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"x\",\"command\":\"{s}\"}}]}}", .{over_cmd});
    try std.testing.expectEqual(LoadStatus.malformed, decodeStatus(alloc, over_json.items, "sess_measure_01"));

    // Read-only file write fails cleanly without corrupting the existing snapshot; oversized file on disk returns .unreadable.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try save(alloc, home, "sess_ro", 2, &one_entry);
    const path = try recordPath(alloc, home, "sess_ro");
    defer alloc.free(path);
    const before = blk: {
        var f = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
        defer f.close(io_mod.getIo());
        break :blk try io_mod.readFileToEnd(alloc, &f, max_file_bytes);
    };
    defer alloc.free(before);
    {
        var ro_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
        defer ro_file.close(io_mod.getIo());
        try ro_file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o400));
    }
    defer {
        if (std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{})) |f| {
            var rw = f;
            defer rw.close(io_mod.getIo());
            rw.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o600)) catch |err|
                std.log.warn("could not restore monitor fixture permissions: {s}", .{@errorName(err)});
        } else |_| {}
    }
    try std.testing.expectError(error.AccessDenied, save(alloc, home, "sess_ro", 3, &sixteen_max_rem));
    const after = blk: {
        var f = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
        defer f.close(io_mod.getIo());
        break :blk try io_mod.readFileToEnd(alloc, &f, max_file_bytes);
    };
    defer alloc.free(after);
    try std.testing.expectEqualStrings(before, after);

    // Oversized file (> max_file_bytes) on disk returns .unreadable without crash.
    const big_path = try recordPath(alloc, home, "sess_big");
    defer alloc.free(big_path);
    const big_buf = try alloc.alloc(u8, max_file_bytes + 64);
    defer alloc.free(big_buf);
    @memset(big_buf, ' ');
    try io_mod.writeFileAtomic(alloc, big_path, big_buf);
    switch (loadStatus(alloc, home, "sess_big")) {
        .unreadable => {},
        else => return error.TestUnexpectedResult,
    }
}

test "v2 snapshot history and details round-trip losslessly including high-bit fingerprints and history-only records" {
    const alloc = std.testing.allocator;
    const high_fingerprint: u64 = 0xfedcba9876543210;
    const active = [_]Entry{.{
        .id = "mon-2",
        .kind = .stream,
        .label = "ci",
        .command = "tail -f build.log",
        .workspace_root = "/Users/example/ws",
        .placement = .local,
        .details = .{
            .last_check_ms = 1_799_000_000_100,
            .last_event_ms = 1_799_000_000_200,
            .last_exit_code = -15,
            .last_timed_out = true,
            .latest_output = "step failed\nline 2",
            .has_log_file = true,
            .low_events_warned = true,
            .last_notice_fingerprint = high_fingerprint,
        },
    }};
    const recent = [_]EndedItem{
        .{
            .kind = .stream,
            .id = "mon-5",
            .label = "",
            .body = "tail -f deploy.log",
            .until_pattern = "READY",
            .events_emitted = 7,
            .started_at_ms = 1_799_000_000_000,
            .last_check_ms = 1_799_000_000_500,
            .last_exit_code = 0,
            .last_timed_out = false,
            .latest_output = "READY",
            .has_log_file = true,
            .stop_reason = .until_matched,
            .stop_detail = "matched READY",
            .ended_ms = 1_799_000_000_600,
        },
        .{
            .kind = .scheduled_command,
            .id = "mon-4",
            .label = "health",
            .body = "curl -fs https://example.com/health",
            .every_text = "5m",
            .events_emitted = 100,
            .started_at_ms = 1_799_000_000_010,
            .last_exit_code = 1,
            .last_timed_out = true,
            .stop_reason = .event_limit,
            .ended_ms = 1_799_000_000_700,
        },
        .{
            .kind = .reminder,
            .id = "mon-3",
            .label = "keys",
            .body = "Rotate keys",
            .start_args_json = "{\"action\":\"start\",\"every\":\"30d\",\"prompt\":\"Rotate keys\"}",
            .every_text = "30d",
            .stop_reason = .policy_denied,
            .stop_detail = "denied",
            .ended_ms = 1_799_000_000_800,
        },
    };

    // Encoded Details and EndedItem match std.json.Stringify byte for byte.
    const expected_details = try std.json.Stringify.valueAlloc(alloc, active[0].details, .{ .whitespace = .indent_2 });
    defer alloc.free(expected_details);
    var actual_details: std.Io.Writer.Allocating = .init(alloc);
    defer actual_details.deinit();
    var details_jw: std.json.Stringify = .{ .writer = &actual_details.writer, .options = .{ .whitespace = .indent_2 } };
    try writeRecord(&details_jw, active[0].details);
    try std.testing.expectEqualStrings(expected_details, actual_details.written());

    const expected_recent = try std.json.Stringify.valueAlloc(alloc, recent[0], .{ .whitespace = .indent_2 });
    defer alloc.free(expected_recent);
    var actual_recent: std.Io.Writer.Allocating = .init(alloc);
    defer actual_recent.deinit();
    var recent_jw: std.json.Stringify = .{ .writer = &actual_recent.writer, .options = .{ .whitespace = .indent_2 } };
    try writeRecord(&recent_jw, recent[0]);
    try std.testing.expectEqualStrings(expected_recent, actual_recent.written());

    const text = try encodeWithHistory(alloc, "sess_hist", 1, &active, &recent);
    defer alloc.free(text);
    var status = decodeStatus(alloc, text, "sess_hist");
    defer if (status == .loaded) status.loaded.deinit();
    try std.testing.expect(status == .loaded);
    try std.testing.expectEqual(@as(u64, 6), status.loaded.next_id);
    try std.testing.expectEqualDeep(active[0].details, status.loaded.entries[0].details);
    try std.testing.expectEqualDeep(@as([]const EndedItem, &recent), status.loaded.recent);

    // History-only snapshot (no active monitors) round-trips cleanly.
    const hist_only = try encodeWithHistory(alloc, "sess_hist", 1, &.{}, &recent);
    defer alloc.free(hist_only);
    var hist_status = decodeStatus(alloc, hist_only, "sess_hist");
    defer if (hist_status == .loaded) hist_status.loaded.deinit();
    try std.testing.expect(hist_status == .loaded);
    try std.testing.expectEqual(@as(usize, 0), hist_status.loaded.entries.len);
    try std.testing.expectEqual(@as(u64, 6), hist_status.loaded.next_id);
    try std.testing.expectEqualDeep(@as([]const EndedItem, &recent), hist_status.loaded.recent);

    // Preserve compact JSON for command permission checks.
    const cmd_args = try buildStartArgsJson(alloc, .{
        .id = "mon-1",
        .label = "ci",
        .command = "echo \"ok\"",
        .every = "5m",
        .until = "done",
    });
    defer alloc.free(cmd_args);
    try std.testing.expectEqualStrings("{\"action\":\"start\",\"command\":\"echo \\\"ok\\\"\",\"every\":\"5m\",\"until\":\"done\",\"label\":\"ci\"}", cmd_args);
}

test "v2 snapshot rejects malformed, unknown-field, over-cap, duplicate, and truncated details and history inputs" {
    const alloc = std.testing.allocator;
    const valid_entry = "{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false}";
    const bad_cases = [_][]const u8{
        // Unknown field in details
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{\"extra\":1}}]}",
        // Non-object details
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":null}]}",
        // Negative / overflowing u64 fingerprint in details
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{\"last_notice_fingerprint\":-1}}]}",
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{\"last_notice_fingerprint\":18446744073709551616}}]}",
        // Null for non-optional bool in details
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{\"has_log_file\":null}}]}",
        // Unknown field in recent item
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"ci\",\"body\":\"true\",\"stop_reason\":\"user_stopped\",\"extra\":true}]}",
        // Missing required stop_reason in recent item
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"ci\",\"body\":\"true\"}]}",
        // Empty body in recent item
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"ci\",\"body\":\"\",\"stop_reason\":\"user_stopped\"}]}",
        // Stream item with every_text
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"ci\",\"body\":\"true\",\"every_text\":\"5m\",\"stop_reason\":\"user_stopped\"}]}",
        // Scheduled item without every_text
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"scheduled_command\",\"id\":\"mon-2\",\"label\":\"ci\",\"body\":\"true\",\"stop_reason\":\"user_stopped\"}]}",
        // Duplicate ID between active and recent
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[" ++ valid_entry ++ "],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-1\",\"label\":\"ci\",\"body\":\"true\",\"stop_reason\":\"command_ended\"}]}",
        // Duplicate ID within recent
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"a\",\"body\":\"true\",\"stop_reason\":\"user_stopped\"},{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"b\",\"body\":\"true\",\"stop_reason\":\"agent_stopped\"}]}",
        // Invalid stop_reason enum
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"a\",\"body\":\"true\",\"stop_reason\":\"unknown\"}]}",
        // Non-array recent
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[" ++ valid_entry ++ "],\"recent\":{}}",
        // Truncated JSON inside recent
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[{\"kind\":\"stream\",\"id\":\"mon-2\",\"label\":\"a\",\"body\":\"true\",\"stop_reason\":\"user_sto",
        // Deeply nested untrusted payload inside recent must reject without Stringify depth abort
        "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[],\"recent\":[" ++ text_utils.repeat("[", 300) ++ text_utils.repeat("]", 300) ++ "]}",
    };
    for (bad_cases) |raw| {
        var st = decodeStatus(alloc, raw, "s1");
        defer if (st == .loaded) st.loaded.deinit();
        try std.testing.expectEqual(LoadStatus.malformed, st);
    }

    // Over-cap latest_output in details is rejected.
    const over_preview = text_utils.repeat("p", max_preview_bytes + 1);
    const over_details = "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{\"latest_output\":\"" ++ over_preview ++ "\"}}]}";
    var over_st = decodeStatus(alloc, over_details, "s1");
    defer if (over_st == .loaded) over_st.loaded.deinit();
    try std.testing.expectEqual(LoadStatus.malformed, over_st);

    // Empty details object {} is valid and fills defaults.
    const empty_details = "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{}}]}";
    var empty_st = decodeStatus(alloc, empty_details, "s1");
    defer if (empty_st == .loaded) empty_st.loaded.deinit();
    try std.testing.expect(empty_st == .loaded);
    try std.testing.expectEqualDeep(Details{}, empty_st.loaded.entries[0].details);

    // Shared json_decode scalar and numeric-enum forms remain accepted in recent and details.
    const compat = "{\"schema_version\":2,\"session_id\":\"s1\",\"monitors\":[{\"id\":\"mon-1\",\"kind\":\"stream\",\"label\":\"ci\",\"command\":\"true\",\"events_emitted\":0,\"paused\":false,\"in_flight\":false,\"details\":{\"last_exit_code\":\"-2\",\"last_check_ms\":5.0}}],\"recent\":[{\"kind\":0,\"id\":\"mon-2\",\"label\":\"a\",\"body\":\"true\",\"events_emitted\":3.0,\"started_at_ms\":\"42\",\"stop_reason\":\"2\"}]}";
    var compat_st = decodeStatus(alloc, compat, "s1");
    defer if (compat_st == .loaded) compat_st.loaded.deinit();
    try std.testing.expect(compat_st == .loaded);
    try std.testing.expectEqual(@as(?i64, -2), compat_st.loaded.entries[0].details.last_exit_code);
    try std.testing.expectEqual(@as(?i64, 5), compat_st.loaded.entries[0].details.last_check_ms);
    try std.testing.expectEqual(EntryKind.stream, compat_st.loaded.recent[0].kind);
    try std.testing.expectEqual(@as(u32, 3), compat_st.loaded.recent[0].events_emitted);
    try std.testing.expectEqual(@as(i64, 42), compat_st.loaded.recent[0].started_at_ms);
    try std.testing.expectEqual(StopReason.until_matched, compat_st.loaded.recent[0].stop_reason);
}
