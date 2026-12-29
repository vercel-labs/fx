const std = @import("std");
const display_width = @import("display_width.zig");
const mem_utils = @import("mem_utils.zig");
const text_utils = @import("text_utils.zig");
const State = enum { running, completed, stopped, lost };
const ShellResult = struct { state: []const u8, session_id: ?[]const u8 = null, exit_code: ?i64 = null, truncated: bool = false, prose: []const u8, body: []const u8 };
pub fn isToken(v: []const u8) bool {
    for (v) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') return false;
    return v.len > 0;
}
pub noinline fn parse(text: []const u8) ?ShellResult {
    var vals: [20]?[]const u8 = @splat(null);
    return parseInto(text, &vals);
}
noinline fn parseInto(text: []const u8, vals: *[20]?[]const u8) ?ShellResult {
    const sep = if (std.mem.startsWith(u8, text, "state=")) std.mem.find(u8, text, "\n\n") else return null;
    if (if (sep) |i| i + 2 == text.len else text[text.len - 1] == '\n') return null;
    const header, const body = if (sep) |i| .{ text[0..i], text[i + 2 ..] } else .{ text, "" };
    const line1, const prose = if (std.mem.findScalar(u8, header, '\n')) |i| .{ header[0..i], header[i + 1 ..] } else .{ header, "" };
    var toks = std.mem.splitScalar(u8, line1, ' ');
    const state = @tagName(std.meta.stringToEnum(State, toks.next().?[6..]) orelse return null);
    var prev: u8 = 0;
    while (toks.next()) |tok| {
        const eq = std.mem.findScalar(u8, tok, '=');
        const k = std.meta.stringToEnum(enum(u8) { session_id, backend, persistence, exit_code, signal, indeterminate, duration_ms, running_ms, quiet_ms, accepted_bytes, truncated, incomplete, escaped, handle, @"error" }, if (eq) |i| tok[0..i] else tok) orelse return null;
        const rank, const v = .{ @backingInt(k) + 1, if (eq) |i| tok[i + 1 ..] else "" };
        const ok = if (k == .indeterminate or k == .truncated or k == .incomplete or k == .escaped) eq == null else if (k == .backend) std.mem.eql(u8, v, "captured") or std.mem.eql(u8, v, "tty") else if (k == .persistence) std.mem.eql(u8, v, "process") or std.mem.eql(u8, v, "session") else if (k == .exit_code) okInt(i64, v) else if (k == .signal or k == .accepted_bytes) okInt(u32, v) else if (k == .duration_ms or k == .running_ms or k == .quiet_ms) okInt(u64, v) else isToken(v);
        if (rank <= prev or !ok) return null;
        vals[rank - 1], prev = .{ v, rank };
    }
    if (vals[0] != null and (vals[1] == null or vals[2] == null)) return null;
    var lines = std.mem.tokenizeScalar(u8, prose, '\n');
    prev = 15;
    while (lines.next()) |line| {
        const c = std.mem.find(u8, line, ": ") orelse return null;
        const p = std.meta.stringToEnum(enum(u8) { quiet_notice = 16, retry_guidance = 17, steering_notice = 18, notice = 19 }, line[0..c]) orelse return null;
        const v, const rank = .{ line[c + 2 ..], @backingInt(p) };
        if (v.len == 0 or !text_utils.isTerminalSafe(v) or rank < prev or (rank == prev and p != .notice)) return null;
        vals[rank - 1], prev = .{ v, rank };
    }
    vals[18], vals[19] = .{ body, state };
    return .{ .state = state, .session_id = vals[0], .exit_code = if (vals[3]) |v| std.fmt.parseInt(i64, v, 10) catch null else null, .truncated = vals[10] != null, .prose = prose, .body = body };
}
fn okInt(comptime T: type, v: []const u8) bool {
    return v.len > 0 and v[0] != '+' and !(v.len > 1 and v[0] == '0') and !std.mem.startsWith(u8, v, "-0") and std.mem.findScalar(u8, v, '_') == null and (std.fmt.parseInt(T, v, 10) catch null) != null;
}
pub noinline fn leadingSessionId(text: []const u8) ?[]const u8 {
    const sp = if (std.mem.startsWith(u8, text, "state=")) std.mem.findScalar(u8, text, ' ') orelse return null else return null;
    const end = if (std.meta.stringToEnum(State, text[6..sp]) != null and std.mem.startsWith(u8, text[sp..], " session_id=")) std.mem.findScalarPos(u8, text, sp + 12, ' ') orelse return null else return null;
    return if (isToken(text[sp + 12 .. end])) text[sp + 12 .. end] else null;
}
pub noinline fn writeLine(w: *std.Io.Writer, prefix: []const u8, value: []const u8) std.Io.Writer.Error!void {
    var lines = std.mem.tokenizeScalar(u8, value, '\n');
    while (lines.next()) |line| {
        try w.writeAll(prefix);
        var i: usize = 0;
        while (i < line.len) {
            const n = std.unicode.utf8ByteSequenceLength(line[i]) catch 0;
            const cp: ?u21 = if (n > 0 and i + n <= line.len) display_width.decodeUtf8Sequence(line[i .. i + n]) catch null else null;
            try w.writeAll(if (cp != null and cp.? >= 0x20 and cp.? != 0x7f and !text_utils.isNonPrintingCodepoint(cp.?)) line[i .. i + n] else " ");
            i += if (cp != null) n else 1;
        }
    }
}
pub noinline fn joinNotices(alloc: std.mem.Allocator, prose: []const u8, skip: []const u8) std.mem.Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, prose, '\n');
    while (lines.next()) |raw| if (std.mem.startsWith(u8, raw, "notice: ") and raw.len > 8 and (skip.len == 0 or !std.mem.startsWith(u8, raw[8..], skip))) {
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, raw[8..]);
    };
    return if (out.items.len == 0) null else try out.toOwnedSlice(alloc);
}
pub noinline fn writeAllowlistDigest(out: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!bool {
    var vals: [20]?[]const u8 = @splat(null);
    if (!std.unicode.utf8ValidateSlice((parseInto(text, &vals) orelse return false).body)) return false;
    try out.writeAll("fx.identical-failure-shell.v1\x00");
    for ([_]u8{ 14, 3, 18, 11, 16, 4, 19, 5 }, [_][]const u8{ "error=", "exit_code=", "output_delta=", "output_incomplete=true", "retry_guidance=", "signal=", "state=", "termination_indeterminate=true" }) |i, p| if (vals[i]) |v| try writeField(out, i, p, v, true);
    try out.flush();
    return true;
}
pub noinline fn toLegacyJson(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]u8 {
    var vals: [20]?[]const u8 = @splat(null);
    const r = parseInto(text, &vals) orelse return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinit_writer_allocating(&out);
    for ([_]u8{ 0, 19, 1, 2, 10, 11, 12, 13, 3, 4, 5, 6, 7, 8, 15, 9, 14, 16, 18, 17 }, [_][]const u8{ ",\"session_id\":", ",\"state\":", ",\"backend\":", ",\"persistence\":", ",\"output_truncated\":true", ",\"output_incomplete\":true", ",\"output_terminal_safe\":true", ",\"full_output_handle\":", ",\"exit_code\":", ",\"signal\":", ",\"termination_indeterminate\":true", ",\"duration_ms\":", ",\"running_ms\":", ",\"quiet_ms\":", ",\"quiet_notice\":", ",\"accepted_bytes\":", ",\"error\":", ",\"retry_guidance\":", ",\"output_delta\":", ",\"steering_notice\":" }) |i, p| if (vals[i]) |v| writeField(&out.writer, i, p, v, false) catch return error.OutOfMemory;
    if (try joinNotices(alloc, r.prose, "")) |n| {
        defer alloc.free(n);
        writeField(&out.writer, 0, ",\"notice\":", n, false) catch return error.OutOfMemory;
    }
    out.writer.writeByte('}') catch return error.OutOfMemory;
    out.written()[0] = '{';
    return try out.toOwnedSlice();
}
noinline fn writeField(w: *std.Io.Writer, i: u8, p: []const u8, v: []const u8, nul: bool) std.Io.Writer.Error!void {
    try w.writeAll(p);
    if (i == 3 or i == 4 or (i >= 6 and i <= 9)) try w.writeAll(v) else if (p[p.len - 1] != 'e') try text_utils.writeJsonString(w, v);
    if (nul) try w.writeByte(0);
}
