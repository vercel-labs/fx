const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const url_policy = @import("url_policy.zig");

const Allocator = std.mem.Allocator;

const whitespace = " \t\r\n";

pub const Input = struct {
    url: []u8,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.url);
        self.* = .{ .url = &.{} };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try ctx.allocator.dupe(u8, "web_fetch arguments must be valid JSON") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "web_fetch arguments must be an object") };
    }

    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "url")) continue;
        const failure = try tool_dispatch.failureWithScalar(ctx, "web_fetch field \"{f}\" is not allowed", .{model_context_encoding.scalar(entry.key_ptr.*)});
        return .{ .failure = failure.failure };
    }

    const url_value = parsed.value.object.get("url") orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "web_fetch field \"url\" is required") };
    };
    if (url_value != .string) {
        return .{ .failure = try ctx.allocator.dupe(u8, "web_fetch field \"url\" must be a string") };
    }

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    const url = try ctx.allocator.dupe(u8, url_value.string);
    errdefer ctx.allocator.free(url);
    input.* = .{
        .url = url,
    };
    errdefer input.deinit(ctx.allocator);

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    const trimmed = std.mem.trim(u8, input.url, whitespace);
    if (!std.mem.eql(u8, input.url, trimmed)) {
        const owned = try ctx.allocator.dupe(u8, trimmed);
        ctx.allocator.free(input.url);
        input.url = owned;
    }

    var normalized = url_policy.normalize(ctx.allocator, input.url) catch |err| switch (err) {
        // `url_policy.normalize` uses `std.Io.Writer.Allocating`, which reports OOM as `WriteFailed`.
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        else => return try ctx.allocator.dupe(u8, urlValidationMessage(err)),
    };
    defer normalized.deinit(ctx.allocator);
    if (!std.mem.eql(u8, input.url, normalized.retrieval_url)) {
        const owned = try ctx.allocator.dupe(u8, normalized.retrieval_url);
        ctx.allocator.free(input.url);
        input.url = owned;
    }

    return null;
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn urlValidationMessage(err: url_policy.Error) []const u8 {
    return switch (err) {
        error.EmptyUrl => "web_fetch field \"url\" must not be empty",
        error.UrlTooLong => "web_fetch field \"url\" must be at most 2000 bytes",
        error.UnsupportedScheme => "web_fetch url must start with http:// or https://",
        error.MissingHost => "web_fetch url must include a host",
        error.CredentialedUrl => "web_fetch refuses credential-bearing URLs",
        error.NonPublicAddress,
        error.SingleLabelHost,
        => "web_fetch only fetches known public HTTP(S) URLs",
        error.MalformedPercentEncoding,
        error.PercentEncodedHost,
        error.UnicodeHost,
        error.ControlByte,
        error.InvalidPort,
        error.InvalidIpv4,
        error.ScopeIdRejected,
        error.MalformedHost,
        error.MalformedLocation,
        error.PortChanged,
        error.ProtocolChanged,
        error.RequestTargetWhitespace,
        => "web_fetch url is malformed",
        error.OutOfMemory,
        error.WriteFailed,
        => unreachable,
    };
}

test "web_fetch decode encodes control bytes and quotes in disallowed field names" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"url\":\"https://example.com\",\"bad\\u001b[31m\\u0007\\n\\\"key\":1}");
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);
            try std.testing.expect(std.mem.findScalar(u8, body, 0x07) == null);
            try std.testing.expect(std.mem.findScalar(u8, body, '\n') == null);
            try std.testing.expectEqualStrings(
                "web_fetch field \"bad&#x1b;[31m&#x07;&#x0a;&quot;key\" is not allowed",
                body,
            );
        },
        .input => |input| {
            defer input.deinit(alloc);
            return error.TestExpectedEqual;
        },
    }
}

test "FXC-2206: decode returns OutOfMemory instead of invalid JSON on parse OOM" {
    const alloc = testing_allocator.no_resize;
    const FailOnce = struct {
        backing: Allocator,
        armed: bool = true,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.armed) {
                self.armed = false;
                return null;
            }
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(mem, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(mem, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(mem, alignment, ret_addr);
        }
    };
    var fail_once = FailOnce{ .backing = alloc };
    const decoded = decode(.{ .allocator = alloc, .scratch_allocator = fail_once.allocator() }, "{\"url\":\"https://example.com\"}");
    if (decoded) |res| {
        switch (res) {
            .failure => |body| alloc.free(body),
            .input => |input| input.deinit(alloc),
        }
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }

    const bad = try decode(.{ .allocator = alloc }, "{not json");
    switch (bad) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expectEqualStrings("web_fetch arguments must be valid JSON", body);
        },
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    }
}

test "FXC-2254: validate propagates OutOfMemory from url_policy.normalize" {
    const alloc = testing_allocator.no_resize;
    const FailAt = struct {
        backing: Allocator,
        target: usize,
        calls: usize = 0,
        induced: bool = false,

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.calls;
            self.calls += 1;
            if (idx == self.target) {
                self.induced = true;
                return null;
            }
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(mem, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(mem, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(mem, alignment, ret_addr);
        }
    };

    const decoded = try decode(.{ .allocator = alloc }, "{\"url\":\"https://example.com/a/../b\"}");
    const tool_input = switch (decoded) {
        .input => |in| in,
        .failure => |msg| {
            alloc.free(msg);
            return error.TestUnexpectedResult;
        },
    };
    defer tool_input.deinit(alloc);

    const input = tool_input.as(Input);
    const saved_url = try alloc.dupe(u8, input.url);
    defer alloc.free(saved_url);

    var induced: usize = 0;
    var target: usize = 0;
    while (target < 64) : (target += 1) {
        var fail_at = FailAt{ .backing = alloc, .target = target };
        const err_res = validate(.{ .allocator = fail_at.allocator() }, tool_input);
        if (!fail_at.induced) {
            if (!std.mem.eql(u8, input.url, saved_url)) {
                alloc.free(input.url);
                input.url = try alloc.dupe(u8, saved_url);
            }
            if (try err_res) |msg| fail_at.allocator().free(msg);
            break;
        }
        induced += 1;
        if (err_res) |maybe_msg| {
            if (maybe_msg) |msg| fail_at.allocator().free(msg);
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
        if (!std.mem.eql(u8, input.url, saved_url)) {
            alloc.free(input.url);
            input.url = try alloc.dupe(u8, saved_url);
        }
    }
    try std.testing.expect(induced > 0);
}

test "web_fetch decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    const lines = text_utils.repeat("a line\\n", 4096);
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, "{\"url\":\"" ++ lines ++ "\"}")) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 4096), std.mem.count(u8, input.url, "a line\n"));
    // The turn keeps the input's copy. The parse, another copy, went back
    // when decode returned.
    try std.testing.expect(turn.requested_bytes < input.url.len + 4096);
}
