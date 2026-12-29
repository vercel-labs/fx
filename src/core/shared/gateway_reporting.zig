//! AI Gateway custom reporting headers (dev native only); slices borrow caller storage.
const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");
pub const tags_env = "FX_AI_REPORTING_TAGS";
pub const user_env = "FX_AI_REPORTING_USER";
pub const tags_header = "ai-reporting-tags";
pub const user_header = "ai-reporting-user";
pub const max_headers: usize = 2;
pub const max_tags: usize = 10;
pub const max_tag_bytes: usize = 64;
pub const max_tags_bytes: usize = max_tags * max_tag_bytes + (max_tags - 1);
pub const max_user_bytes: usize = 256;
pub const tags_rule = std.fmt.comptimePrint("1 to {d} comma-separated tags of 1 to {d} printable ASCII bytes with no control characters", .{ max_tags, max_tag_bytes });
pub const user_rule = std.fmt.comptimePrint("1 to {d} printable ASCII bytes with no control characters", .{max_user_bytes});
pub const Storage = if (experiment_build.native) struct { tags: [max_tags_bytes]u8, user: [max_user_bytes]u8 } else void;
pub const Status = enum { unset, valid, empty_tag, too_many_tags, tag_too_long, too_long, invalid_byte };
const ParsedTags = struct { status: Status = .unset, value: []const u8 = "", count: u8 = 0 };
const ParsedUser = struct { status: Status = .unset, value: []const u8 = "" };
pub const Headers = struct { tags: ?[]const u8 = null, user: ?[]const u8 = null, tags_count: u8 = 0 };
pub const Route = enum { gateway_stream, gateway_eval };
fn readEnv() struct { tags: ?[]const u8, user: ?[]const u8 } {
    return .{ .tags = io_mod.getenv(tags_env), .user = io_mod.getenv(user_env) };
}
fn isPrintableAscii(s: []const u8) bool {
    for (s) |b| if (b < 0x20 or b > 0x7e) return false;
    return true;
}
pub fn parseTags(comptime enabled: bool, raw: ?[]const u8, out: *[max_tags_bytes]u8) ParsedTags {
    if (comptime !enabled) return .{};
    const whole = std.mem.trim(u8, raw orelse return .{}, " \t");
    if (whole.len == 0) return .{};
    var it = std.mem.splitScalar(u8, whole, ',');
    var len: usize = 0;
    var count: u8 = 0;
    while (it.next()) |piece| {
        const tag = std.mem.trim(u8, piece, " \t");
        if (tag.len == 0) return .{ .status = .empty_tag };
        if (count == max_tags) return .{ .status = .too_many_tags };
        if (tag.len > max_tag_bytes) return .{ .status = .tag_too_long };
        if (!isPrintableAscii(tag)) return .{ .status = .invalid_byte };
        if (count > 0) out[len] = ',';
        len += @intFromBool(count > 0);
        @memcpy(out[len .. len + tag.len], tag);
        len += tag.len;
        count += 1;
    }
    return .{ .status = .valid, .value = out[0..len], .count = count };
}
pub fn parseUser(comptime enabled: bool, raw: ?[]const u8, out: *[max_user_bytes]u8) ParsedUser {
    if (comptime !enabled) return .{};
    const user = std.mem.trim(u8, raw orelse return .{}, " \t");
    if (user.len == 0) return .{};
    if (user.len > max_user_bytes) return .{ .status = .too_long };
    if (!isPrintableAscii(user)) return .{ .status = .invalid_byte };
    @memcpy(out[0..user.len], user);
    return .{ .status = .valid, .value = out[0..user.len] };
}
noinline fn parseEnv(storage: *Storage) struct { t: ParsedTags = .{}, u: ParsedUser = .{} } {
    const env = readEnv();
    return if (env.tags == null and env.user == null) .{} else .{ .t = parseTags(true, env.tags, &storage.tags), .u = parseUser(true, env.user, &storage.user) };
}
pub noinline fn current(storage: *Storage) Headers {
    if (comptime !experiment_build.native) return .{};
    const r = parseEnv(storage);
    if ((r.t.status != .unset and r.t.status != .valid) or (r.u.status != .unset and r.u.status != .valid)) return .{};
    return .{ .tags = if (r.t.status == .valid) r.t.value else null, .user = if (r.u.status == .valid) r.u.value else null, .tags_count = r.t.count };
}
pub noinline fn validateEnv() struct { tags: Status = .unset, user: Status = .unset } {
    if (comptime !experiment_build.native) return .{};
    var storage: Storage = undefined;
    const r = parseEnv(&storage);
    emitEnvChecked("tags", r.t.status, r.t.count, r.t.value.len);
    emitEnvChecked("user", r.u.status, 0, r.u.value.len);
    return .{ .tags = r.t.status, .user = r.u.status };
}
pub fn appendHeaders(buf: []std.http.Header, headers: Headers) usize {
    std.debug.assert(buf.len >= max_headers);
    if (headers.tags) |v| buf[0] = .{ .name = tags_header, .value = v };
    const n: usize = @intFromBool(headers.tags != null);
    if (headers.user) |v| buf[n] = .{ .name = user_header, .value = v };
    return n + @intFromBool(headers.user != null);
}
pub noinline fn appendCurrentHeaders(buf: []std.http.Header, storage: *Storage, route: Route, trace_ctx: debug_trace.TraceContext) usize {
    if (comptime !experiment_build.native) return 0;
    const h = current(storage);
    emitHeadersResolved(route, trace_ctx, @as(usize, @intFromBool(h.tags != null)) + @intFromBool(h.user != null), h.tags_count, if (h.user) |u| u.len else 0);
    return appendHeaders(buf, h);
}
noinline fn emitEnvChecked(field: []const u8, status: Status, count: usize, bytes: usize) void {
    if (!debug_trace.isScopeEnabled("ai_reporting")) return;
    debug_trace.eventf("ai_reporting", "env_checked", .{}, "v=1 field={s} status={s} count={d} bytes={d}", .{ field, @tagName(status), count, bytes });
}
noinline fn emitHeadersResolved(route: Route, trace_ctx: debug_trace.TraceContext, attached: usize, tags_count: usize, user_bytes: usize) void {
    if (!debug_trace.isScopeEnabled("ai_reporting")) return;
    debug_trace.eventf("ai_reporting", "headers_resolved", trace_ctx, "v=1 route={s} attached={d} tags={d} user={d}", .{ @tagName(route), attached, tags_count, user_bytes });
}
