//! The socket a host fills for the engine: `lib.Socket`, today's
//! `AgentRuntimeDeps`. `expectSameSocket` tests that two sockets are the same
//! field for field.

const std = @import("std");
const deps = @import("../core/agent/runtime/deps.zig");

const Socket = deps.AgentRuntimeDeps;

/// Fails with `error.SocketsDiffer` when `actual` differs from `expected` in
/// any field, and names the first one: the same function, the same context
/// pointer, the same slice, the same value. A field of a type it does not know
/// is a compile error, so a new socket field cannot pass unchecked.
pub fn expectSameSocket(expected: Socket, actual: Socket) error{SocketsDiffer}!void {
    try expectSame(Socket, "socket", expected, actual);
}

fn expectSame(comptime T: type, comptime path: []const u8, expected: T, actual: T) error{SocketsDiffer}!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .int, .@"enum" => if (expected != actual) return differ(path),
        .pointer => |pointer| switch (pointer.size) {
            .one, .many, .c => if (expected != actual) return differ(path),
            .slice => if (expected.ptr != actual.ptr or expected.len != actual.len) return differ(path),
        },
        .optional => |optional| {
            if (expected == null and actual == null) return;
            if (expected == null or actual == null) return differ(path);
            try expectSame(optional.child, path, expected.?, actual.?);
        },
        .@"struct" => |info| inline for (info.fields) |field| {
            try expectSame(field.type, path ++ "." ++ field.name, @field(expected, field.name), @field(actual, field.name));
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("expectSameSocket cannot compare " ++ path ++ ", an untagged union " ++ @typeName(T));
            if (std.meta.activeTag(expected) != std.meta.activeTag(actual)) return differ(path);
            switch (expected) {
                inline else => |value, tag| try expectSame(@TypeOf(value), path ++ "." ++ @tagName(tag), value, @field(actual, @tagName(tag))),
            }
        },
        else => @compileError("expectSameSocket cannot compare " ++ path ++ ", a " ++ @typeName(T)),
    }
}

fn differ(comptime path: []const u8) error{SocketsDiffer} {
    std.debug.print("the sockets differ at {s}\n", .{path});
    return error.SocketsDiffer;
}
