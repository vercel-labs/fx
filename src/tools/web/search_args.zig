const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const web_fields = @import("web_fields.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    query: []u8,
    allowed_domains: ?[][]u8 = null,
    blocked_domains: ?[][]u8 = null,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.query);
        freeOptionalStrings(alloc, self.allowed_domains);
        freeOptionalStrings(alloc, self.blocked_domains);
        self.* = .{ .query = &.{} };
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.scratch_allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try ctx.allocator.dupe(u8, "web_search arguments must be valid JSON") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try ctx.allocator.dupe(u8, "web_search arguments must be an object") };
    }
    const query = switch (try web_fields.check(ctx, .{
        .tool = "web_search",
        .names = &.{ "query", "allowed_domains", "blocked_domains" },
        .required = "query",
        .refused_word = "supported",
    }, parsed.value.object)) {
        .required => |text| text,
        .failure => |failure| return .{ .failure = failure },
    };
    const query_len = std.unicode.utf8CountCodepoints(query) catch {
        return .{ .failure = try ctx.allocator.dupe(u8, "web_search field \"query\" must be valid UTF-8") };
    };
    if (query_len < 2) {
        return .{ .failure = try ctx.allocator.dupe(u8, "web_search field \"query\" must contain at least two characters") };
    }

    var owned = DecodeOwned{ .alloc = ctx.allocator };
    defer owned.deinit();

    owned.query = try ctx.allocator.dupe(u8, query);

    const allowed_decoded = try decodeOptionalStrings(ctx, parsed.value.object, "allowed_domains");
    owned.allowed_domains = switch (allowed_decoded) {
        .strings => |strings| strings,
        .failure => |reason| return .{ .failure = reason },
    };

    const blocked_decoded = try decodeOptionalStrings(ctx, parsed.value.object, "blocked_domains");
    owned.blocked_domains = switch (blocked_decoded) {
        .strings => |strings| strings,
        .failure => |reason| return .{ .failure = reason },
    };

    const input = try ctx.allocator.create(Input);
    input.* = owned.take();
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    if (hasValues(input.allowed_domains) and hasValues(input.blocked_domains)) {
        return try ctx.allocator.dupe(u8, "web_search accepts only one non-empty domain filter");
    }
    return null;
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn freeOptionalStrings(alloc: Allocator, strings: ?[][]u8) void {
    const values = strings orelse return;
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

const OptionalStringsDecodeResult = union(enum) {
    strings: ?[][]u8,
    failure: []u8,
};

const DecodeOwned = struct {
    alloc: Allocator,
    query: ?[]u8 = null,
    allowed_domains: ?[][]u8 = null,
    blocked_domains: ?[][]u8 = null,

    fn deinit(self: *DecodeOwned) void {
        if (self.query) |query| self.alloc.free(query);
        freeOptionalStrings(self.alloc, self.allowed_domains);
        freeOptionalStrings(self.alloc, self.blocked_domains);
        self.query = null;
        self.allowed_domains = null;
        self.blocked_domains = null;
    }

    fn take(self: *DecodeOwned) Input {
        const input = Input{
            .query = self.query.?,
            .allowed_domains = self.allowed_domains,
            .blocked_domains = self.blocked_domains,
        };
        self.query = null;
        self.allowed_domains = null;
        self.blocked_domains = null;
        return input;
    }
};

fn decodeOptionalStrings(ctx: tool_dispatch.DispatchContext, object: std.json.ObjectMap, field: []const u8) tool_dispatch.DispatchError!OptionalStringsDecodeResult {
    const value = object.get(field) orelse return .{ .strings = null };
    if (value != .array) {
        return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "web_search field \"{s}\" must be an array of strings", .{field}) };
    }

    const strings = try ctx.allocator.alloc([]u8, value.array.items.len);
    var owned_strings: ?[][]u8 = strings;
    var initialized: usize = 0;
    defer {
        if (owned_strings) |values| {
            for (values[0..initialized]) |string| ctx.allocator.free(string);
            ctx.allocator.free(values);
        }
    }

    for (value.array.items, 0..) |item, index| {
        if (item != .string) {
            return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "web_search field \"{s}\" item {d} must be a string", .{ field, index }) };
        }
        strings[index] = try ctx.allocator.dupe(u8, item.string);
        initialized += 1;
    }
    if (strings.len == 0) {
        return .{ .strings = null };
    }
    owned_strings = null;
    return .{ .strings = strings };
}

fn hasValues(strings: ?[][]u8) bool {
    return if (strings) |values| values.len > 0 else false;
}

fn expectDecodeFailure(args_json: []const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expectEqualStrings(expected, body);
        },
        .input => |input| {
            defer input.deinit(alloc);
            return error.TestExpectedEqual;
        },
    }
}

fn expectDecodeInput(args_json: []const u8, expected_query: []const u8) !tool_dispatch.ToolInput {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            return error.TestExpectedEqual;
        },
        .input => |input| {
            const decoded_input = input.as(Input);
            try std.testing.expectEqualStrings(expected_query, decoded_input.query);
            return input;
        },
    }
}

test "web_search decode rejects invalid argument shapes" {
    try expectDecodeFailure("{", "web_search arguments must be valid JSON");
    try expectDecodeFailure("[]", "web_search arguments must be an object");
    try expectDecodeFailure("{\"query\":\"ok\",\"extra\":true}", "web_search field \"extra\" is not supported");
    try expectDecodeFailure("{}", "web_search field \"query\" is required");
    try expectDecodeFailure("{\"query\":1}", "web_search field \"query\" must be a string");
    try expectDecodeFailure("{\"query\":\"a\"}", "web_search field \"query\" must contain at least two characters");
    try expectDecodeFailure(
        "{\"query\":\"zig\",\"allowed_domains\":\"example.com\"}",
        "web_search field \"allowed_domains\" must be an array of strings",
    );
    try expectDecodeFailure(
        "{\"query\":\"zig\",\"blocked_domains\":[\"example.com\",1]}",
        "web_search field \"blocked_domains\" item 1 must be a string",
    );
}

test "FXC-4866: web_search names every field it does not take and a wrong query in one refusal" {
    try expectDecodeFailure(
        "{\"q\":\"zig\",\"limit\":3}",
        "web_search fields \"q\", \"limit\" are not supported; field \"query\" is required",
    );
    try expectDecodeFailure(
        "{\"query\":[\"zig\"],\"site\":\"ziglang.org\"}",
        "web_search field \"site\" is not supported; field \"query\" must be a string",
    );
    try expectDecodeFailure(
        "{\"query\":\"zig\",\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1,\"i\":1}",
        "web_search fields \"a\", \"b\", \"c\", \"d\", \"e\", \"f\", \"g\", \"h\", and 1 more are not supported",
    );
}

test "web_search decode owns query and optional domain filters" {
    const alloc = std.testing.allocator;
    const input = try expectDecodeInput(
        "{\"query\":\"zig allocators\",\"allowed_domains\":[\"ziglang.org\",\"example.com\"],\"blocked_domains\":[]}",
        "zig allocators",
    );
    defer input.deinit(alloc);

    const decoded = input.as(Input);
    try std.testing.expect(decoded.allowed_domains != null);
    try std.testing.expect(decoded.blocked_domains == null);
    try std.testing.expectEqual(@as(usize, 2), decoded.allowed_domains.?.len);
    try std.testing.expectEqualStrings("ziglang.org", decoded.allowed_domains.?[0]);
    try std.testing.expectEqualStrings("example.com", decoded.allowed_domains.?[1]);
}

test "web_search validation allows only one non-empty domain filter" {
    const alloc = std.testing.allocator;
    const input = try expectDecodeInput(
        "{\"query\":\"zig allocators\",\"allowed_domains\":[\"ziglang.org\"],\"blocked_domains\":[\"example.com\"]}",
        "zig allocators",
    );
    defer input.deinit(alloc);

    const reason = try validate(.{ .allocator = alloc }, input);
    defer if (reason) |body| alloc.free(body);
    try std.testing.expectEqualStrings("web_search accepts only one non-empty domain filter", reason.?);
}

test "web_search validation allows one populated filter and one empty filter" {
    const alloc = std.testing.allocator;
    const input = try expectDecodeInput(
        "{\"query\":\"zig allocators\",\"allowed_domains\":[],\"blocked_domains\":[\"example.com\"]}",
        "zig allocators",
    );
    defer input.deinit(alloc);

    try std.testing.expect((try validate(.{ .allocator = alloc }, input)) == null);
}

test "web_search decode encodes control bytes and quotes in unsupported field names" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"query\":\"zig\",\"bad\\u001b[31m\\u0007\\n\\\"key\":1}");
    switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(std.mem.findScalar(u8, body, 0x1b) == null);
            try std.testing.expect(std.mem.findScalar(u8, body, 0x07) == null);
            try std.testing.expect(std.mem.findScalar(u8, body, '\n') == null);
            try std.testing.expectEqualStrings(
                "web_search field \"bad&#x1b;[31m&#x07;&#x0a;&quot;key\" is not supported",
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
    const decoded = decode(.{ .allocator = alloc, .scratch_allocator = fail_once.allocator() }, "{\"query\":\"zig\"}");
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
            try std.testing.expectEqualStrings("web_search arguments must be valid JSON", body);
        },
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    }
}

test "web_search decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    const lines = text_utils.repeat("a line\\n", 4096);
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, "{\"query\":\"" ++ lines ++ "\"}")) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 4096), std.mem.count(u8, input.query, "a line\n"));
    // The turn keeps the input's copy. The parse, another copy, went back
    // when decode returned.
    try std.testing.expect(turn.requested_bytes < input.query.len + 4096);
}
