//! AI Gateway custom reporting headers, compiled out unless `experiment_build.native`.
const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const debug_trace = @import("debug_trace.zig");
pub const tags_header = "ai-reporting-tags";
pub const user_header = "ai-reporting-user";
pub const max_headers: usize = 2;
pub const max_tags: usize = 10;
pub const max_tag_bytes: usize = 64;
pub const max_tags_bytes: usize = max_tags * max_tag_bytes + (max_tags - 1);
pub const max_user_bytes: usize = 256;
/// Caller-owned backing storage; zero-sized when disabled.
pub const Storage = if (experiment_build.native) struct { tags: [max_tags_bytes]u8, user: [max_user_bytes]u8 } else void;
pub const Status = enum { unset, valid, empty_tag, too_many_tags, tag_too_long, too_long, invalid_byte };
const ParsedTags = struct { status: Status = .unset, value: []const u8 = "", count: u8 = 0 };
const ParsedUser = struct { status: Status = .unset, value: []const u8 = "" };
pub const Headers = struct { tags: ?[]const u8 = null, user: ?[]const u8 = null, tags_count: u8 = 0 };
const EnvStatus = struct { tags: Status = .unset, user: Status = .unset };
pub const Route = enum { gateway_stream, gateway_eval };

/// Returned `value` borrows `out`.
pub fn parseTags(comptime enabled: bool, raw: ?[]const u8, out: *[max_tags_bytes]u8) ParsedTags {
    _ = enabled;
    _ = .{ raw, out };
    return .{};
}
/// Returned `value` borrows `out`.
pub fn parseUser(comptime enabled: bool, raw: ?[]const u8, out: *[max_user_bytes]u8) ParsedUser {
    _ = enabled;
    _ = .{ raw, out };
    return .{};
}
/// Returned slices borrow `storage`.
pub fn current(storage: *Storage) Headers {
    _ = storage;
    return .{};
}
pub fn validateEnv() EnvStatus {
    if (comptime !experiment_build.native) return .{};
    emitEnvChecked("tags", .unset, 0, 0);
    emitEnvChecked("user", .unset, 0, 0);
    return .{};
}
/// Written values borrow `headers`.
pub fn appendHeaders(buf: []std.http.Header, headers: Headers) usize {
    _ = .{ buf, headers };
    return 0;
}
/// Resolves into `storage`, appends to `buf`; values borrow `storage`.
pub noinline fn appendCurrentHeaders(buf: []std.http.Header, storage: *Storage, route: Route, trace_ctx: debug_trace.TraceContext) usize {
    if (comptime !experiment_build.native) return 0;
    _ = .{ buf, storage };
    emitHeadersResolved(route, trace_ctx, 0, 0, 0);
    return 0;
}

fn emitEnvChecked(field: []const u8, status: Status, count: usize, bytes: usize) void {
    if (comptime !experiment_build.native) return;
    if (!debug_trace.isScopeEnabled("ai_reporting")) return;
    debug_trace.eventf("ai_reporting", "env_checked", .{}, "v=1 field={s} status={s} count={d} bytes={d}", .{ field, @tagName(status), count, bytes });
}
fn emitHeadersResolved(route: Route, trace_ctx: debug_trace.TraceContext, attached: usize, tags_count: usize, user_bytes: usize) void {
    if (comptime !experiment_build.native) return;
    if (!debug_trace.isScopeEnabled("ai_reporting")) return;
    debug_trace.eventf("ai_reporting", "headers_resolved", trace_ctx, "v=1 route={s} attached={d} tags={d} user={d}", .{ @tagName(route), attached, tags_count, user_bytes });
}
