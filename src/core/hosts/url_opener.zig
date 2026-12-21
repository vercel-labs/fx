//! Native system URL opener behind the host.UrlOpener contract. Opens a URL
//! in the user's default browser via the platform launcher; shared by
//! authentication and user-consented URL flows.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("host.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");
const url_authority = @import("../shared/url_authority.zig");

const Allocator = std.mem.Allocator;

pub const native_opener = host.UrlOpener{
    .open_fn = openUrlForHost,
};

fn openUrlForHost(_: ?*anyopaque, alloc: Allocator, url: []const u8) host.UrlOpenError!bool {
    return openUrl(alloc, url);
}

fn openUrl(alloc: Allocator, url: []const u8) Allocator.Error!bool {
    return launchUrl(alloc, url, builtin.target.os.tag, .{}) == .opened;
}

const LaunchResult = struct {
    term: std.process.Child.Term,
};

const LaunchFn = *const fn (*anyopaque, Allocator, []const []const u8) anyerror!LaunchResult;

const Launcher = struct {
    ctx: *anyopaque = undefined,
    launch: LaunchFn = launchActual,
};

const LaunchOutcome = enum {
    opened,
    failed,
    unsupported,
};

fn launchActual(_: *anyopaque, arena: Allocator, argv: []const []const u8) anyerror!LaunchResult {
    const result = try process_group.runChild(arena, io_mod.getIo(), .{ .argv = argv });
    defer arena.free(result.stdout);
    defer arena.free(result.stderr);
    return .{ .term = result.term };
}

/// Delegates to `url_authority.isAllowedOpenUrl` so native and JS host openers
/// enforce the same scheme, authority, and control-byte rules (`RULES.md` R1.8, R4.4).
fn isAllowedUrl(url: []const u8) bool {
    return url_authority.isAllowedOpenUrl(url);
}

fn launchUrl(
    alloc: Allocator,
    url: []const u8,
    os_tag: std.Target.Os.Tag,
    launcher: Launcher,
) LaunchOutcome {
    if (!isAllowedUrl(url)) {
        debug_trace.logf("core", "url opener refused disallowed url", .{});
        return .failed;
    }
    var macos_argv = [_][]const u8{ "open", url };
    var linux_argv = [_][]const u8{ "xdg-open", url };
    const argv: []const []const u8 = switch (os_tag) {
        .macos => &macos_argv,
        .linux => &linux_argv,
        else => return .unsupported,
    };

    const result = launcher.launch(launcher.ctx, alloc, argv) catch |err| {
        debug_trace.logf("core", "url opener launcher failed err={s}", .{@errorName(err)});
        return .failed;
    };
    switch (result.term) {
        .exited => |code| if (code == 0) return .opened,
        else => {},
    }

    logUnsuccessfulTerm(result.term);
    return .failed;
}

fn logUnsuccessfulTerm(term: std.process.Child.Term) void {
    switch (term) {
        .exited => |code| debug_trace.logf("core", "url opener unsuccessful term=exited exit_code={d}", .{code}),
        .signal => |sig| debug_trace.logf("core", "url opener unsuccessful term=signal signal={d}", .{@backingInt(sig)}),
        .stopped => |sig| debug_trace.logf("core", "url opener unsuccessful term=stopped signal={d}", .{@backingInt(sig)}),
        .unknown => |code| debug_trace.logf("core", "url opener unsuccessful term=unknown status={d}", .{code}),
    }
}

const MockLauncher = struct {
    argv_joined: std.ArrayList(u8) = .empty,
    result: anyerror!LaunchResult = .{ .term = .{ .exited = 0 } },

    fn launch(raw: *anyopaque, alloc: Allocator, argv: []const []const u8) anyerror!LaunchResult {
        const self: *MockLauncher = @ptrCast(@alignCast(raw));
        for (argv, 0..) |arg, i| {
            if (i > 0) try self.argv_joined.append(alloc, ' ');
            try self.argv_joined.appendSlice(alloc, arg);
        }
        return self.result;
    }

    fn launcher(self: *MockLauncher) Launcher {
        return .{ .ctx = self, .launch = launch };
    }

    fn deinit(self: *MockLauncher, alloc: Allocator) void {
        self.argv_joined.deinit(alloc);
    }
};

test "url opener selects the platform launcher argv without passing --" {
    const alloc = std.testing.allocator;

    var macos = MockLauncher{};
    defer macos.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.opened, launchUrl(alloc, "https://example.com/login", .macos, macos.launcher()));
    try std.testing.expectEqualStrings("open https://example.com/login", macos.argv_joined.items);

    var linux = MockLauncher{};
    defer linux.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.opened, launchUrl(alloc, "http://127.0.0.1:8080/cb", .linux, linux.launcher()));
    try std.testing.expectEqualStrings("xdg-open http://127.0.0.1:8080/cb", linux.argv_joined.items);
}

test "url opener reports unsupported platforms without launching" {
    const alloc = std.testing.allocator;
    var mock = MockLauncher{};
    defer mock.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.unsupported, launchUrl(alloc, "https://example.com", .windows, mock.launcher()));
    try std.testing.expectEqualStrings("", mock.argv_joined.items);
}

test "url opener treats nonzero exit, bad terms, and launch errors as failed" {
    const alloc = std.testing.allocator;

    var nonzero = MockLauncher{ .result = .{ .term = .{ .exited = 3 } } };
    defer nonzero.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, "https://example.com", .macos, nonzero.launcher()));

    var signaled = MockLauncher{ .result = .{ .term = .{ .signal = @fromBackingInt(@intCast(2)) } } };
    defer signaled.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, "https://example.com", .macos, signaled.launcher()));

    var erroring = MockLauncher{ .result = error.SpawnFailed };
    defer erroring.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, "https://example.com", .linux, erroring.launcher()));
}

test "url opener validates scheme, loopback host, control bytes, whitespace, and empty host" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "https://example.com",
        "https://example.com:8443/path?a=1#frag",
        "https://[::1]:443/cb",
        "http://127.0.0.1:8080/cb",
        "http://[::1]:8080/cb",
        "http://localhost:3000",
        "http://localhost:8080/authorize",
    }) |allowed| {
        var mock = MockLauncher{};
        defer mock.deinit(alloc);
        try std.testing.expectEqual(LaunchOutcome.opened, launchUrl(alloc, allowed, .macos, mock.launcher()));
        try std.testing.expect(mock.argv_joined.items.len > 0);
    }

    for ([_][]const u8{
        "",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "ssh://example.com",
        "-n",
        "--foo",
        "http://example.com",
        "http://localhost/",
        "http://localhost:0/cb",
        "http://LOCALHOST:3000/cb",
        "http://localhost:80@evil.com/cb",
        "http://localhost.evil.com:3000/cb",
        "http://127.0.0.1/",
        "http://127.0.0.1:0/cb",
        "http://127.0.0.1:65536/cb",
        "http://127.0.0.1:80@evil.com/cb",
        "http://127.0.0.1.evil.com/",
        "http://[::1]/",
        "HTTPS://example.com",
        "HTTP://127.0.0.1:8080/cb",
        "https://",
        "https:///foo",
        "https://@evil",
        "https://user:pass@example.com",
        "https://:443",
        "https://?q=1",
        "https://#frag",
        "https://example.com\\@evil.com",
        "https://example.com:0",
        "https://example.com:65536",
        "https://[]/x",
        "https://example.com/a b",
        "https://example.com/a\tb",
        "https://example.com/a\rb",
        "https://example.com/a\nb",
        "https://example.com/a\x0bb",
        "https://example.com/a\x0cb",
        "https://example.com/a\x00b",
        "https://example.com/a\x1fb",
        "https://example.com/a\x7fb",
    }) |rejected| {
        var mock = MockLauncher{};
        defer mock.deinit(alloc);
        errdefer std.debug.print("unexpectedly allowed: {s}\n", .{rejected});
        try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, rejected, .linux, mock.launcher()));
        try std.testing.expectEqualStrings("", mock.argv_joined.items);
    }
}

test "the browser launch holds at the process door once a close saved" {
    const Launch = struct {
        fn run() void {
            var unused: u8 = 0;
            // Only whether the start held counts.
            _ = launchActual(&unused, std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }) catch return;
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Launch.run, .{}));
}
