const std = @import("std");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_content = @import("../tooling/tool_content.zig");
const image_data = @import("../images/image_data.zig");

const Allocator = std.mem.Allocator;
const bridge_max_result_bytes: usize = 64 * 1024;

extern "fx" fn fx_host_tool_call(
    name_ptr: [*]const u8,
    name_len: usize,
    arguments_ptr: [*]const u8,
    arguments_len: usize,
    output_ptr: [*]u8,
    output_cap: usize,
    status_ptr: *u8,
    call_id_ptr: [*]const u8,
    call_id_len: usize,
) i32;

extern "fx" fn fx_host_tool_result_read(offset: usize, ptr: [*]u8, cap: usize) i32;
extern "fx" fn fx_host_tool_result_release() void;

var provider_context: u8 = 0;

pub fn provider() tool_dispatch.HostToolProvider {
    return .{
        .context = @ptrCast(&provider_context),
        .call_fn = call,
    };
}

const WasmHost = struct {
    fn call(_: WasmHost, name: []const u8, call_id: []const u8, args: []const u8, output: []u8, status: *u8) i32 {
        return fx_host_tool_call(name.ptr, name.len, args.ptr, args.len, output.ptr, output.len, status, call_id.ptr, call_id.len);
    }
    fn read(_: WasmHost, offset: usize, ptr: [*]u8, cap: usize) i32 {
        return fx_host_tool_result_read(offset, ptr, cap);
    }
    fn release(_: WasmHost) void {
        fx_host_tool_result_release();
    }
};

fn call(
    _: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return callWith(WasmHost{}, alloc, name, call_id, arguments_json, max_result_bytes, cancel_flag);
}

fn callWith(
    host: anytype,
    alloc: Allocator,
    name: []const u8,
    call_id: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    const cap = @min(max_result_bytes, bridge_max_result_bytes);
    if (cap == 0) return .{ .failure = try alloc.dupe(u8, "Host tool result limit is zero") };
    const output = try alloc.alloc(u8, cap);
    defer alloc.free(output);
    var status: u8 = 0;
    const raw = host.call(name, call_id, arguments_json, output, &status);
    if (raw == -2) {
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (raw < 0) {
        return .{ .failure = try alloc.dupe(u8, switch (raw) {
            -3 => "Host tool result exceeded the response frame limit",
            else => "Host tool failed",
        }) };
    }
    defer host.release();
    if (status > 3) return .{ .failure = try alloc.dupe(u8, "Host tool returned an invalid result") };
    const len: usize = @intCast(raw);
    if (len > image_data.max_result_frame_bytes) return .{ .failure = try alloc.dupe(u8, "Host tool result exceeded the response frame limit") };
    const payload = if (len <= output.len) output[0..len] else read: {
        const collected = try alloc.alloc(u8, len);
        errdefer alloc.free(collected);
        var offset: usize = 0;
        while (offset < len) {
            if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
            const count = host.read(offset, collected[offset..].ptr, @min(bridge_max_result_bytes, len - offset));
            if (count <= 0 or @as(usize, @intCast(count)) > len - offset) {
                const failure = try alloc.dupe(u8, "Host tool result transfer failed");
                alloc.free(collected);
                return .{ .failure = failure };
            }
            offset += @intCast(count);
        }
        break :read collected;
    };
    defer if (len > output.len) alloc.free(payload);
    const is_error = (status & 1) != 0;
    if (status >= 2) return tool_content.parseRichResult(alloc, payload, max_result_bytes, is_error);
    return tool_content.plainResult(alloc, payload, max_result_bytes, is_error);
}

const FakeHost = struct {
    payload: []const u8 = "",
    status: u8 = 0,
    raw: ?i32 = null,
    chunk: usize = bridge_max_result_bytes,
    read_ret: ?i32 = null,
    flag: ?*std.atomic.Value(bool) = null,
    releases: usize = 0,
    fn call(self: *@This(), _: []const u8, _: []const u8, _: []const u8, out: []u8, st: *u8) i32 {
        st.* = self.status;
        if (self.raw) |r| return r;
        if (self.payload.len <= out.len) @memcpy(out[0..self.payload.len], self.payload);
        return @intCast(self.payload.len);
    }
    fn read(self: *@This(), off: usize, ptr: [*]u8, cap: usize) i32 {
        if (self.flag) |f| f.store(true, .seq_cst);
        if (self.read_ret) |r| return r;
        const n = @min(@min(cap, self.chunk), self.payload.len - off);
        @memcpy(ptr[0..n], self.payload[off .. off + n]);
        return @intCast(n);
    }
    fn release(self: *@This()) void {
        self.releases += 1;
    }
};

fn expectMatchesPlain(alloc: Allocator, h_in: FakeHost, max_bytes: usize) !void {
    var h = h_in;
    const got = try callWith(&h, alloc, "t", "c1", "{}", max_bytes, null);
    defer got.deinit(alloc);
    const exp = try tool_content.plainResult(alloc, h.payload, max_bytes, h.status == 1);
    defer exp.deinit(alloc);
    try std.testing.expect(std.mem.eql(u8, if (h.status == 1) exp.failure else exp.success, if (h.status == 1) got.failure else got.success) and h.releases == 1);
}

test "js_host_tools callWith handles inline, overflow, limits, errors, cancel, and oom" {
    const alloc = std.testing.allocator;
    const cap: usize = 65_536;
    const ones = try alloc.alloc(u8, 100 * 1024);
    defer alloc.free(ones);
    @memset(ones, 'a');
    for ([_]struct { usize, u8, usize }{ .{ 0, 0, cap }, .{ cap, 0, cap }, .{ cap + 1, 0, cap }, .{ cap + 1, 1, cap }, .{ ones.len, 0, cap }, .{ ones.len, 0, 128 * 1024 } }) |c| try expectMatchesPlain(alloc, .{ .payload = ones[0..c[0]], .status = c[1], .chunk = 4099 }, c[2]);
    const over: i32 = @intCast(image_data.max_result_frame_bytes + 1);
    const xfer = "Host tool result transfer failed";
    for ([_]struct { FakeHost, usize, []const u8, usize, bool }{
        .{ .{}, 0, "Host tool result limit is zero", 0, false },                                        .{ .{ .raw = -3, .status = 99 }, cap, "Host tool result exceeded the response frame limit", 0, false },
        .{ .{ .raw = over }, 16, "Host tool result exceeded the response frame limit", 1, true },       .{ .{ .raw = over, .status = 4 }, 16, "Host tool returned an invalid result", 1, true },
        .{ .{ .payload = ones[0 .. cap + 1], .read_ret = 0 }, cap, xfer, 1, false },                    .{ .{ .payload = ones[0 .. cap + 1], .read_ret = -1 }, cap, xfer, 1, false },
        .{ .{ .payload = ones[0 .. cap + 1], .read_ret = std.math.minInt(i32) }, cap, xfer, 1, false }, .{ .{ .payload = ones[0 .. cap + 1], .read_ret = @intCast(cap + 2) }, cap, xfer, 1, false },
        .{ .{ .raw = -1 }, cap, "Host tool failed", 0, false },
    }) |c| {
        var h = c[0];
        var fa = std.testing.FailingAllocator.init(alloc, .{});
        const a = if (c[4]) fa.allocator() else alloc;
        const r = try callWith(&h, a, "t", "c1", "{}", c[1], null);
        defer r.deinit(a);
        try std.testing.expect(std.mem.eql(u8, c[2], r.failure) and h.releases == c[3] and (!c[4] or fa.allocated_bytes < 1024));
    }
    var flag: std.atomic.Value(bool) = .init(false);
    var hc: FakeHost = .{ .raw = -2 };
    try std.testing.expectError(error.Cancelled, callWith(&hc, alloc, "t", "c1", "{}", cap, &flag));
    try std.testing.expect(flag.load(.seq_cst) and hc.releases == 0);
    flag.store(false, .seq_cst);
    var hm: FakeHost = .{ .payload = ones[0 .. cap + 1], .chunk = 1, .flag = &flag };
    try std.testing.expectError(error.Cancelled, callWith(&hm, alloc, "t", "c1", "{}", cap, &flag));
    for ([_]usize{ 1, 2 }) |fi| {
        var ho: FakeHost = .{ .payload = ones[0 .. cap + 1], .read_ret = 0 };
        var oom = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fi });
        try std.testing.expectError(error.OutOfMemory, callWith(&ho, oom.allocator(), "t", "c1", "{}", cap, null));
        try std.testing.expectEqual(@as(usize, 1), ho.releases);
    }
    ones[70_000] = 0;
    try expectMatchesPlain(alloc, .{ .payload = ones[0..70_001], .chunk = 8192 }, cap);
    try std.testing.expectEqual(@as(usize, 1), hm.releases);
}

test "js_host_tools callWith fuzz matches plainResult" {
    const alloc = std.testing.allocator;
    const cap: usize = 65_536;
    const buf = try alloc.alloc(u8, 256 * 1024);
    defer alloc.free(buf);
    const parts = [_][]const u8{ "a", "\xc3\xa9", "\xe4\xb8\xad", "\xf0\x9f\x98\x80" };
    for ([_]u64{ 0x1111_2222, 0x3333_4444, 0x5555_6666, 0x7777_8888 }) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const rand = prng.random();
        for (0..12) |i| {
            const n = ([4]usize{ 0, cap, cap - 101 + rand.uintLessThan(usize, 33), rand.intRangeAtMost(usize, 0, buf.len) })[i % 4];
            var k: usize = 0;
            while (k < n) {
                const ch = parts[rand.uintLessThan(usize, parts.len)];
                const s = if (k + ch.len <= n) ch else "x";
                @memcpy(buf[k .. k + s.len], s);
                k += s.len;
            }
            if (n > 0 and rand.uintLessThan(u8, 4) == 0) buf[rand.uintLessThan(usize, n)] = if (rand.boolean()) 0 else 0xff;
            try expectMatchesPlain(alloc, .{ .payload = buf[0..n], .status = @intFromBool(rand.boolean()), .chunk = rand.intRangeAtMost(usize, 1, 70_000) }, cap);
        }
    }
}
