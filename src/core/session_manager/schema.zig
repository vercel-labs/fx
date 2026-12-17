//! The line envelope owned by the manager.
//!
//! Every line starts with the same header, in this exact order:
//!   {"v":1,"seq":7,"ts":1727400000000,"kind":"turn_committed"
//! Kind fields follow, then `,"crc":"........"}` and a newline (log.zig).
//! Because the manager writes the header in one canonical form, it is parsed
//! positionally: no JSON parser runs on the hot path.

const std = @import("std");
const testing_allocator = @import("testing_allocator.zig");
const testing_corpus = @import("testing_corpus.zig");

/// The newest format version this manager reads. A line with a newer `v`
/// makes the session read-only.
///
/// 1: the first format, the one every line is written with.
/// 2: development builds wrote it for a while, from the first compaction
///    that kept a turn in progress whose text only the compactor's part
///    records hold (`OpenTurn.last_part`). Its lines mean what lines of 1
///    mean. fx reads them and never writes them, because a released fx that
///    knows only 1 refuses a session whose last lines have 2 (R3.5).
pub const version: u32 = 2;

/// The version of every line this manager writes, so every released fx
/// reads every session (R3.5). An older fx that compacts a turn whose text
/// only part records hold saves a record that says it is partial
/// (`checkpoint.open_turn_marker`); the log keeps the whole turn. A session
/// whose last lines have 2 opens in an older fx again once two lines of 1
/// follow them, since an open checks only the last two lines (`log.zig`
/// `inspectTail`).
pub const first_version: u32 = 1;

/// Every kind the manager knows. The manager owns this set; fx content
/// lives inside `data` and `value` fields and is never interpreted here.
pub const Kind = enum {
    session_created,
    turn_started,
    item,
    compacted,
    turn_committed,
    turn_interrupted,
    set,
    child_spawned,
    child_finished,
    snapshot,
    closed,
    input_accepted,
    input_delivered,
    input_withdrawn,
    /// The person cancelled the open turn; it stays open until its own end,
    /// and a reopen or a close ends it as cancelled (D108).
    turn_cancelling,
};

pub const Header = struct {
    v: u32,
    seq: u64,
    ts_ms: u64,
    /// Borrowed from the line.
    kind_name: []const u8,
    /// Null when this version does not know the kind; the fold skips it.
    kind: ?Kind,
    /// Bytes of the line taken by the header, through the kind's closing quote.
    len: usize,
};

const HeaderError = error{BadHeader};

const max_kind_name_bytes = 32;

/// Appends the canonical header for one line.
pub fn appendHeader(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    v: u32,
    seq: u64,
    ts_ms: u64,
    kind: Kind,
) error{OutOfMemory}!void {
    std.debug.assert(v >= first_version and v <= version);
    try out.print(gpa, "{{\"v\":{d},\"seq\":{d},\"ts\":{d},\"kind\":\"{s}\"", .{
        v, seq, ts_ms, @tagName(kind),
    });
}

/// The largest seq a line may hold, and the largest turn number. One below
/// the top of `u64`, so the next value always exists. Readers refuse a larger
/// one, and writers never write one, so what fx writes it can read (R3.1).
pub const max_seq: u64 = std.math.maxInt(u64) - 1;
pub const max_turn: u64 = std.math.maxInt(u64) - 1;

/// Parses the header at the start of `line`. Strict: the exact field order,
/// decimal numbers without leading zeros, `v` and `seq` at least 1, `seq`
/// at most `max_seq`, and a kind name of 1 to 32 lowercase letters or
/// underscores.
pub fn parseHeader(line: []const u8) HeaderError!Header {
    var p: Cursor = .{ .bytes = line };
    try p.literal("{\"v\":");
    const v = try p.uint(u32);
    try p.literal(",\"seq\":");
    const seq = try p.uint(u64);
    try p.literal(",\"ts\":");
    const ts_ms = try p.uint(u64);
    try p.literal(",\"kind\":\"");
    const name_start = p.at;
    while (p.at < line.len and isKindChar(line[p.at])) p.at += 1;
    const name = line[name_start..p.at];
    try p.literal("\"");
    if (v == 0 or seq == 0 or seq > max_seq) return error.BadHeader;
    if (name.len == 0 or name.len > max_kind_name_bytes) return error.BadHeader;
    return .{
        .v = v,
        .seq = seq,
        .ts_ms = ts_ms,
        .kind_name = name,
        .kind = std.meta.stringToEnum(Kind, name),
        .len = p.at,
    };
}

fn isKindChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or c == '_';
}

// ---------------------------------------------------------------------------
// Kind fields: the bytes between `kind` and `crc`

pub const Role = enum { root, child };
pub const Host = enum { app, ask, acp, sdk, child };
/// Hosts end a turn with `cancel` or `failed` (D21); the manager writes
/// `closed` on close and `crash` on reopen.
pub const Reason = enum { cancel, failed, closed, crash };
/// How a child's work item ended (D22). Hosts never write `lost`.
pub const Outcome = enum { ok, failed, cancelled, interrupted, lost };
/// `language` is the conversation language fx keeps per session, a JSON
/// string such as `"es"` or `"und-Latn"` (D18); the index lists it.
/// `client_prompt` (a JSON string) is an ACP client's setting, and
/// `tool_identities` the MCP tools a session called, which ACP and the
/// terminal both write (D46). `moved_files` records a session moved off fx's
/// side folder: its value names the blob that maps old handles to blobs,
/// and its line lists every moved blob (D47). `compaction_records` names
/// the blob that maps fx's compactor record names to blobs, and its line
/// lists the map and the records it adds (D50). `v1_source` is fx's record
/// of the v1 session a converted one was copied from (D60).
pub const SetKey = enum { prefs, title, permissions, usage, workspace, language, client_prompt, tool_identities, moved_files, compaction_records, v1_source };

pub const ForkOrigin = struct { id: []const u8, seq: u64 };

/// The fields of one line, by kind. Slices are borrowed. `data`, `value`
/// and `state` are raw JSON, stored and returned byte for byte.
pub const Body = union(Kind) {
    session_created: Created,
    turn_started: Turn,
    item: Piece,
    compacted: Compacted,
    turn_committed: Turn,
    turn_interrupted: Interrupted,
    set: Setting,
    child_spawned: WorkItem,
    child_finished: Finished,
    snapshot: Snapshot,
    closed: void,
    input_accepted: InputAccepted,
    input_delivered: InputRef,
    input_withdrawn: InputRef,
    turn_cancelling: Turn,

    pub const InputAcceptedImage = struct {
        id: u64,
        path: []const u8,
        media_type: []const u8,
        snapshot_path: []const u8,
        snapshot_sha256: []const u8,
    };

    /// A subagent mention the person picked in the prompt: the agent's id,
    /// its name, how it relates to the session's agent (`child`, `sibling`,
    /// or `parent`), and where its `@name` starts in `text`. Read back only
    /// to bind the same text again; never interpreted here.
    pub const InputAcceptedMention = struct {
        id: []const u8,
        name: []const u8,
        relation: []const u8,
        at: u64,
    };

    pub const InputAccepted = struct {
        id: u64,
        text: []const u8,
        blobs: []const []const u8 = &.{},
        images: []const InputAcceptedImage = &.{},
        /// Optional, added after `images`. An older fx ignores it and reads
        /// the prompt as plain text, as before (R3.5).
        mentions: []const InputAcceptedMention = &.{},
    };
    pub const InputRef = struct { id: u64 };

    pub const Created = struct {
        id: []const u8,
        workspace: []const u8,
        role: Role,
        host: Host,
        parent: ?[]const u8 = null,
        forked_from: ?ForkOrigin = null,
    };
    const Turn = struct { turn: u64 };
    pub const Piece = struct {
        turn: u64,
        /// fx's name for the piece (`steering`, `tool_call`, ...); checked
        /// by `validItemType`, never interpreted (D17).
        type: []const u8,
        data: []const u8,
        /// Hashes of the blobs this piece refers to; each exists before the line.
        blobs: []const []const u8 = &.{},
    };
    const Compacted = struct { turn: ?u64, data: []const u8 };
    pub const Interrupted = struct { turn: u64, reason: Reason };
    pub const Setting = struct {
        key: SetKey,
        value: []const u8,
        /// Hashes of the blobs this setting refers to, under the item's
        /// rule; allowed outside a turn (D47).
        blobs: []const []const u8 = &.{},
    };

    /// The blobs a line refers to: an item's, a setting's, or a large accepted input's.
    pub fn blobRefs(body: Body) []const []const u8 {
        return switch (body) {
            .item => |piece| piece.blobs,
            .set => |s| s.blobs,
            .input_accepted => |a| a.blobs,
            else => &.{},
        };
    }
    /// `data` is fx's raw JSON about the child or the work (D22).
    pub const WorkItem = struct { child: []const u8, work_id: []const u8, data: ?[]const u8 = null };
    pub const Finished = struct { child: []const u8, work_id: []const u8, outcome: Outcome, data: ?[]const u8 = null };
    const Snapshot = struct { covers_seq: u64, state: []const u8, compaction_offset: ?u64 };
};

/// Appends the fields of `body`. Strings must be valid UTF-8 and raw values
/// valid JSON; L4 checks both before anything reaches here.
pub fn appendBody(gpa: std.mem.Allocator, out: *std.ArrayList(u8), body: Body) error{OutOfMemory}!void {
    var w: FieldWriter = .{ .gpa = gpa, .out = out };
    switch (body) {
        .session_created => |c| {
            try w.string("id", c.id);
            try w.string("workspace", c.workspace);
            try w.string("role", @tagName(c.role));
            try w.string("host", @tagName(c.host));
            if (c.parent) |parent| try w.string("parent", parent);
            if (c.forked_from) |origin| {
                try w.key("forked_from");
                try out.appendSlice(gpa, "{\"id\":");
                try appendJsonString(gpa, out, origin.id);
                try out.print(gpa, ",\"seq\":{d}}}", .{origin.seq});
            }
        },
        .turn_started, .turn_committed, .turn_cancelling => |t| try w.number("turn", t.turn),
        .item => |p| {
            try w.number("turn", p.turn);
            try w.string("type", p.type);
            try w.raw("data", p.data);
            try w.blobList(p.blobs);
        },
        .compacted => |c| {
            if (c.turn) |turn| try w.number("turn", turn);
            try w.raw("data", c.data);
        },
        .turn_interrupted => |i| {
            try w.number("turn", i.turn);
            try w.string("reason", @tagName(i.reason));
        },
        .set => |s| {
            try w.string("key", @tagName(s.key));
            try w.raw("value", s.value);
            try w.blobList(s.blobs);
        },
        .child_spawned => |c| {
            try w.string("child", c.child);
            try w.string("work_id", c.work_id);
            if (c.data) |data| try w.raw("data", data);
        },
        .child_finished => |c| {
            try w.string("child", c.child);
            try w.string("work_id", c.work_id);
            try w.string("outcome", @tagName(c.outcome));
            if (c.data) |data| try w.raw("data", data);
        },
        .snapshot => |s| {
            try w.number("covers_seq", s.covers_seq);
            try w.raw("state", s.state);
            if (s.compaction_offset) |offset| try w.number("compaction_offset", offset);
        },
        .closed => {},
        .input_accepted => |a| {
            try w.number("id", a.id);
            try w.string("text", a.text);
            try w.blobList(a.blobs);
            if (a.images.len > 0) {
                try w.key("images");
                try out.append(gpa, '[');
                for (a.images, 0..) |img, i| {
                    if (i > 0) try out.append(gpa, ',');
                    try out.appendSlice(gpa, "{\"id\":");
                    try out.print(gpa, "{d}", .{img.id});
                    try out.appendSlice(gpa, ",\"path\":");
                    try appendJsonString(gpa, out, img.path);
                    try out.appendSlice(gpa, ",\"media_type\":");
                    try appendJsonString(gpa, out, img.media_type);
                    try out.appendSlice(gpa, ",\"snapshot_path\":");
                    try appendJsonString(gpa, out, img.snapshot_path);
                    try out.appendSlice(gpa, ",\"snapshot_sha256\":");
                    try appendJsonString(gpa, out, img.snapshot_sha256);
                    try out.append(gpa, '}');
                }
                try out.append(gpa, ']');
            }
            if (a.mentions.len > 0) {
                try w.key("mentions");
                try out.append(gpa, '[');
                for (a.mentions, 0..) |mention, i| {
                    if (i > 0) try out.append(gpa, ',');
                    try out.appendSlice(gpa, "{\"id\":");
                    try appendJsonString(gpa, out, mention.id);
                    try out.appendSlice(gpa, ",\"name\":");
                    try appendJsonString(gpa, out, mention.name);
                    try out.appendSlice(gpa, ",\"relation\":");
                    try appendJsonString(gpa, out, mention.relation);
                    try out.print(gpa, ",\"at\":{d}}}", .{mention.at});
                }
                try out.append(gpa, ']');
            }
        },
        .input_delivered, .input_withdrawn => |r| try w.number("id", r.id),
    }
}

pub const BodyError = error{ BadBody, OutOfMemory };

/// A JSON scanner or parser failure as a body error: running out of memory stays itself, anything else is a broken body.
/// Kept out of line because each type's copy of `Fields.opt` calls it, and a call there is smaller than this check.
noinline fn bodyError(err: anyerror) BodyError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.BadBody;
}

/// Parses the fields of a line of `kind`. Unknown fields are ignored.
/// Returned slices point into `fields` or into `arena`.
pub fn parseBody(arena: std.mem.Allocator, kind: Kind, fields: []const u8) BodyError!Body {
    return bodyOf(kind, try Fields.parse(arena, fields));
}

/// `parseBody` for a whole checked line, newline included. The line is a
/// JSON object up to its newline, so its fields are read in place rather
/// than copied; the header and `crc` fields are never body field names.
pub fn parseLineBody(arena: std.mem.Allocator, kind: Kind, line: []const u8) BodyError!Body {
    if (line.len == 0 or line[line.len - 1] != '\n') return error.BadBody;
    return bodyOf(kind, try Fields.parseObject(arena, line[0 .. line.len - 1]));
}

fn bodyOf(kind: Kind, f: Fields) BodyError!Body {
    return switch (kind) {
        .session_created => .{ .session_created = .{
            .id = try f.req([]const u8, "id"),
            .workspace = try f.req([]const u8, "workspace"),
            .role = try f.req(Role, "role"),
            .host = try f.req(Host, "host"),
            .parent = try f.opt([]const u8, "parent"),
            .forked_from = try f.opt(ForkOrigin, "forked_from"),
        } },
        .turn_started => blk: {
            const turn = try f.req(u64, "turn");
            if (turn > max_turn) return error.BadBody;
            break :blk .{ .turn_started = .{ .turn = turn } };
        },
        .turn_committed => .{ .turn_committed = .{ .turn = try f.req(u64, "turn") } },
        .turn_cancelling => .{ .turn_cancelling = .{ .turn = try f.req(u64, "turn") } },
        .item => .{ .item = .{
            .turn = try f.req(u64, "turn"),
            .type = try f.req([]const u8, "type"),
            .data = try f.rawReq("data"),
            .blobs = try f.opt([]const []const u8, "blobs") orelse &.{},
        } },
        .compacted => .{ .compacted = .{ .turn = try f.opt(u64, "turn"), .data = try f.rawReq("data") } },
        .turn_interrupted => .{ .turn_interrupted = .{
            .turn = try f.req(u64, "turn"),
            .reason = try f.req(Reason, "reason"),
        } },
        .set => .{ .set = .{
            .key = try f.req(SetKey, "key"),
            .value = try f.rawReq("value"),
            .blobs = try f.opt([]const []const u8, "blobs") orelse &.{},
        } },
        .child_spawned => .{ .child_spawned = .{
            .child = try f.req([]const u8, "child"),
            .work_id = try f.req([]const u8, "work_id"),
            .data = f.raw("data"),
        } },
        .child_finished => .{ .child_finished = .{
            .child = try f.req([]const u8, "child"),
            .work_id = try f.req([]const u8, "work_id"),
            .outcome = try f.req(Outcome, "outcome"),
            .data = f.raw("data"),
        } },
        .snapshot => .{ .snapshot = .{
            .covers_seq = try f.req(u64, "covers_seq"),
            .state = try f.rawReq("state"),
            .compaction_offset = try f.opt(u64, "compaction_offset"),
        } },
        .closed => .closed,
        .input_accepted => .{ .input_accepted = .{
            .id = try f.req(u64, "id"),
            .text = try f.req([]const u8, "text"),
            .blobs = try f.opt([]const []const u8, "blobs") orelse &.{},
            .images = try f.opt([]const Body.InputAcceptedImage, "images") orelse &.{},
            .mentions = try optionalMentions(f),
        } },
        .input_delivered => .{ .input_delivered = .{ .id = try f.req(u64, "id") } },
        .input_withdrawn => .{ .input_withdrawn = .{ .id = try f.req(u64, "id") } },
    };
}

/// The mentions of an `input_accepted` line. A value fx cannot read costs the
/// prompt only its mentions, never the prompt.
fn optionalMentions(f: Fields) error{OutOfMemory}![]const Body.InputAcceptedMention {
    const mentions = f.opt([]const Body.InputAcceptedMention, "mentions") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadBody => return &.{},
    };
    return mentions orelse &.{};
}

/// The top-level fields of a JSON object fragment, as raw value slices.
pub const Fields = struct {
    arena: std.mem.Allocator,
    names: []const []const u8,
    values: []const []const u8,

    /// `fields` is empty or `,"a":1,"b":...` as written by `appendBody`.
    fn parse(arena: std.mem.Allocator, fields: []const u8) BodyError!Fields {
        if (fields.len == 0) return .{ .arena = arena, .names = &.{}, .values = &.{} };
        if (fields[0] != ',') return error.BadBody;
        const object = try arena.alloc(u8, fields.len + 1);
        object[0] = '{';
        @memcpy(object[1..fields.len], fields[1..]);
        object[fields.len] = '}';
        return parseObject(arena, object);
    }

    /// `object` is a complete JSON object; slices point into it.
    pub fn parseObject(arena: std.mem.Allocator, object: []const u8) BodyError!Fields {
        return splitObject(arena, object) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unusual => parseObjectStrict(arena, object),
        };
    }

    const max_split_fields = 24;

    /// The fast path of `parseObject`, for objects as this module writes
    /// them: no whitespace, unescaped names, at most `max_split_fields`.
    /// It checks the object's own shape and each value's brackets and string
    /// ends, and anything else is `Unusual` and goes to the strict path. For
    /// every object the strict path accepts, both give the same fields.
    ///
    /// It does not tokenize inside a value, so for damage there, such as a
    /// bad literal, number or escape, it can return fields where the strict
    /// path returns `BadBody`. A line fx wrote holds no such value: each raw
    /// value passed `checkJson` in `api.zig` when it was appended, and each
    /// line's CRC is checked before it is parsed.
    fn splitObject(arena: std.mem.Allocator, object: []const u8) (error{ OutOfMemory, Unusual })!Fields {
        var names: [max_split_fields][]const u8 = undefined;
        var values: [max_split_fields][]const u8 = undefined;
        var n: usize = 0;
        if (object.len < 2 or object[0] != '{' or object[object.len - 1] != '}') return error.Unusual;
        var i: usize = 1;
        if (object.len == 2) return .{ .arena = arena, .names = &.{}, .values = &.{} };
        while (true) {
            if (n == max_split_fields or object[i] != '"') return error.Unusual;
            const name_end = std.mem.findScalarPos(u8, object, i + 1, '"') orelse return error.Unusual;
            const name = object[i + 1 .. name_end];
            if (std.mem.findScalar(u8, name, '\\') != null) return error.Unusual;
            i = name_end + 1;
            if (i >= object.len or object[i] != ':') return error.Unusual;
            i += 1;
            const value_end = valueEnd(object, i) orelse return error.Unusual;
            if (value_end == i) return error.Unusual;
            names[n] = name;
            values[n] = object[i..value_end];
            n += 1;
            i = value_end;
            if (i >= object.len) return error.Unusual;
            if (i == object.len - 1) break;
            if (object[i] != ',') return error.Unusual;
            i += 1;
        }
        return .{ .arena = arena, .names = try rawCopy([]const u8, arena, names[0..n]), .values = try rawCopy([]const u8, arena, values[0..n]) };
    }

    /// Where the value starting at `i` ends, or null for bytes this writer
    /// never produces.
    fn valueEnd(bytes: []const u8, i: usize) ?usize {
        if (i >= bytes.len) return null;
        switch (bytes[i]) {
            '"' => return stringEnd(bytes, i),
            '{', '[' => {
                // Bit `d` of `arrays` is 1 when the bracket open at depth `d` is `[`.
                const max_nesting = @bitSizeOf(u64);
                var arrays: u64 = 0;
                var depth: usize = 0;
                var j = i;
                while (j < bytes.len) {
                    switch (bytes[j]) {
                        '"' => {
                            j = stringEnd(bytes, j) orelse return null;
                            continue;
                        },
                        '{', '[' => {
                            if (depth == max_nesting) return null;
                            const bit = @as(u64, 1) << @intCast(depth);
                            arrays = if (bytes[j] == '[') arrays | bit else arrays & ~bit;
                            depth += 1;
                        },
                        '}', ']' => {
                            depth -= 1;
                            const opened_array = (arrays & (@as(u64, 1) << @intCast(depth))) != 0;
                            if (opened_array != (bytes[j] == ']')) return null;
                            if (depth == 0) return j + 1;
                        },
                        else => {},
                    }
                    j += 1;
                }
                return null;
            },
            else => {
                // A number, `true`, `false` or `null`: up to the next
                // delimiter of the enclosing object. Whitespace before or
                // after it is `Unusual`, because the strict path trims it
                // from the value. A valid token has none inside it.
                var j = i;
                while (j < bytes.len and bytes[j] != ',' and bytes[j] != '}') j += 1;
                if (j > i and (isJsonSpace(bytes[i]) or isJsonSpace(bytes[j - 1]))) return null;
                return if (j < bytes.len) j else null;
            },
        }
    }

    /// Just past the closing quote of the string opening at `open`: the next
    /// quote not escaped by an odd run of backslashes.
    fn stringEnd(bytes: []const u8, open: usize) ?usize {
        var from = open + 1;
        while (true) {
            const quote = std.mem.findScalarPos(u8, bytes, from, '"') orelse return null;
            var run: usize = 0;
            while (quote - run > open + 1 and bytes[quote - run - 1] == '\\') run += 1;
            if (run % 2 == 0) return quote + 1;
            from = quote + 1;
        }
    }

    /// `arena.dupe` without the safety fill: every element is copied.
    fn rawCopy(comptime T: type, arena: std.mem.Allocator, items: []const T) error{OutOfMemory}![]const T {
        if (items.len == 0) return &.{};
        const bytes = arena.rawAlloc(items.len * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
        const copy: [*]T = @ptrCast(@alignCast(bytes));
        @memcpy(copy[0..items.len], items);
        return copy[0..items.len];
    }

    fn parseObjectStrict(arena: std.mem.Allocator, object: []const u8) BodyError!Fields {
        var names: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList([]const u8) = .empty;
        var scanner = std.json.Scanner.initCompleteInput(arena, object);
        if ((scanner.next() catch |err| return bodyError(err)) != .object_begin) return error.BadBody;
        while (true) {
            const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
            const field_name = switch (token) {
                .object_end => break,
                .string => |s| s,
                .allocated_string => |s| s,
                else => return error.BadBody,
            };
            const start = scanner.cursor;
            scanner.skipValue() catch |err| return bodyError(err);
            const value = std.mem.trimStart(u8, object[start..scanner.cursor], ":" ++ json_space);
            try names.append(arena, field_name);
            try values.append(arena, value);
        }
        return .{ .arena = arena, .names = names.items, .values = values.items };
    }

    pub fn raw(f: Fields, field_name: []const u8) ?[]const u8 {
        for (f.names, f.values) |n, v| {
            if (std.mem.eql(u8, n, field_name)) return v;
        }
        return null;
    }

    pub fn rawReq(f: Fields, field_name: []const u8) BodyError![]const u8 {
        return f.raw(field_name) orelse error.BadBody;
    }

    pub fn req(f: Fields, comptime T: type, field_name: []const u8) BodyError!T {
        return (try f.opt(T, field_name)) orelse error.BadBody;
    }

    /// A field's value as `T`, or null when the field is absent or `null`.
    /// Every text the value holds is read only from a JSON string, the form
    /// fx writes, at any depth. A JSON string's text is valid UTF-8, as
    /// `appendJsonString` needs to write it again.
    pub fn opt(f: Fields, comptime T: type, field_name: []const u8) BodyError!?T {
        const value = f.raw(field_name) orelse return null;
        if (std.mem.eql(u8, value, "null")) return null;
        if (T == []const u8) return (try jsonText(f.arena, value)) orelse error.BadBody;
        if (fastValue(T, value)) |fast| return fast;
        if (comptime canParseNoF128(T)) {
            return try parseNoF128(T, f.arena, value);
        }
        const parsed = std.json.parseFromSliceLeaky(T, f.arena, value, .{}) catch |err| return bodyError(err);
        if (comptime holdsText(T)) {
            const tree = std.json.parseFromSliceLeaky(std.json.Value, f.arena, value, .{}) catch |err| return bodyError(err);
            if (!textFromStrings(T, tree)) return error.BadBody;
        }
        return parsed;
    }
};

fn canParseNoF128(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int, .bool => true,
        .@"enum" => !std.meta.hasFn(T, "jsonParse"),
        .optional => |opt| canParseNoF128(opt.child),
        .pointer => |ptr| ptr.size == .slice and ptr.sentinel_ptr == null and (ptr.child == u8 or canParseNoF128(ptr.child)),
        .@"struct" => |info| blk: {
            if (info.is_tuple or info.layout == .@"packed" or std.meta.hasFn(T, "jsonParse")) break :blk false;
            for (info.field_types) |FieldType| {
                if (!canParseNoF128(FieldType)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

fn parseNoF128(comptime T: type, arena: std.mem.Allocator, raw: []const u8) BodyError!T {
    const value = std.mem.trim(u8, raw, json_space);
    switch (@typeInfo(T)) {
        .bool => {
            if (std.mem.eql(u8, value, "true")) return true;
            if (std.mem.eql(u8, value, "false")) return false;
            return error.BadBody;
        },
        .int => {
            var scanner = std.json.Scanner.initCompleteInput(arena, value);
            const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
            const slice = switch (tok) {
                inline .number, .allocated_number, .string, .allocated_string => |s| s,
                else => return error.BadBody,
            };
            if ((scanner.next() catch |err| return bodyError(err)) != .end_of_document) return error.BadBody;
            return parseIntNoF128(T, slice) catch return error.BadBody;
        },
        .@"enum" => {
            var scanner = std.json.Scanner.initCompleteInput(arena, value);
            const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
            const slice = switch (tok) {
                inline .number, .allocated_number, .string, .allocated_string => |s| s,
                else => return error.BadBody,
            };
            if ((scanner.next() catch |err| return bodyError(err)) != .end_of_document) return error.BadBody;
            if (std.meta.stringToEnum(T, slice)) |e| return e;
            if (!std.json.isNumberFormattedLikeAnInteger(slice)) return error.BadBody;
            const n = std.fmt.parseInt(@typeInfo(T).@"enum".tag_type, slice, 10) catch return error.BadBody;
            return std.enums.fromInt(T, n) orelse error.BadBody;
        },
        .optional => |opt| {
            if (std.mem.eql(u8, value, "null")) return null;
            return try parseNoF128(opt.child, arena, value);
        },
        .pointer => |ptr| {
            if (ptr.child == u8) {
                const text = (try jsonText(arena, value)) orelse return error.BadBody;
                if (!ptr.attrs.@"const") return try arena.dupe(u8, text);
                return text;
            }
            const elems = try rawElements(arena, value);
            const out = try arena.alloc(ptr.child, elems.len);
            for (elems, 0..) |elem, i| {
                out[i] = try parseNoF128(ptr.child, arena, elem);
            }
            return out;
        },
        .@"struct" => |info| {
            var scanner = std.json.Scanner.initCompleteInput(arena, value);
            if ((scanner.next() catch |err| return bodyError(err)) != .object_begin) return error.BadBody;
            var r: T = undefined;
            var seen: [info.field_names.len]bool = @splat(false);
            while (true) {
                const tok = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return bodyError(err);
                const key = switch (tok) {
                    .object_end => break,
                    .string => |s| s,
                    .allocated_string => |s| s,
                    else => return error.BadBody,
                };
                const start = scanner.cursor;
                scanner.skipValue() catch |err| return bodyError(err);
                const field_raw = std.mem.trimStart(u8, value[start..scanner.cursor], ":" ++ json_space);
                var matched = false;
                inline for (info.field_names, info.field_types, 0..) |name, FieldType, i| {
                    if (std.mem.eql(u8, name, key)) {
                        if (seen[i]) return error.BadBody;
                        @field(r, name) = try parseNoF128(FieldType, arena, field_raw);
                        seen[i] = true;
                        matched = true;
                        break;
                    }
                }
                if (!matched) return error.BadBody;
            }
            if ((scanner.next() catch |err| return bodyError(err)) != .end_of_document) return error.BadBody;
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FieldType, attrs, i| {
                if (!seen[i]) {
                    if (attrs.defaultValue(FieldType)) |default| {
                        @field(r, name) = default;
                    } else {
                        return error.BadBody;
                    }
                }
            }
            return r;
        },
        else => unreachable,
    }
}

fn parseIntNoF128(comptime T: type, slice: []const u8) error{ InvalidCharacter, InvalidNumber, Overflow }!T {
    if (std.json.isNumberFormattedLikeAnInteger(slice)) {
        return std.fmt.parseInt(T, slice, 10);
    }
    const info = @typeInfo(T).int;
    const max_pos: u128 = @intCast(std.math.maxInt(T));
    const max_neg: u128 = if (info.signedness == .unsigned or info.bits == 0)
        0
    else
        @as(u128, 1) << @intCast(info.bits - 1);
    const parsed = try parseDecimalIntNoF128(slice, max_pos, max_neg);
    if (info.bits == 0) {
        if (parsed.magnitude != 0) return error.Overflow;
        return 0;
    }
    if (info.signedness == .unsigned) return @intCast(parsed.magnitude);
    if (!parsed.negative) return @intCast(parsed.magnitude);
    if (parsed.magnitude == max_neg) return std.math.minInt(T);
    return -@as(T, @intCast(parsed.magnitude));
}

fn parseDecimalIntNoF128(slice: []const u8, max_pos: u128, max_neg: u128) error{ InvalidCharacter, InvalidNumber, Overflow }!struct { negative: bool, magnitude: u128 } {
    if (slice.len == 0) return error.InvalidCharacter;
    var i: usize = 0;
    var negative = false;
    if (slice[0] == '-') {
        negative = true;
        i = 1;
    } else if (slice[0] == '+') {
        i = 1;
    }
    if (i >= slice.len) return error.InvalidCharacter;
    var saw_digit = false;
    var saw_dot = false;
    var just_saw_dot = false;
    var prev_underscore = false;
    var seen_nonzero = false;
    var mag: u128 = 0;
    var mag_overflow = false;
    var frac_digits: i64 = 0;
    var trailing_zeros: i64 = 0;
    while (i < slice.len) : (i += 1) {
        const b = slice[i];
        if (b == 'e' or b == 'E') break;
        if (b == '.') {
            if (saw_dot or prev_underscore) return error.InvalidCharacter;
            saw_dot = true;
            just_saw_dot = true;
            continue;
        }
        if (b == '_') {
            if (!saw_digit or prev_underscore or just_saw_dot) return error.InvalidCharacter;
            prev_underscore = true;
            continue;
        }
        if (b < '0' or b > '9') return error.InvalidCharacter;
        prev_underscore = false;
        just_saw_dot = false;
        saw_digit = true;
        if (saw_dot and frac_digits < 1_000_000_000) frac_digits += 1;
        if (b == '0') {
            if (seen_nonzero and trailing_zeros < 1_000_000_000) trailing_zeros += 1;
        } else {
            if (seen_nonzero and trailing_zeros > 0) {
                if (!mag_overflow) {
                    if (trailing_zeros > 39) {
                        mag_overflow = true;
                    } else {
                        var z: i64 = 0;
                        while (z < trailing_zeros) : (z += 1) {
                            mag = std.math.mul(u128, mag, 10) catch {
                                mag_overflow = true;
                                break;
                            };
                        }
                    }
                }
                trailing_zeros = 0;
            }
            seen_nonzero = true;
            if (!mag_overflow) {
                const shifted = std.math.mul(u128, mag, 10) catch {
                    mag_overflow = true;
                    continue;
                };
                mag = std.math.add(u128, shifted, b - '0') catch {
                    mag_overflow = true;
                    continue;
                };
            }
        }
    }
    if (!saw_digit or prev_underscore) return error.InvalidCharacter;
    var exp: i64 = 0;
    if (i < slice.len) {
        i += 1;
        if (i >= slice.len) return error.InvalidCharacter;
        var exp_neg = false;
        if (slice[i] == '-') {
            exp_neg = true;
            i += 1;
        } else if (slice[i] == '+') {
            i += 1;
        }
        if (i >= slice.len) return error.InvalidCharacter;
        var exp_digits = false;
        var exp_prev_underscore = false;
        var exp_mag: i64 = 0;
        const exp_cap: i64 = 1_000_000_000;
        while (i < slice.len) : (i += 1) {
            const b = slice[i];
            if (b == '_') {
                if (!exp_digits or exp_prev_underscore) return error.InvalidCharacter;
                exp_prev_underscore = true;
                continue;
            }
            if (b < '0' or b > '9') return error.InvalidCharacter;
            exp_prev_underscore = false;
            exp_digits = true;
            if (exp_mag < exp_cap) exp_mag = @min(exp_cap, exp_mag * 10 + (b - '0'));
        }
        if (!exp_digits or exp_prev_underscore) return error.InvalidCharacter;
        exp = if (exp_neg) -exp_mag else exp_mag;
    }
    if (!seen_nonzero) return .{ .negative = false, .magnitude = 0 };
    const scale: i128 = @as(i128, trailing_zeros) - @as(i128, frac_digits) + @as(i128, exp);
    if (scale < 0) return error.InvalidNumber;
    if (negative and max_neg == 0) return error.Overflow;
    if (mag_overflow) return error.Overflow;
    const limit: u128 = if (negative) max_neg else max_pos;
    if (mag > limit) return error.Overflow;
    if (scale > 39) return error.Overflow;
    var s: i128 = 0;
    while (s < scale) : (s += 1) {
        mag = std.math.mul(u128, mag, 10) catch return error.Overflow;
        if (mag > limit) return error.Overflow;
    }
    return .{ .negative = negative, .magnitude = mag };
}

/// The elements of a complete JSON array, as raw slices into `array`, so
/// nested raw values keep their exact bytes.
pub fn rawElements(arena: std.mem.Allocator, array: []const u8) BodyError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var scanner = std.json.Scanner.initCompleteInput(arena, array);
    if ((scanner.next() catch |err| return bodyError(err)) != .array_begin) return error.BadBody;
    while (true) {
        switch (scanner.peekNextTokenType() catch |err| return bodyError(err)) {
            .array_end => break,
            // skipValue is unreachable at a closer or the end, so refuse them here.
            .object_end, .end_of_document => return error.BadBody,
            else => {},
        }
        const start = scanner.cursor;
        scanner.skipValue() catch |err| return bodyError(err);
        try out.append(arena, std.mem.trimStart(u8, array[start..scanner.cursor], "," ++ json_space));
    }
    return out.items;
}

/// Pure: `value` decoded without a second JSON parse, for the common shapes:
/// a plain unsigned integer, a boolean, or an enum's name in a plain string
/// (`plainString`). Text takes `jsonText`. Null means "take the full
/// parse", which then decides. For every value the full parse accepts, both
/// give the same result.
fn fastValue(comptime T: type, value: []const u8) ?T {
    switch (@typeInfo(T)) {
        .int => |int| {
            if (int.signedness != .unsigned or value.len == 0 or value.len > 19) return null;
            for (value) |c| if (c < '0' or c > '9') return null;
            if (value.len > 1 and value[0] == '0') return null;
            return std.fmt.parseInt(T, value, 10) catch null;
        },
        .bool => return if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else null,
        .@"enum" => return std.meta.stringToEnum(T, plainString(value) orelse return null),
        else => return null,
    }
}

/// The content of a JSON string that needs no unescaping, or null. A
/// backslash starts an escape and a quote ends the string, so neither is
/// plain. The full parse refuses a string with a control byte or bytes that
/// are not UTF-8, so this one does too.
fn plainString(value: []const u8) ?[]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return null;
    const inner = value[1 .. value.len - 1];
    if (std.mem.findAny(u8, inner, "\\\"") != null) return null;
    for (inner) |c| if (c < 0x20) return null;
    if (!std.unicode.utf8ValidateSlice(inner)) return null;
    return inner;
}

/// The text a JSON value holds when it is a JSON string, or null when it is
/// not: a parse of text also takes an array of numbers as its bytes, which
/// can be any bytes. A JSON string's text is valid UTF-8. Borrows from `raw`
/// or `arena`.
pub fn jsonText(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?[]const u8 {
    const value = std.mem.trim(u8, raw, json_space);
    if (value.len == 0 or value[0] != '"') return null;
    if (plainString(value)) |plain| return plain;
    var scanner = std.json.Scanner.initCompleteInput(arena, value);
    const token = scanner.nextAlloc(arena, .alloc_if_needed) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const text = switch (token) {
        .string, .allocated_string => |s| s,
        else => return null,
    };
    const trailing = scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (trailing != .end_of_document) return null;
    return text;
}

/// Whether a value of `T` holds text: a byte slice or a byte array, at any
/// depth of slices, arrays, vectors, pointers, optionals, structs, tuples
/// and tagged unions, the shapes the full parse reads. A type with its own
/// `jsonParse`, at any depth, reads its text its own way, which
/// `textFromStrings` can't follow, so it does not compile here.
fn holdsText(comptime T: type) bool {
    const walk = comptime walk: {
        // The walk visits every field at every depth, which a deep type takes
        // past the default quota.
        @setEvalBranchQuota(100_000);
        break :walk walkText(T, &.{});
    };
    if (walk.self_parser) |parser| @compileError(@typeName(parser) ++ " parses itself, so Fields.opt can't check that its text came from JSON strings");
    return walk.text;
}

/// What the walk of a type finds in it: whether it holds text, and the
/// first type in it that has its own `jsonParse`.
const TextWalk = struct { text: bool = false, self_parser: ?type = null };

/// The walk of a `T` that the walk reached through the types in `outer`.
/// It walks every field, since a type that parses itself can come after
/// text. A type that refers to itself, such as a list node with a pointer
/// to the next, comes back to a type in `outer`: what it holds counts where
/// the walk first reached it, so the walk ends there.
fn walkText(comptime T: type, comptime outer: []const type) TextWalk {
    inline for (outer) |seen| if (seen == T) return .{};
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "jsonParse")) return .{ .self_parser = T },
        else => {},
    }
    const path: []const type = outer ++ &[1]type{T};
    switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => return if (ptr.child == u8) .{ .text = true } else walkText(ptr.child, path),
            .one => return walkText(ptr.child, path),
            else => return .{},
        },
        .array => |array| return if (array.child == u8) .{ .text = true } else walkText(array.child, path),
        // The full parse reads a vector only from an array, so a vector of
        // bytes holds numbers, not text.
        .vector => |vector| return walkText(vector.child, path),
        .optional => |optional| return walkText(optional.child, path),
        .@"struct" => |info| return walkFields(info.field_types, path),
        .@"union" => |info| return walkFields(info.field_types, path),
        else => return .{},
    }
}

/// The walks of a struct's or a union's field types, joined.
fn walkFields(comptime field_types: []const type, comptime path: []const type) TextWalk {
    comptime var joined: TextWalk = .{};
    inline for (field_types) |field_type| {
        const walk = comptime walkText(field_type, path);
        joined.text = joined.text or walk.text;
        joined.self_parser = joined.self_parser orelse walk.self_parser;
    }
    return joined;
}

/// Whether every text in a `T` that the full parse read from `tree` came
/// from a JSON string. That parse checked the rest of the shape, and it
/// also takes an array of numbers as the bytes of a text, in a byte slice
/// and in a byte array alike.
fn textFromStrings(comptime T: type, tree: std.json.Value) bool {
    switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => return itemsFromStrings(ptr.child, tree),
            .one => return textFromStrings(ptr.child, tree),
            else => return true,
        },
        .array => |array| return itemsFromStrings(array.child, tree),
        .optional => |optional| return tree == .null or textFromStrings(optional.child, tree),
        .vector => |vector| {
            if (tree != .array) return false;
            for (tree.array.items) |item| if (!textFromStrings(vector.child, item)) return false;
            return true;
        },
        .@"struct" => |info| {
            // A tuple is an array with one item for each field, in order.
            if (info.is_tuple) {
                if (tree != .array or tree.array.items.len != info.field_types.len) return false;
                inline for (info.field_types, 0..) |field_type, i| if (!textFromStrings(field_type, tree.array.items[i])) return false;
                return true;
            }
            if (tree != .object) return false;
            inline for (info.field_names, info.field_types) |name, field_type| {
                if (tree.object.get(name)) |field| if (!textFromStrings(field_type, field)) return false;
            }
            return true;
        },
        // A tagged union is an object with one member, named for its field.
        .@"union" => |info| {
            if (tree != .object or tree.object.count() != 1) return false;
            const name = tree.object.keys()[0];
            const field = tree.object.values()[0];
            inline for (info.field_names, info.field_types) |field_name, field_type| {
                if (std.mem.eql(u8, name, field_name)) return textFromStrings(field_type, field);
            }
            return false;
        },
        else => return true,
    }
}

/// `textFromStrings` for a slice or array of `Child` read from `tree`: the
/// bytes of a text come only from a JSON string, and a list's items each
/// pass.
fn itemsFromStrings(comptime Child: type, tree: std.json.Value) bool {
    if (Child == u8) return tree == .string;
    if (tree != .array) return false;
    for (tree.array.items) |item| if (!textFromStrings(Child, item)) return false;
    return true;
}

const FieldWriter = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),

    fn key(w: FieldWriter, name: []const u8) error{OutOfMemory}!void {
        try w.out.append(w.gpa, ',');
        try appendJsonString(w.gpa, w.out, name);
        try w.out.append(w.gpa, ':');
    }

    fn string(w: FieldWriter, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        try w.key(name);
        try appendJsonString(w.gpa, w.out, value);
    }

    fn number(w: FieldWriter, name: []const u8, value: u64) error{OutOfMemory}!void {
        try w.key(name);
        try w.out.print(w.gpa, "{d}", .{value});
    }

    /// `"blobs":[...]`, written only when there is at least one.
    fn blobList(w: FieldWriter, hashes: []const []const u8) error{OutOfMemory}!void {
        if (hashes.len == 0) return;
        try w.key("blobs");
        try w.out.append(w.gpa, '[');
        for (hashes, 0..) |hash, i| {
            if (i > 0) try w.out.append(w.gpa, ',');
            try appendJsonString(w.gpa, w.out, hash);
        }
        try w.out.append(w.gpa, ']');
    }

    fn raw(w: FieldWriter, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        try w.key(name);
        try w.out.appendSlice(w.gpa, value);
    }
};

/// Appends `s` as a JSON string. `s` must be valid UTF-8.
pub fn appendJsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    std.debug.assert(std.unicode.utf8ValidateSlice(s));
    try out.append(gpa, '"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const escape: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (escape == null and c >= 0x20) continue;
        try out.appendSlice(gpa, s[start..i]);
        if (escape) |e| {
            try out.appendSlice(gpa, e);
        } else {
            try out.print(gpa, "\\u{x:0>4}", .{c});
        }
        start = i + 1;
    }
    try out.appendSlice(gpa, s[start..]);
    try out.append(gpa, '"');
}

/// JSON's whitespace: space, tab, CR and LF. The fast path refuses a value
/// with it at either end, `api.zig` refuses a raw value that has it there,
/// and the strict path trims it.
pub const json_space = " \t\r\n";

pub fn isJsonSpace(byte: u8) bool {
    return std.mem.findScalar(u8, json_space, byte) != null;
}

// ---------------------------------------------------------------------------
// Session ids

/// v1's id alphabet, so converted sessions keep their ids, minus the names
/// the v2 layout reserves: a leading `.` (`.tmp`, `.trash`) and the index files.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 255 or id[0] == '.') return false;
    if (std.mem.eql(u8, id, "index.jsonl") or std.mem.eql(u8, id, "index.lock")) return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    }
    return true;
}

pub const new_id_len = 12;

/// Length of a blob name: a SHA-256 hash in lowercase hex.
pub const blob_hash_len = 64;

/// Pure: an item type is 1 to 32 of `a-z`, `0-9` and `_` (D17). The name is
/// fx's; the manager checks only its form.
pub fn validItemType(name: []const u8) bool {
    if (name.len == 0 or name.len > max_item_type_len) return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

const max_item_type_len = 32;

pub fn validBlobHash(hash: []const u8) bool {
    if (hash.len != blob_hash_len) return false;
    for (hash) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// The blob name for `bytes`.
pub fn blobHash(bytes: []const u8) [blob_hash_len]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// A fresh id: 9 random bytes as base64url, as v1 does. It never starts
/// with `-`, so no command reads it as a flag, as `fx session` reads an id
/// that starts with `--`.
pub fn newId(io: std.Io, out: *[new_id_len]u8) void {
    var random_bytes: [9]u8 = undefined;
    while (true) {
        io.random(&random_bytes);
        _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(out, &random_bytes);
        if (out[0] != '-') return;
    }
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn literal(c: *Cursor, expected: []const u8) HeaderError!void {
        if (!std.mem.startsWith(u8, c.bytes[c.at..], expected)) return error.BadHeader;
        c.at += expected.len;
    }

    fn uint(c: *Cursor, comptime T: type) HeaderError!T {
        const start = c.at;
        var value: T = 0;
        while (c.at < c.bytes.len and std.ascii.isDigit(c.bytes[c.at])) : (c.at += 1) {
            const digit: T = c.bytes[c.at] - '0';
            value = std.math.mul(T, value, 10) catch return error.BadHeader;
            value = std.math.add(T, value, digit) catch return error.BadHeader;
        }
        const digits = c.at - start;
        if (digits == 0) return error.BadHeader;
        if (digits > 1 and c.bytes[start] == '0') return error.BadHeader;
        return value;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "header round trip" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendHeader(testing.allocator, &out, first_version, 7, 1727400000000, .turn_committed);
    try testing.expectEqualStrings(
        "{\"v\":1,\"seq\":7,\"ts\":1727400000000,\"kind\":\"turn_committed\"",
        out.items,
    );
    try out.appendSlice(testing.allocator, ",\"turn\":1");
    const h = try parseHeader(out.items);
    try testing.expectEqual(@as(u32, 1), h.v);
    try testing.expectEqual(@as(u64, 7), h.seq);
    try testing.expectEqual(@as(u64, 1727400000000), h.ts_ms);
    try testing.expectEqual(Kind.turn_committed, h.kind.?);
    try testing.expectEqualStrings("turn_committed", h.kind_name);
    try testing.expectEqualStrings(",\"turn\":1", out.items[h.len..]);
}

test "unknown kinds parse with a null kind" {
    const h = try parseHeader("{\"v\":1,\"seq\":3,\"ts\":0,\"kind\":\"future_kind\"}");
    try testing.expectEqual(@as(?Kind, null), h.kind);
    try testing.expectEqualStrings("future_kind", h.kind_name);
}

test "malformed headers are rejected" {
    const bad = [_][]const u8{
        "",
        "{\"v\":1}",
        "{\"seq\":1,\"v\":1,\"ts\":0,\"kind\":\"item\"",
        "{\"v\":0,\"seq\":1,\"ts\":0,\"kind\":\"item\"",
        "{\"v\":1,\"seq\":0,\"ts\":0,\"kind\":\"item\"",
        "{\"v\":01,\"seq\":1,\"ts\":0,\"kind\":\"item\"",
        "{\"v\":1,\"seq\":-1,\"ts\":0,\"kind\":\"item\"",
        "{\"v\":1,\"seq\":1,\"ts\":0,\"kind\":\"\"",
        "{\"v\":1,\"seq\":1,\"ts\":0,\"kind\":\"Item\"",
        "{\"v\":1,\"seq\":1,\"ts\":0,\"kind\":\"item",
        "{\"v\":1,\"seq\":18446744073709551616,\"ts\":0,\"kind\":\"item\"",
        "{\"v\":1,\"seq\":1,\"ts\":0,\"kind\":\"abcdefghijklmnopqrstuvwxyzabcdefg\"",
        " {\"v\":1,\"seq\":1,\"ts\":0,\"kind\":\"item\"",
    };
    for (bad) |line| try testing.expectError(error.BadHeader, parseHeader(line));
}

fn roundTrip(arena: std.mem.Allocator, body: Body) !Body {
    var out: std.ArrayList(u8) = .empty;
    try appendBody(arena, &out, body);
    return parseBody(arena, std.meta.activeTag(body), out.items);
}

test "every kind's fields round trip, raw values byte for byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const created = (try roundTrip(arena, .{ .session_created = .{
        .id = "abc",
        .workspace = "/Users/me/my \"project\"\n",
        .role = .child,
        .host = .acp,
        .parent = "p1",
        .forked_from = .{ .id = "src", .seq = 9 },
    } })).session_created;
    try testing.expectEqualStrings("/Users/me/my \"project\"\n", created.workspace);
    try testing.expectEqual(Role.child, created.role);
    try testing.expectEqualStrings("p1", created.parent.?);
    try testing.expectEqual(@as(u64, 9), created.forked_from.?.seq);

    // Whitespace, key order and number spelling inside opaque JSON survive.
    const data = "{ \"b\": 1.50, \"a\": [1e3, \"\\u00e9\"] }";
    const item = (try roundTrip(arena, .{ .item = .{ .turn = 4, .type = "steering", .data = data } })).item;
    try testing.expectEqualStrings("steering", item.type);
    try testing.expectEqualStrings(data, item.data);
    try testing.expectEqual(@as(usize, 0), item.blobs.len);
    const hash = blobHash("body");
    const with_blob = (try roundTrip(arena, .{ .item = .{ .turn = 4, .type = "tool_result", .data = "{}", .blobs = &.{&hash} } })).item;
    try testing.expectEqualStrings(&hash, with_blob.blobs[0]);
    try testing.expect(validBlobHash(with_blob.blobs[0]));
    try testing.expect(!validBlobHash("../etc"));

    const set = (try roundTrip(arena, .{ .set = .{ .key = .title, .value = "\"hello\"" } })).set;
    try testing.expectEqual(SetKey.title, set.key);
    try testing.expectEqualStrings("\"hello\"", set.value);
    try testing.expectEqual(@as(usize, 0), set.blobs.len);
    const moved = (try roundTrip(arena, .{ .set = .{ .key = .moved_files, .value = "{}", .blobs = &.{&hash} } })).set;
    try testing.expectEqual(SetKey.moved_files, moved.key);
    try testing.expectEqualStrings(&hash, moved.blobs[0]);
    const records = (try roundTrip(arena, .{ .set = .{ .key = .compaction_records, .value = "{}", .blobs = &.{&hash} } })).set;
    try testing.expectEqual(SetKey.compaction_records, records.key);
    try testing.expectEqualStrings(&hash, records.blobs[0]);

    const compacted = (try roundTrip(arena, .{ .compacted = .{ .turn = null, .data = "{}" } })).compacted;
    try testing.expectEqual(@as(?u64, null), compacted.turn);

    const finished = (try roundTrip(arena, .{ .child_finished = .{
        .child = "c",
        .work_id = "w1",
        .outcome = .lost,
    } })).child_finished;
    try testing.expectEqual(Outcome.lost, finished.outcome);
    try testing.expectEqual(@as(?[]const u8, null), finished.data);

    const spawned = (try roundTrip(arena, .{ .child_spawned = .{
        .child = "c",
        .work_id = "w2",
        .data = "{\"name\":\"reviewer\"}",
    } })).child_spawned;
    try testing.expectEqualStrings("{\"name\":\"reviewer\"}", spawned.data.?);

    const cancelled = (try roundTrip(arena, .{ .child_finished = .{
        .child = "c",
        .work_id = "w2",
        .outcome = .cancelled,
        .data = "[1,2]",
    } })).child_finished;
    try testing.expectEqual(Outcome.cancelled, cancelled.outcome);
    try testing.expectEqualStrings("[1,2]", cancelled.data.?);

    const failed = (try roundTrip(arena, .{ .turn_interrupted = .{ .turn = 2, .reason = .failed } })).turn_interrupted;
    try testing.expectEqual(Reason.failed, failed.reason);

    const marked = (try roundTrip(arena, .{ .turn_cancelling = .{ .turn = 3 } })).turn_cancelling;
    try testing.expectEqual(@as(u64, 3), marked.turn);

    const snap = (try roundTrip(arena, .{ .snapshot = .{
        .covers_seq = 12,
        .state = "{\"x\":1}",
        .compaction_offset = 400,
    } })).snapshot;
    try testing.expectEqualStrings("{\"x\":1}", snap.state);
    try testing.expectEqual(@as(?u64, 400), snap.compaction_offset);

    try testing.expectEqual(Body.closed, try roundTrip(arena, .closed));

    const accepted_escaped = (try roundTrip(arena, .{ .input_accepted = .{
        .id = 42,
        .text = "steer \"later\"\nline2 caf\u{e9}",
    } })).input_accepted;
    try testing.expectEqual(@as(u64, 42), accepted_escaped.id);
    try testing.expectEqualStrings("steer \"later\"\nline2 caf\u{e9}", accepted_escaped.text);

    const accepted_plain = (try roundTrip(arena, .{ .input_accepted = .{
        .id = 43,
        .text = "follow up",
    } })).input_accepted;
    try testing.expectEqual(@as(u64, 43), accepted_plain.id);
    try testing.expectEqualStrings("follow up", accepted_plain.text);
    try testing.expectEqual(@as(usize, 0), accepted_plain.images.len);

    const img_sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const img_refs = [_]Body.InputAcceptedImage{.{
        .id = 2,
        .path = "/Users/example/pic.png",
        .media_type = "image/png",
        .snapshot_path = "/tmp/fx-snap/img-2.bin",
        .snapshot_sha256 = img_sha,
    }};
    const accepted_images = (try roundTrip(arena, .{ .input_accepted = .{
        .id = 44,
        .text = "look [Image #2]",
        .images = &img_refs,
    } })).input_accepted;
    try testing.expectEqual(@as(u64, 44), accepted_images.id);
    try testing.expectEqual(@as(usize, 1), accepted_images.images.len);
    try testing.expectEqual(@as(u64, 2), accepted_images.images[0].id);
    try testing.expectEqualStrings("/Users/example/pic.png", accepted_images.images[0].path);
    try testing.expectEqualStrings("image/png", accepted_images.images[0].media_type);
    try testing.expectEqualStrings("/tmp/fx-snap/img-2.bin", accepted_images.images[0].snapshot_path);
    try testing.expectEqualStrings(img_sha, accepted_images.images[0].snapshot_sha256);

    const delivered = (try roundTrip(arena, .{ .input_delivered = .{ .id = 42 } })).input_delivered;
    try testing.expectEqual(@as(u64, 42), delivered.id);

    const withdrawn = (try roundTrip(arena, .{ .input_withdrawn = .{ .id = 43 } })).input_withdrawn;
    try testing.expectEqual(@as(u64, 43), withdrawn.id);
}

test "input record bodies validate required fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.BadBody, parseBody(arena, .input_accepted, ",\"id\":1"));
    try testing.expectError(error.BadBody, parseBody(arena, .input_accepted, ",\"text\":\"hi\""));
    try testing.expectError(error.BadBody, parseBody(arena, .input_delivered, ""));
    try testing.expectError(error.BadBody, parseBody(arena, .input_withdrawn, ""));

    const line_accepted = try parseLineBody(arena, .input_accepted, "{\"v\":1,\"seq\":2,\"ts\":1,\"kind\":\"input_accepted\",\"id\":7,\"text\":\"ok\",\"crc\":\"00000000\"}\n");
    try testing.expectEqual(@as(u64, 7), line_accepted.input_accepted.id);
    try testing.expectEqualStrings("ok", line_accepted.input_accepted.text);

    const line_delivered = try parseLineBody(arena, .input_delivered, "{\"v\":1,\"seq\":3,\"ts\":1,\"kind\":\"input_delivered\",\"id\":7,\"crc\":\"00000000\"}\n");
    try testing.expectEqual(@as(u64, 7), line_delivered.input_delivered.id);

    const line_withdrawn = try parseLineBody(arena, .input_withdrawn, "{\"v\":1,\"seq\":4,\"ts\":1,\"kind\":\"input_withdrawn\",\"id\":8,\"crc\":\"00000000\"}\n");
    try testing.expectEqual(@as(u64, 8), line_withdrawn.input_withdrawn.id);
}

test "a body missing a required field is rejected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.BadBody, parseBody(arena, .item, ",\"turn\":1"));
    try testing.expectError(error.BadBody, parseBody(arena, .set, ",\"key\":\"nope\",\"value\":1"));
    try testing.expectError(error.BadBody, parseBody(arena, .turn_started, "\"turn\":1"));
}

test "control characters are escaped as JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendJsonString(testing.allocator, &out, "a\x01\"\\b");
    try testing.expectEqualStrings("\"a\\u0001\\\"\\\\b\"", out.items);
}

test "ids follow v1's alphabet and avoid the reserved names" {
    try testing.expect(validId("_-UIdxIkuoLH"));
    try testing.expect(validId("1786460757753-1786460757753277000-ef75d8fd94fdab1"));
    for ([_][]const u8{ "", ".", "..", ".tmp", ".trash", "index.jsonl", "index.lock", "a/b", "a b" }) |id| {
        try testing.expect(!validId(id));
    }
    var id: [new_id_len]u8 = undefined;
    newId(testing.io, &id);
    try testing.expect(validId(&id));
}

test "a fresh id never starts with a dash" {
    // One random id in 64 would start with `-`.
    var id: [new_id_len]u8 = undefined;
    for (0..4096) |_| {
        newId(testing.io, &id);
        try testing.expect(id[0] != '-');
    }
}

test "header parsing never panics on arbitrary bytes" {
    try testing.fuzz({}, fuzzHeader, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_session_schema_header.*) });
}

test "every saved input of the session_schema_header fuzz target starts with the length of the bytes it holds, within its buffer" {
    try testing_corpus.expectSavedSlicesWithin(@import("build_options").fuzz_corpus_session_schema_header, schema_header_buffer_bytes);
}

/// The most bytes of a header `fuzzHeader` reads. A longer one reads as empty.
const schema_header_buffer_bytes = 256;

fn fuzzHeader(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [schema_header_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    const bytes = buffer[0..len];
    if (parseHeader(bytes)) |h| {
        try testing.expect(h.len <= bytes.len);
        try testing.expect(h.seq >= 1 and h.v >= 1);
    } else |_| {}
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    if (rawElements(arena_state.allocator(), bytes)) |_| {} else |_| {}
}

test "the Fields fast path gives the strict parse's fields for every object that parse accepts" {
    try testing.fuzz({}, fuzzFieldsAgree, .{ .corpus = &(.{""} ++ @import("build_options").fuzz_corpus_session_fields_agree.*) });
}

const fields_fuzz_bytes = 8 * 1024;
const fields_fuzz_max_levels = 70;
const fields_fuzz_max_shallow = 3;

fn fuzzFieldsAgree(_: void, smith: *testing.Smith) anyerror!void {
    var buffer: [fields_fuzz_bytes]u8 = undefined;
    try checkFieldsAgree(fuzzFieldsObject(smith, &buffer));
}

/// The fast path must agree with the strict parse whenever the strict parse
/// accepts. Otherwise it may refuse, but it must not crash.
fn checkFieldsAgree(object: []const u8) anyerror!void {
    var strict_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer strict_arena.deinit();
    const strict: ?Fields = Fields.parseObjectStrict(strict_arena.allocator(), object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadBody => null,
    };

    var split_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer split_arena.deinit();
    const split: ?Fields = Fields.splitObject(split_arena.allocator(), object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unusual => null,
    };

    const accepted = strict orelse return;
    if (split) |fast| {
        if (!sameFields(fast, accepted)) return error.FastPathDisagrees;
    }
    var parse_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer parse_arena.deinit();
    const parsed = try Fields.parseObject(parse_arena.allocator(), object);
    if (!sameFields(parsed, accepted)) return error.FastPathDisagrees;
}

fn sameFields(a: Fields, b: Fields) bool {
    if (a.names.len != b.names.len or a.values.len != b.values.len) return false;
    for (a.names, b.names, a.values, b.values) |an, bn, av, bv| {
        if (!std.mem.eql(u8, an, bn) or !std.mem.eql(u8, av, bv)) return false;
    }
    return true;
}

/// Fills `buf` with one object's text, as this module writes it when the
/// fuzzer chooses it, and returns the written bytes.
fn fuzzFieldsObject(smith: *testing.Smith, buf: []u8) []const u8 {
    var f: FieldsFuzzer = .{ .buf = buf, .smith = smith, .spaced = smith.boolWeighted(7, 1) };
    f.object(smith.valueRangeAtMost(u8, 0, 30), 0);
    if (smith.boolWeighted(3, 1)) f.damage();
    return f.buf[0..f.len];
}

/// Writes one object's text into `buf` from the fuzzer's choices. Writing
/// stops for good once `buf` is full, so a long object is cut short, not
/// overrun. Whitespace appears only in some objects (`spaced`), so most
/// objects are in the form the fast path accepts.
const FieldsFuzzer = struct {
    buf: []u8,
    len: usize = 0,
    full: bool = false,
    smith: *testing.Smith,
    spaced: bool,

    fn put(f: *FieldsFuzzer, bytes: []const u8) void {
        if (f.full) return;
        if (bytes.len > f.buf.len - f.len) {
            f.full = true;
            return;
        }
        @memcpy(f.buf[f.len..][0..bytes.len], bytes);
        f.len += bytes.len;
    }

    fn byte(f: *FieldsFuzzer, b: u8) void {
        f.put(&.{b});
    }

    fn gap(f: *FieldsFuzzer) void {
        if (!f.spaced or !f.smith.boolWeighted(2, 1)) return;
        const spaces = json_space;
        f.byte(spaces[f.smith.index(spaces.len)]);
    }

    fn object(f: *FieldsFuzzer, count: usize, depth: usize) void {
        f.byte('{');
        f.gap();
        f.members(count, depth);
        f.gap();
        f.byte('}');
    }

    fn members(f: *FieldsFuzzer, count: usize, depth: usize) void {
        for (0..count) |i| {
            if (i > 0) {
                f.gap();
                f.byte(',');
                f.gap();
            }
            f.name();
            f.gap();
            f.byte(':');
            f.gap();
            f.value(depth);
        }
    }

    fn name(f: *FieldsFuzzer) void {
        const plain = [_][]const u8{ "a", "b", "c", "ab", "bc", "cc", "abc" };
        const escaped = [_][]const u8{ "\\u0061", "a\\\"b", "\\\"" };
        const names: []const []const u8 = if (f.smith.boolWeighted(15, 1)) &plain else &escaped;
        f.byte('"');
        f.put(names[f.smith.index(names.len)]);
        f.byte('"');
    }

    fn value(f: *FieldsFuzzer, depth: usize) void {
        if (depth >= fields_fuzz_max_shallow) return f.scalar();
        switch (f.smith.valueRangeAtMost(u8, 0, 9)) {
            0...5 => f.scalar(),
            6, 7 => f.array(depth),
            8 => f.object(f.smith.valueRangeAtMost(u8, 0, 3), depth + 1),
            else => f.deep(),
        }
    }

    fn array(f: *FieldsFuzzer, depth: usize) void {
        f.byte('[');
        const count = f.smith.valueRangeAtMost(u8, 0, 3);
        for (0..count) |i| {
            if (i > 0) f.byte(',');
            f.value(depth + 1);
        }
        f.byte(']');
    }

    fn scalar(f: *FieldsFuzzer) void {
        switch (f.smith.valueRangeAtMost(u8, 0, 9)) {
            0 => f.integer(),
            1 => {
                f.byte('-');
                f.integer();
            },
            2 => {
                f.integer();
                f.byte('.');
                f.digits(f.smith.valueRangeAtMost(u8, 1, 3));
            },
            3 => {
                f.integer();
                f.byte(if (f.smith.boolWeighted(1, 1)) 'e' else 'E');
                if (f.smith.boolWeighted(1, 1)) f.byte("+-"[f.smith.index(2)]);
                f.digits(f.smith.valueRangeAtMost(u8, 1, 2));
            },
            4 => f.put("true"),
            5 => f.put("false"),
            6 => f.put("null"),
            else => f.string(),
        }
    }

    fn integer(f: *FieldsFuzzer) void {
        if (!f.smith.boolWeighted(9, 1)) return f.byte('0');
        f.byte("123456789"[f.smith.index(9)]);
        f.digits(f.smith.valueRangeAtMost(u8, 0, 3));
    }

    fn digits(f: *FieldsFuzzer, count: u8) void {
        for (0..count) |_| f.byte("0123456789"[f.smith.index(10)]);
    }

    fn string(f: *FieldsFuzzer) void {
        const tokens = [_][]const u8{ "a", "b c", "\\\"", "\\\\", "\\n", "\\u00e9", "\xc3\xa9", "[", "]", "{", "}", ",", ":" };
        f.byte('"');
        for (0..f.smith.valueRangeAtMost(u8, 0, 6)) |_| f.put(tokens[f.smith.index(tokens.len)]);
        f.byte('"');
    }

    /// A chain of 1 to 70 levels, each an array or an object, around a scalar.
    fn deep(f: *FieldsFuzzer) void {
        const levels = f.smith.valueRangeAtMost(u8, 1, fields_fuzz_max_levels);
        var arrays: [fields_fuzz_max_levels]bool = undefined;
        for (0..levels) |level| {
            arrays[level] = f.smith.boolWeighted(1, 1);
            if (arrays[level]) f.byte('[') else f.put("{\"a\":");
        }
        f.scalar();
        var level = levels;
        while (level > 0) {
            level -= 1;
            f.byte(if (arrays[level]) ']' else '}');
        }
    }

    /// One damage step: swap a closer for the other kind, delete a byte,
    /// insert a byte, or cut the text short.
    fn damage(f: *FieldsFuzzer) void {
        switch (f.smith.index(4)) {
            0 => f.swapCloser(),
            1 => f.deleteByte(),
            2 => f.insertByte(),
            else => f.cut(),
        }
    }

    fn swapCloser(f: *FieldsFuzzer) void {
        var closers: usize = 0;
        for (f.buf[0..f.len]) |ch| {
            if (ch == ']' or ch == '}') closers += 1;
        }
        if (closers == 0) return;
        var pick = f.smith.index(closers);
        for (f.buf[0..f.len]) |*ch| {
            if (ch.* != ']' and ch.* != '}') continue;
            if (pick == 0) {
                ch.* = if (ch.* == ']') '}' else ']';
                return;
            }
            pick -= 1;
        }
    }

    fn deleteByte(f: *FieldsFuzzer) void {
        if (f.len == 0) return;
        const at = f.smith.index(f.len);
        for (f.buf[at .. f.len - 1], f.buf[at + 1 .. f.len]) |*dst, src| dst.* = src;
        f.len -= 1;
    }

    fn insertByte(f: *FieldsFuzzer) void {
        const table = "[]{}\",:abz";
        if (f.len == f.buf.len) return;
        const at = f.smith.index(f.len + 1);
        var i = f.len;
        while (i > at) : (i -= 1) f.buf[i] = f.buf[i - 1];
        f.buf[at] = table[f.smith.index(table.len)];
        f.len += 1;
    }

    fn cut(f: *FieldsFuzzer) void {
        if (f.len > 0) f.len = f.smith.index(f.len);
    }
};

test "rawElements refuses an array that closes with another bracket or ends early" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const broken = [_][]const u8{ "[\"S256\"}", "[1}", "[}", "[[1}]", "[\"a\"", "[", "[\"a\"," };
    for (broken) |array| try testing.expectError(error.BadBody, rawElements(arena_state.allocator(), array));
}

test "rawElements returns each element's raw bytes from a valid array" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const elements = try rawElements(arena, "[[1,[2]],{\"k\":\"v\\u0041\"},\"e\\\"s\",true,null,-1.5e3]");
    const expected = [_][]const u8{ "[1,[2]]", "{\"k\":\"v\\u0041\"}", "\"e\\\"s\"", "true", "null", "-1.5e3" };
    try testing.expectEqual(expected.len, elements.len);
    for (expected, elements) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(@as(usize, 0), (try rawElements(arena, "[]")).len);
}

test "a text field reads only from a JSON string of valid UTF-8, at any depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A parse of text also takes an array of numbers as its bytes, and the
    // fast path took a string's bytes as they were: neither is text fx can
    // write again (`appendJsonString`).
    // Inside a list or an object, bytes that are valid UTF-8, such as a
    // terminal's escape sequence, are still not text fx wrote.
    const f = try Fields.parseObject(arena, "{\"array\":[255],\"escape\":[27,91,50,74],\"raw\":\"/wn\x8f\xb8\",\"text\":\"/w\",\"list\":[[255]],\"list_escape\":[[27,91,50,74]],\"names\":[\"a\",\"b\"],\"origin\":{\"id\":[255],\"seq\":1},\"origin_escape\":{\"id\":[27,91,50,74],\"seq\":1},\"origin_text\":{\"id\":\"p\",\"seq\":1}," ++
        "\"images\":[{\"id\":1,\"path\":[47,119],\"media_type\":\"image/png\",\"snapshot_path\":\"/s\",\"snapshot_sha256\":\"h\"}],\"images_text\":[{\"id\":1,\"path\":\"/w\",\"media_type\":\"image/png\",\"snapshot_path\":\"/s\",\"snapshot_sha256\":\"h\"}]}");
    try std.testing.expectError(error.BadBody, f.opt([]const u8, "array"));
    try std.testing.expectError(error.BadBody, f.opt([]const u8, "escape"));
    try std.testing.expectError(error.BadBody, f.opt([]const u8, "raw"));
    try std.testing.expectEqualStrings("/w", (try f.opt([]const u8, "text")).?);
    try std.testing.expectError(error.BadBody, f.opt([]const []const u8, "list"));
    try std.testing.expectError(error.BadBody, f.opt([]const []const u8, "list_escape"));
    try std.testing.expectEqual(@as(usize, 2), (try f.opt([]const []const u8, "names")).?.len);
    try std.testing.expectError(error.BadBody, f.opt(ForkOrigin, "origin"));
    try std.testing.expectError(error.BadBody, f.opt(ForkOrigin, "origin_escape"));
    try std.testing.expectEqualStrings("p", (try f.opt(ForkOrigin, "origin_text")).?.id);
    try std.testing.expectError(error.BadBody, f.opt([]const Body.InputAcceptedImage, "images"));
    try std.testing.expectEqualStrings("/w", (try f.opt([]const Body.InputAcceptedImage, "images_text")).?[0].path);
}

test "a text in a byte array, a fixed list, a pointer or a tagged union reads only from a JSON string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Choice = union(enum) { name: []const u8, count: u64 };
    // Each as fx writes it, then with its text as an array of numbers.
    const f = try Fields.parseObject(arena, "{\"code\":\"abcd\",\"code_bytes\":[97,98,99,100],\"pair\":[\"a\",\"b\"],\"pair_bytes\":[[97],\"b\"],\"name\":{\"name\":\"x\"},\"name_bytes\":{\"name\":[120]},\"count\":{\"count\":3},\"boxed\":\"p\",\"boxed_bytes\":[112]}");
    const code = (try f.opt([4]u8, "code")).?;
    try std.testing.expectEqualStrings("abcd", &code);
    try std.testing.expectError(error.BadBody, f.opt([4]u8, "code_bytes"));
    try std.testing.expectEqualStrings("b", (try f.opt([2][]const u8, "pair")).?[1]);
    try std.testing.expectError(error.BadBody, f.opt([2][]const u8, "pair_bytes"));
    try std.testing.expectEqualStrings("x", (try f.opt(Choice, "name")).?.name);
    try std.testing.expectError(error.BadBody, f.opt(Choice, "name_bytes"));
    try std.testing.expectEqual(@as(u64, 3), (try f.opt(Choice, "count")).?.count);
    try std.testing.expectEqualStrings("p", (try f.opt(*const []const u8, "boxed")).?.*);
    try std.testing.expectError(error.BadBody, f.opt(*const []const u8, "boxed_bytes"));
}

test "a type that refers to itself is checked at every depth it reaches" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A list with no text, a list with a name in each node, and a tree.
    const Link = struct { n: u8, next: ?*const @This() = null };
    const Named = struct { name: []const u8, next: ?*const @This() = null };
    const Tree = union(enum) { leaf: []const u8, branch: []const @This() };
    const f = try Fields.parseObject(arena, "{\"links\":{\"n\":1,\"next\":{\"n\":2}},\"names\":{\"name\":\"a\",\"next\":{\"name\":\"b\"}},\"names_bytes\":{\"name\":\"a\",\"next\":{\"name\":[98]}},\"tree\":{\"branch\":[{\"leaf\":\"a\"},{\"branch\":[{\"leaf\":\"b\"}]}]},\"tree_bytes\":{\"branch\":[{\"leaf\":\"a\"},{\"branch\":[{\"leaf\":[98]}]}]}}");
    try std.testing.expectEqual(@as(u8, 2), (try f.opt(Link, "links")).?.next.?.n);
    try std.testing.expectEqualStrings("b", (try f.opt(Named, "names")).?.next.?.name);
    try std.testing.expectError(error.BadBody, f.opt(Named, "names_bytes"));
    try std.testing.expectEqualStrings("b", (try f.opt(Tree, "tree")).?.branch[1].branch[0].leaf);
    try std.testing.expectError(error.BadBody, f.opt(Tree, "tree_bytes"));
}

test "the walk of a type finds a type that parses itself after text, in every shape that holds fields or items" {
    const Custom = struct {
        raw: []const u8,
        pub fn jsonParse(_: std.mem.Allocator, _: anytype, _: std.json.ParseOptions) !@This() {
            return error.UnexpectedToken;
        }
    };
    // Each pairs a type with the type in it that parses itself, `void` for none.
    inline for (.{
        .{ struct { name: []const u8, custom: Custom }, Custom },
        .{ struct { custom: Custom, name: []const u8 }, Custom },
        .{ union(enum) { name: []const u8, custom: Custom }, Custom },
        .{ struct { []const u8, Custom }, Custom },
        .{ struct { name: []const u8, extra: std.json.Value }, std.json.Value },
        .{ @Vector(2, *const Custom), Custom },
        .{ struct { name: []const u8, count: u64 }, void },
    }) |case| {
        const walk = comptime walkText(case[0], &.{});
        try std.testing.expect(comptime (walk.self_parser orelse void) == case[1]);
    }
    try std.testing.expect(comptime walkText(struct { name: []const u8, count: u64 }, &.{}).text);
    try std.testing.expect(!comptime walkText(struct { count: u64, rgb: @Vector(3, u8) }, &.{}).text);
}

test "a text in a tuple or a vector reads only from a JSON string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Pair = struct { []const u8, u64 };
    const Boxes = @Vector(2, *const []const u8);
    // A vector of bytes is read from numbers, also beside a text.
    const Swatch = struct { name: []const u8, rgb: @Vector(3, u8) };
    // Each as fx writes it, then with a text as an array of numbers, then a tuple of the wrong length.
    const f = try Fields.parseObject(arena, "{\"pair\":[\"hello\",42],\"pair_bytes\":[[104],42],\"pair_long\":[\"hello\",42,1],\"boxes\":[\"a\",\"b\"],\"boxes_bytes\":[[255],\"b\"],\"swatch\":{\"name\":\"x\",\"rgb\":[1,2,3]}}");
    const pair = (try f.opt(Pair, "pair")).?;
    try std.testing.expectEqualStrings("hello", pair[0]);
    try std.testing.expectEqual(@as(u64, 42), pair[1]);
    try std.testing.expectError(error.BadBody, f.opt(Pair, "pair_bytes"));
    try std.testing.expectError(error.BadBody, f.opt(Pair, "pair_long"));
    const boxes = (try f.opt(Boxes, "boxes")).?;
    try std.testing.expectEqualStrings("b", boxes[1].*);
    try std.testing.expectError(error.BadBody, f.opt(Boxes, "boxes_bytes"));
    const swatch = (try f.opt(Swatch, "swatch")).?;
    try std.testing.expectEqualStrings("x", swatch.name);
    try std.testing.expectEqual(@as(u8, 3), swatch.rgb[2]);
}

/// A struct nested `depth` levels deep with a text at every level, first or
/// after the nested one, or only at the deepest level.
fn DeepText(comptime depth: usize, comptime shape: enum { text_first, text_last, text_at_leaf }) type {
    if (depth == 0) return struct { name: []const u8 };
    const Child = DeepText(depth - 1, shape);
    return switch (shape) {
        .text_first => struct { name: []const u8, child: Child },
        .text_last => struct { child: Child, name: []const u8 },
        .text_at_leaf => struct { child: Child },
    };
}

test "a text 64 levels deep reads only from a JSON string, whatever the field order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const depth = 64;
    inline for (.{ .text_first, .text_last, .text_at_leaf }) |shape| {
        const T = DeepText(depth, shape);
        var json: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "{\"ok\":", ",\"bytes\":" }, [_][]const u8{ "\"leaf\"", "[108]" }) |key, leaf| {
            try json.appendSlice(arena, key);
            for (0..depth) |_| try json.appendSlice(arena, if (shape == .text_first) "{\"name\":\"a\",\"child\":" else "{\"child\":");
            try json.appendSlice(arena, "{\"name\":");
            try json.appendSlice(arena, leaf);
            try json.append(arena, '}');
            for (0..depth) |_| try json.appendSlice(arena, if (shape == .text_last) ",\"name\":\"a\"}" else "}");
        }
        try json.append(arena, '}');
        const f = try Fields.parseObject(arena, json.items);
        try std.testing.expect(try f.opt(T, "ok") != null);
        try std.testing.expectError(error.BadBody, f.opt(T, "bytes"));
    }
}

const MutualText = struct {
    const A = struct { name: []const u8, b: ?*const B = null };
    const B = struct { tag: []const u8, a: ?*const A = null };
};

test "a text reads only from a JSON string beside a tag with no value, in an empty byte array, a sentinel slice, two types that refer to each other and under an escaped key" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Maybe = union(enum) { none: void, name: []const u8 };
    const Named = struct { name: []const u8 };
    const f = try Fields.parseObject(arena, "{\"none\":{\"none\":{}},\"maybe_bytes\":{\"name\":[120]},\"empty\":\"\",\"empty_list\":[],\"zero\":\"ab\",\"zero_bytes\":[97,98],\"chain\":{\"name\":\"a\",\"b\":{\"tag\":\"t\",\"a\":{\"name\":\"c\"}}},\"chain_bytes\":{\"name\":\"a\",\"b\":{\"tag\":\"t\",\"a\":{\"name\":[99]}}},\"escaped\":{\"\\u006eame\":\"x\"},\"escaped_bytes\":{\"\\u006eame\":[120]}}");
    try std.testing.expect((try f.opt(Maybe, "none")).? == .none);
    try std.testing.expectError(error.BadBody, f.opt(Maybe, "maybe_bytes"));
    try std.testing.expectEqual(@as(usize, 0), (try f.opt([0]u8, "empty")).?.len);
    try std.testing.expectError(error.BadBody, f.opt([0]u8, "empty_list"));
    try std.testing.expectEqualStrings("ab", (try f.opt([:0]const u8, "zero")).?);
    try std.testing.expectError(error.BadBody, f.opt([:0]const u8, "zero_bytes"));
    try std.testing.expectEqualStrings("c", (try f.opt(MutualText.A, "chain")).?.b.?.a.?.name);
    try std.testing.expectError(error.BadBody, f.opt(MutualText.A, "chain_bytes"));
    try std.testing.expectEqualStrings("x", (try f.opt(Named, "escaped")).?.name);
    try std.testing.expectError(error.BadBody, f.opt(Named, "escaped_bytes"));
}

test "jsonText reads one whole JSON string, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("ok", (try jsonText(arena, " \"ok\" ")).?);
    try std.testing.expectEqualStrings("a\"b", (try jsonText(arena, "\"a\\\"b\"")).?);
    // Two strings, and a quote no backslash escapes: the full parse refuses
    // both, so no text is read from them.
    try std.testing.expectEqual(@as(?[]const u8, null), try jsonText(arena, "\"a\" \"b\""));
    try std.testing.expectEqual(@as(?[]const u8, null), try jsonText(arena, "\"a\"b\""));
    try std.testing.expectEqual(@as(?[]const u8, null), try jsonText(arena, "[97]"));
}

test "Fields fast paths decode exactly what the full parse decodes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const E = enum { app, ask };
    const Cases = struct {
        fn check(comptime T: type, a: std.mem.Allocator, raw: []const u8) !void {
            const full: ?T = std.json.parseFromSliceLeaky(T, a, raw, .{}) catch null;
            if (fastValue(T, raw)) |got| try std.testing.expectEqual(full orelse return error.FastAcceptedInvalid, got);
        }
        /// `jsonText`'s fast path.
        fn checkString(a: std.mem.Allocator, raw: []const u8) !void {
            const full: ?[]const u8 = std.json.parseFromSliceLeaky([]const u8, a, raw, .{}) catch null;
            if (plainString(raw)) |got| try std.testing.expectEqualStrings(full orelse return error.FastAcceptedInvalid, got);
        }
    };
    for ([_][]const u8{ "0", "7", "18446744073709551615", "18446744073709551616", "01", "-1", "1.5", "1e3", "" }) |raw| try Cases.check(u64, arena, raw);
    for ([_][]const u8{ "true", "false", "null", "1" }) |raw| try Cases.check(bool, arena, raw);
    for ([_][]const u8{ "\"app\"", "\"ask\"", "\"sdk\"", "\"a\\u0070p\"", "3" }) |raw| try Cases.check(E, arena, raw);
    for ([_][]const u8{ "\"plain\"", "\"\"", "\"with \\\"quote\\\" inside\"", "\"tab\\t\"", "\"caf\u{e9}\"", "\"/wn\x8f\xb8\"", "\"a\x01b\"", "\"a\" \"b\"", "\"a\"b\"" }) |raw| try Cases.checkString(arena, raw);
    // Every fast answer above was checked; these must take the fast path.
    try std.testing.expectEqual(@as(?u64, 42), fastValue(u64, "42"));
    try std.testing.expectEqualStrings("plain", plainString("\"plain\"").?);
    try std.testing.expect(plainString("\"a\\nb\"") == null);
}

test "Fields fast path refuses damaged brackets, and agrees with the strict parse on every object that parse accepts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Same = struct {
        fn check(a: std.mem.Allocator, object: []const u8) !void {
            const want = Fields.parseObjectStrict(a, object);
            const got = Fields.parseObject(a, object);
            if (want) |w| {
                const g = try got;
                try std.testing.expectEqual(w.names.len, g.names.len);
                for (w.names, g.names, w.values, g.values) |wn, gn, wv, gv| {
                    try std.testing.expectEqualStrings(wn, gn);
                    try std.testing.expectEqualStrings(wv, gv);
                }
            } else |want_err| {
                try std.testing.expectError(want_err, got);
            }
        }
    };
    const damaged = [_][]const u8{
        "{\"a\":[1}",
        "{\"a\":[}",
        "{\"a\":[\"x\"}",
        "{\"b\":1,\"a\":[1,2}",
        "{\"a\":{\"b\":[1}}",
        "{\"a\":[{\"b\":1}}",
        "{\"a\":{\"b\":1]}",
        "{\"a\":{\"b\":1}",
    };
    for (damaged) |object| {
        try std.testing.expectError(error.Unusual, Fields.splitObject(arena, object));
        try Same.check(arena, object);
    }
    const nested = [_][]const u8{
        "{\"a\":[{\"b\":[1,{\"c\":[]}]}],\"d\":{\"e\":[2]}}",
        "{\"s\":\"x]}\",\"t\":[\"]\",\"}\"],\"u\":\"q\\\"]\"}",
        "{\"n\":[\"a\\\"[\",\"b\"],\"m\":{\"k\":\"}\"}}",
    };
    for (nested) |object| {
        _ = try Fields.splitObject(arena, object);
        try Same.check(arena, object);
    }
    const first = try Fields.splitObject(arena, nested[0]);
    try std.testing.expectEqualStrings("{\"e\":[2]}", first.raw("d").?);
    const deep = comptime blk: {
        var open: []const u8 = "";
        var close: []const u8 = "";
        for (0..65) |_| {
            open = open ++ "[";
            close = close ++ "]";
        }
        break :blk "{\"a\":" ++ open ++ "1" ++ close ++ "}";
    };
    try std.testing.expectError(error.Unusual, Fields.splitObject(arena, deep));
    try Same.check(arena, deep);
    // Whitespace beside a scalar value: the strict path trims it from the value,
    // so the fast path must refuse the object.
    for ([_][]const u8{ "{\"a\": 1}", "{\"a\":1 }", "{\"a\":1 ,\"b\":2}", "{\"a\": \"x\"}", "{\"a\":\t[1]}", "{\"a\":true\n}" }) |spaced| {
        try std.testing.expectError(error.Unusual, Fields.splitObject(arena, spaced));
        try Same.check(arena, spaced);
    }
    const deepest = comptime blk: {
        var open: []const u8 = "";
        var close: []const u8 = "";
        for (0..64) |_| {
            open = open ++ "[";
            close = close ++ "]";
        }
        break :blk "{\"a\":" ++ open ++ "1" ++ close ++ "}";
    };
    // Exactly 64 levels still takes the fast path.
    _ = try Fields.splitObject(arena, deepest);
    try Same.check(arena, deepest);
    // A sibling of the other kind at the same depth: its `{` clears the bit
    // that the `[` before it set, so the `]` that follows cannot close it.
    const sibling = "{\"a\":[[1],{\"b\":2]]}";
    try std.testing.expectError(error.Unusual, Fields.splitObject(arena, sibling));
    try Same.check(arena, sibling);
    // The stated limit: damage inside a value, which a line fx wrote never
    // holds, reaches the caller as fields that the strict parse refuses.
    for ([_][]const u8{ "{\"a\":tue}", "{\"a\":-400806[.022}", "{\"a\":\"\\u0}001\"}", "{\"a\":{\"b\" 1}}", "{\"a\":{b:1}}" }) |object| {
        try std.testing.expectError(error.BadBody, Fields.parseObjectStrict(arena, object));
        _ = try Fields.splitObject(arena, object);
    }
}

/// Nesting deeper than the fast path's 64 levels and than the 1,032 that the
/// JSON scanner's first stack block holds, so `skipValue` grows the stack.
const deep_levels = 1200;

/// `levels` nested arrays around `1`, owned by the caller.
fn nestedArrays(gpa: std.mem.Allocator, levels: usize) ![]u8 {
    const text = try gpa.alloc(u8, 2 * levels + 1);
    @memset(text[0..levels], '[');
    text[levels] = '1';
    @memset(text[levels + 1 ..], ']');
    return text;
}

test "the strict object parse reports running out of memory, not a broken body" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator, object: []const u8) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            _ = try Fields.parseObject(arena_state.allocator(), object);
        }
    };
    // An escaped name makes the scanner copy it.
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{"{ \"\\u0061\" : [1, {\"b\": \"x\"}], \"c\": \"y\" }"});
    const deep = try nestedArrays(testing.allocator, deep_levels);
    defer testing.allocator.free(deep);
    const deep_object = try std.mem.concat(testing.allocator, u8, &.{ "{\"a\":", deep, "}" });
    defer testing.allocator.free(deep_object);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{deep_object});
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.BadBody, Fields.parseObject(arena_state.allocator(), "{ \"a\" : [1 }"));
}

test "a checked line's strict parse reports running out of memory, not a broken body" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator, line: []const u8) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            _ = try parseLineBody(arena_state.allocator(), .input_accepted, line);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{"{ \"v\": 1, \"seq\": 2, \"ts\": 1, \"kind\": \"input_accepted\", \"id\": 7, \"text\": \"ok\", \"crc\": \"00000000\" }\n"});
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.BadBody, parseLineBody(arena_state.allocator(), .input_accepted, "{ \"v\": 1 ]\n"));
}

test "rawElements reports running out of memory, not a broken body" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator, array: []const u8) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            _ = try rawElements(arena_state.allocator(), array);
        }
    };
    const deep = try nestedArrays(testing.allocator, deep_levels);
    defer testing.allocator.free(deep);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{deep});
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.BadBody, rawElements(arena_state.allocator(), "[1,}"));
}

test "an optional field's full parse reports running out of memory, not a broken body" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const fields: Fields = .{ .arena = arena_state.allocator(), .names = &.{"blobs"}, .values = &.{"[\"a\\nb\"]"} };
            _ = try fields.opt([]const []const u8, "blobs");
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{});
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const damaged: Fields = .{ .arena = arena_state.allocator(), .names = &.{"blobs"}, .values = &.{"[\"a\""} };
    try testing.expectError(error.BadBody, damaged.opt([]const []const u8, "blobs"));
    const wrong_type: Fields = .{ .arena = arena_state.allocator(), .names = &.{"blobs"}, .values = &.{"[1]"} };
    try testing.expectError(error.BadBody, wrong_type.opt([]const []const u8, "blobs"));
}

test "a checked line's escaped string and slice fields report running out of memory, not a broken body" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator, line: []const u8) !void {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const body = try parseLineBody(arena_state.allocator(), .item, line);
            try testing.expectEqualStrings("text", body.item.type);
            try testing.expectEqual(2 + long_blob.len, body.item.blobs[0].len);
            try testing.expect(std.mem.startsWith(u8, body.item.blobs[0], "a\n"));
        }
        // Long enough that decoding it takes a new arena chunk, so a failure lands in the field's own parse.
        const long_blob: [3000]u8 = @splat('b');
    };
    const line = try std.mem.concat(testing.allocator, u8, &.{
        "{\"v\":1,\"seq\":2,\"ts\":1,\"kind\":\"item\",\"turn\":1,\"type\":\"te\\u0078t\",\"data\":{},\"blobs\":[\"a\\n",
        &Case.long_blob,
        "\"],\"crc\":\"00000000\"}\n",
    });
    defer testing.allocator.free(line);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{line});
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.BadBody, parseLineBody(arena_state.allocator(), .item, "{\"v\":1,\"seq\":2,\"ts\":1,\"kind\":\"item\",\"turn\":1,\"type\":\"text\",\"data\":{},\"blobs\":[1],\"crc\":\"00000000\"}\n"));
}

test "validItemType: short lowercase names only" {
    for ([_][]const u8{ "user", "assistant", "tool_call", "tool_result", "steering", "a", "v2", &@as([32]u8, @splat('x')) }) |name| {
        try testing.expect(validItemType(name));
    }
    for ([_][]const u8{ "", &@as([33]u8, @splat('x')), "Steering", "tool-call", "tool call", "caf\u{e9}", "a/b", "\"q\"" }) |name| {
        try testing.expect(!validItemType(name));
    }
}

test "an item line without a type is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.BadBody, parseBody(arena_state.allocator(), .item, ",\"turn\":1,\"data\":{}"));
}

test "input_accepted, input_delivered, and input_withdrawn headers parse as known kinds" {
    const cases = [_][]const u8{
        "input_accepted",
        "input_delivered",
        "input_withdrawn",
    };
    for (cases) |name| {
        var buf: [128]u8 = undefined;
        const line = std.mem.print(&buf, "{{\"v\":1,\"seq\":2,\"ts\":100,\"kind\":\"{s}\"", .{name}) catch unreachable;
        const h = try parseHeader(line);
        try testing.expect(h.kind != null);
        try testing.expectEqualStrings(name, @tagName(h.kind.?));
    }
}

test "a line whose seq or turn has no next value is refused (R3.1)" {
    try testing.expectError(error.BadHeader, parseHeader("{\"v\":1,\"seq\":18446744073709551615,\"ts\":0,\"kind\":\"closed\"}"));
    _ = try parseHeader("{\"v\":1,\"seq\":18446744073709551614,\"ts\":0,\"kind\":\"closed\"}");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.BadBody, parseBody(arena, .turn_started, ",\"turn\":18446744073709551615"));
    const body = try parseBody(arena, .turn_started, ",\"turn\":18446744073709551614");
    try testing.expectEqual(@as(u64, std.math.maxInt(u64) - 1), body.turn_started.turn);
}

test "subagent mention input_accepted mentions read back, and a broken value costs only the mentions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = ",\"id\":3,\"text\":\"ask @reviewer\",\"mentions\":[{\"id\":\"child-1\",\"name\":\"reviewer\",\"relation\":\"child\",\"at\":4}]";
    const body = try parseBody(arena, .input_accepted, fields);
    try std.testing.expectEqualStrings("ask @reviewer", body.input_accepted.text);
    try std.testing.expectEqual(@as(usize, 1), body.input_accepted.mentions.len);
    try std.testing.expectEqualStrings("child-1", body.input_accepted.mentions[0].id);
    const broken = try parseBody(arena, .input_accepted, ",\"id\":3,\"text\":\"ask @reviewer\",\"mentions\":\"oops\"");
    try std.testing.expectEqualStrings("ask @reviewer", broken.input_accepted.text);
    try std.testing.expectEqual(@as(usize, 0), broken.input_accepted.mentions.len);
    // A line with no mentions, as an older fx writes, reads as before.
    const old = try parseBody(arena, .input_accepted, ",\"id\":3,\"text\":\"ask @reviewer\"");
    try std.testing.expectEqual(@as(usize, 0), old.input_accepted.mentions.len);
}

test "subagent mention input_accepted mentions round trip through the writer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    const mentions = [_]Body.InputAcceptedMention{.{ .id = "child \"1\"", .name = "reviewer", .relation = "sibling", .at = 4 }};
    try appendBody(arena, &out, .{ .input_accepted = .{ .id = 9, .text = "ask @reviewer", .mentions = &mentions } });
    const body = try parseBody(arena, .input_accepted, out.items);
    try std.testing.expectEqual(@as(usize, 1), body.input_accepted.mentions.len);
    try std.testing.expectEqualStrings("child \"1\"", body.input_accepted.mentions[0].id);
    try std.testing.expectEqualStrings("sibling", body.input_accepted.mentions[0].relation);
    try std.testing.expectEqual(@as(u64, 4), body.input_accepted.mentions[0].at);

    // A prompt without mentions writes the same bytes as before.
    var plain: std.ArrayList(u8) = .empty;
    try appendBody(arena, &plain, .{ .input_accepted = .{ .id = 9, .text = "ask @reviewer" } });
    try std.testing.expect(std.mem.find(u8, plain.items, "mentions") == null);
}
