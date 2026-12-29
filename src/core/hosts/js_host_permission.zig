//! The JavaScript host's libfx host-tool permission prompt, on WebAssembly.
//! A WebAssembly core cannot await an ACP response while a prompt runs, so it
//! asks the host through this import instead of `session/request_permission`.

const std = @import("std");
const host = @import("host.zig");

/// Resolves to 1 for allow once, -1 for cancelled, and 0 (or any other value)
/// for deny.
extern "fx" fn fx_permission_ask(params_ptr: [*]const u8, params_len: usize) i32;

pub fn ask(params_json: []const u8) host.HostPermissionOutcome {
    return askWith(fx_permission_ask, params_json);
}

fn askWith(call: anytype, params_json: []const u8) host.HostPermissionOutcome {
    return switch (call(params_json.ptr, params_json.len)) {
        1 => .allow_once,
        -1 => .cancelled,
        else => .deny,
    };
}

const TestPermissionHost = struct {
    var captured: []const u8 = "";
    var code: i32 = 0;

    fn call(ptr: [*]const u8, len: usize) i32 {
        captured = ptr[0..len];
        return code;
    }
};

test "JS host permission forwards exact bytes and maps outcomes fail-closed" {
    const payload = "{\"sessionId\":\"s1\",\"toolCall\":{\"name\":\"lookup\"}}";
    TestPermissionHost.code = 1;
    try std.testing.expectEqual(host.HostPermissionOutcome.allow_once, askWith(TestPermissionHost.call, payload));
    try std.testing.expectEqualStrings(payload, TestPermissionHost.captured);

    TestPermissionHost.code = -1;
    try std.testing.expectEqual(host.HostPermissionOutcome.cancelled, askWith(TestPermissionHost.call, "{}"));
    try std.testing.expectEqualStrings("{}", TestPermissionHost.captured);

    for ([_]i32{ 0, -2, 2, std.math.minInt(i32), std.math.maxInt(i32) }) |deny_code| {
        TestPermissionHost.code = deny_code;
        try std.testing.expectEqual(host.HostPermissionOutcome.deny, askWith(TestPermissionHost.call, ""));
        try std.testing.expectEqual(@as(usize, 0), TestPermissionHost.captured.len);
    }
}

test "JS host permission denies every i32 code except 1 and -1" {
    for ([_]u64{ 101, 2026, 424242, 999983 }) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        for (0..128) |_| {
            const code = random.int(i32);
            TestPermissionHost.code = code;
            const expected: host.HostPermissionOutcome = switch (code) {
                1 => .allow_once,
                -1 => .cancelled,
                else => .deny,
            };
            try std.testing.expectEqual(expected, askWith(TestPermissionHost.call, "{}"));
        }
    }
}
