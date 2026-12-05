//! The host's description of the machine it runs on, for the model's
//! context. The host socket's types are in src/libfx/host/ (`lib.host`).

const std = @import("std");
const builtin = @import("builtin");
const wasm = @import("wasm.zig");

/// Returns an owned description of the current operating system. The caller
/// owns the returned slice and must free it with `alloc`.
pub fn operatingSystemText(alloc: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    if (comptime builtin.target.cpu.arch.isWasm()) {
        return wasm.operatingSystemText(alloc, builtin.target.os.tag);
    }
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return alloc.dupe(u8, @tagName(builtin.target.os.tag));
    }

    const uts = std.posix.uname();
    const sysname = std.mem.sliceTo(&uts.sysname, 0);
    const release = std.mem.sliceTo(&uts.release, 0);
    if (release.len == 0) return alloc.dupe(u8, sysname);
    return alloc.print("{s} {s}", .{ sysname, release });
}

test "current host describes its operating system" {
    const text = try operatingSystemText(std.testing.allocator);
    defer std.testing.allocator.free(text);

    try std.testing.expect(text.len > 0);
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        try std.testing.expectEqualStrings(@tagName(builtin.target.os.tag), text);
    }
}
