//! The front door of the `protocol` module, fx's wire protocol, which imports only std and builtin.

pub const jsonrpc_codec = @import("jsonrpc_codec.zig");
/// ACP v1's message types, one for each message in the pinned schema (`spec/README.md`).
pub const acp = @import("acp/acp.zig");

test {
    _ = @import("spec/schemas.zig");
    _ = @import("jsonrpc_codec.zig");
    _ = @import("acp/acp.zig");
    _ = @import("acp/codec.zig");
}

test "an error code that ACP defines means in fx what ACP names it, and no two fx names share a code" {
    const std = @import("std");
    const ErrorCode = jsonrpc_codec.ErrorCode;
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, @embedFile("spec/acp/v1/schema.json"), .{});
    defer parsed.deinit();
    const defined = parsed.value.object.get("$defs").?.object.get("ErrorCode").?.object.get("anyOf").?.array.items;
    const fx_names = comptime std.meta.declarations(ErrorCode);
    var codes: [fx_names.len]i64 = undefined;
    inline for (fx_names, 0..) |fx_name, index| {
        const code: i64 = @field(ErrorCode, fx_name);
        for (codes[0..index]) |earlier| try std.testing.expect(earlier != code);
        codes[index] = code;
        for (defined) |entry| {
            const value = entry.object.get("const") orelse continue;
            if (value.integer != code) continue;
            // ACP's title in snake case, such as `invalid_request` for "Invalid request".
            const title = entry.object.get("title").?.string;
            var name_buf: [64]u8 = undefined;
            const name = name_buf[0..title.len];
            for (title, name) |char, *out| out.* = if (char == ' ') '_' else std.ascii.toLower(char);
            try std.testing.expectEqualStrings(name, fx_name);
        }
    }
}
