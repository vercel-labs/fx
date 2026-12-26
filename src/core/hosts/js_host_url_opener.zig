const std = @import("std");
const host = @import("host.zig");
const url_authority = @import("../shared/url_authority.zig");

extern "fx" fn fx_open_url(url_ptr: [*]const u8, url_len: usize) i32;

pub const opener: host.UrlOpener = .{ .open_fn = open };

fn open(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    url: []const u8,
) host.UrlOpenError!bool {
    return openWith(fx_open_url, url);
}

fn openWith(call: anytype, url: []const u8) bool {
    if (!url_authority.isAllowedOpenUrl(url)) return false;
    return call(url.ptr, url.len) == 1;
}

test "JS host URL opener keeps the manual fallback without a handler" {
    const NoHandler = struct {
        fn call(_: [*]const u8, _: usize) i32 {
            return 0;
        }
    };
    try std.testing.expect(!openWith(NoHandler.call, "https://vercel.test/login"));
}

test "JS host URL opener blocks disallowed URLs before calling the host" {
    const Recorder = struct {
        var calls: usize = 0;

        fn call(_: [*]const u8, _: usize) i32 {
            calls += 1;
            return 1;
        }
    };
    Recorder.calls = 0;
    for ([_][]const u8{ "file:///tmp/probe", "-n", "http://example.com", "javascript:void(0)" }) |rejected| {
        try std.testing.expect(!openWith(Recorder.call, rejected));
    }
    try std.testing.expectEqual(@as(usize, 0), Recorder.calls);
    try std.testing.expect(openWith(Recorder.call, "https://vercel.test/login"));
    try std.testing.expectEqual(@as(usize, 1), Recorder.calls);
}
