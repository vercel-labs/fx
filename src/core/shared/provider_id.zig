//! A model provider's identity: which provider a request goes to
//! (`ProviderId`), the provider and model a reply came from
//! (`ProviderSelection`), and the rules for a custom connection's name. It is
//! plain data with `std` only, so saved messages and sessions can name a
//! provider without the provider definitions; `model_provider.zig` binds an id
//! to a definition (`bind`).

const std = @import("std");

pub const max_id_bytes = 64;

/// Built-in provider names added after custom connections shipped; skipped
/// with a non-fatal warning in saved `providers` so existing files stay usable.
pub const late_reserved_ids = [_][]const u8{"google"};

pub fn late_reserved_name(id: []const u8) ?[]const u8 {
    for (late_reserved_ids) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return reserved;
    }
    return null;
}

pub fn is_late_reserved_id(id: []const u8) bool {
    return late_reserved_name(id) != null;
}

// Named connection IDs are ASCII [A-Za-z][A-Za-z0-9_-]*. Built-in names are
// reserved case-insensitively, matching the existing provider selector.
pub fn validate_id(id: []const u8) error{ LimitExceeded, InvalidProviderId, ReservedProviderId }!void {
    if (id.len > max_id_bytes) return error.LimitExceeded;
    if (id.len == 0 or !std.ascii.isAlphabetic(id[0])) return error.InvalidProviderId;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidProviderId;
    }
    for ([_][]const u8{ "gateway", "codex", "grok" }) |reserved| {
        if (std.ascii.eqlIgnoreCase(id, reserved)) return error.ReservedProviderId;
    }
}

pub const ProviderId = union(enum) {
    gateway,
    codex,
    grok,
    google,
    configured: struct {
        bytes: [max_id_bytes]u8 = @splat(0),
        len: u8,
        binding: ?[32]u8 = null,
    },

    /// Borrows the inline name; built-in names have static storage.
    pub fn label(self: *const ProviderId) []const u8 {
        return switch (self.*) {
            .gateway => "gateway",
            .codex => "codex",
            .grok => "grok",
            .google => "google",
            .configured => |*value| value.bytes[0..value.len],
        };
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ProviderId {
        const value = try std.json.innerParse(std.json.Value, alloc, source, options);
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) !ProviderId {
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonStringify(self: ProviderId, writer: anytype) !void {
        if (self == .configured) {
            const binding = self.configured.binding orelse return error.WriteFailed;
            const encoded = std.fmt.bytesToHex(binding, .lower);
            try writer.write(.{ .name = self.label(), .binding = encoded[0..] });
        } else try writer.write(self.label());
    }

    pub fn eql(self: ProviderId, other: ProviderId) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        if (self != .configured) return true;
        return std.mem.eql(
            u8,
            self.configured.bytes[0..self.configured.len],
            other.configured.bytes[0..other.configured.len],
        );
    }

    pub fn same_authority(self: ProviderId, other: ProviderId) bool {
        if (!self.eql(other)) return false;
        if (self != .configured) return true;
        const first = self.configured.binding orelse return false;
        const second = other.configured.binding orelse return false;
        return std.mem.eql(u8, &first, &second);
    }
};

pub const ProviderSelection = struct {
    provider: ProviderId,
    model: []const u8,
};

fn configured_with_name(value: []const u8) ProviderId {
    var result: ProviderId = .{ .configured = .{ .len = @intCast(value.len) } };
    @memcpy(result.configured.bytes[0..value.len], value);
    return result;
}

pub fn parse(value: []const u8) ?ProviderId {
    if (std.ascii.eqlIgnoreCase(value, "gateway")) return .gateway;
    if (std.ascii.eqlIgnoreCase(value, "codex")) return .codex;
    if (std.ascii.eqlIgnoreCase(value, "grok")) return .grok;
    if (std.ascii.eqlIgnoreCase(value, "google")) return .google;
    validate_id(value) catch return null;
    return configured_with_name(value);
}

pub fn parse_saved(value: std.json.Value) error{InvalidProviderBinding}!ProviderId {
    if (value == .string) {
        const provider = parse(value.string) orelse return error.InvalidProviderBinding;
        if (provider == .configured) return error.InvalidProviderBinding;
        return provider;
    }
    if (value != .object or value.object.count() != 2) return error.InvalidProviderBinding;
    const name = value.object.get("name") orelse return error.InvalidProviderBinding;
    const encoded = value.object.get("binding") orelse return error.InvalidProviderBinding;
    if (name != .string or encoded != .string or encoded.string.len != 64) return error.InvalidProviderBinding;
    var provider = if (is_late_reserved_id(name.string)) blk: {
        validate_id(name.string) catch return error.InvalidProviderBinding;
        break :blk configured_with_name(name.string);
    } else blk: {
        const parsed = parse(name.string) orelse return error.InvalidProviderBinding;
        if (parsed != .configured) return error.InvalidProviderBinding;
        break :blk parsed;
    };
    var binding: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&binding, encoded.string) catch return error.InvalidProviderBinding;
    provider.configured.binding = binding;
    return provider;
}

test "provider parsing recognizes builtins and validated configured names" {
    try std.testing.expectEqual(ProviderId.gateway, parse("gateway").?);
    try std.testing.expectEqual(ProviderId.codex, parse("CODEX").?);
    try std.testing.expectEqual(ProviderId.grok, parse("GROK").?);
    try std.testing.expectEqual(ProviderId.google, parse("google").?);
    try std.testing.expectEqual(ProviderId.google, parse("GOOGLE").?);
    try std.testing.expectEqualStrings("google", ProviderId.label(&.google));
    try std.testing.expect(parse("openai-codex").? == .configured);
    try std.testing.expect(parse("bad/name") == null);
    try std.testing.expect(parse("") == null);
}
