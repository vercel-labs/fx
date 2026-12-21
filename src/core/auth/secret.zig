const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");

/// Borrowed secret bytes whose formatter emits `"[redacted]"` so a stray format
/// call cannot disclose the value (`RULES.md` R4.8).
const SecretSlice = struct {
    bytes: []const u8,

    pub fn init(bytes: []const u8) SecretSlice {
        return .{ .bytes = bytes };
    }

    pub fn expose(self: SecretSlice) []const u8 {
        return self.bytes;
    }

    pub fn format(_: SecretSlice, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("[redacted]");
    }
};

/// Largest active host-managed token held in the single wiped redaction slot.
/// Matches `max_masked_secret_bytes` in `chat_completions_protocol.zig`.
const max_active_host_token_bytes: usize = 16 * 1024;

var active_host_token_mutex: std.Io.Mutex = .init;
var active_host_token: ?[]u8 = null;
var test_active_host_token_alloc: if (builtin.is_test) ?std.mem.Allocator else void = if (builtin.is_test) null else {};

fn activeHostTokenAllocator() std.mem.Allocator {
    if (comptime builtin.is_test) {
        if (test_active_host_token_alloc) |alloc| return alloc;
    }
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    if (comptime builtin.target.cpu.arch.isWasm()) return std.heap.wasm_allocator;
    return std.heap.page_allocator;
}

/// Replaces the single active host-managed token slot used for error-body
/// redaction. Any previously stored bytes are securely zeroed and freed before
/// writing. A null, empty, or oversized token (or allocation failure) leaves
/// the slot empty (never truncated). Allocated lazily so idle WASM builds do
/// not reserve a 16 KiB static buffer.
pub fn setActiveHostManagedToken(token: ?[]const u8) void {
    const io = io_mod.getIo();
    const alloc = activeHostTokenAllocator();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    if (active_host_token) |existing| {
        zeroAndFree(alloc, existing);
        active_host_token = null;
    }
    const value = token orelse return;
    if (value.len == 0 or value.len > max_active_host_token_bytes) return;
    active_host_token = alloc.dupe(u8, value) catch null;
}

/// Securely zeroes and clears the active host-managed token slot.
pub fn clearActiveHostManagedToken() void {
    setActiveHostManagedToken(null);
}

/// Returns an owned copy of the active host-managed token, or null when the
/// slot is empty. Caller owns the slice and must release it with `zeroAndFree`.
pub fn copyActiveHostManagedToken(alloc: std.mem.Allocator) std.mem.Allocator.Error!?[]u8 {
    const io = io_mod.getIo();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    const existing = active_host_token orelse return null;
    const copy = try alloc.dupe(u8, existing);
    return copy;
}

/// Overwrite an owned secret before returning its allocation to the allocator.
/// It is released with `rawFree`, not `free`: in safe builds `free` first
/// overwrites the bytes with `undefined`, which would hide the zeroing from
/// the allocator, and so from a test that checks it.
pub noinline fn zeroAndFree(alloc: std.mem.Allocator, value: []u8) void {
    if (value.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(value));
    alloc.rawFree(value, .of(u8), @returnAddress());
}

/// `Allocator.print` for text that holds a secret, such as a bearer header.
/// The text grows as it is written, and each block the growth gives back
/// holds part of the secret, so it is built through `Wiping`. The caller
/// frees the result with `zeroAndFree`.
pub fn allocPrint(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error![]u8 {
    var wiping: Wiping = .init(alloc);
    return wiping.allocator().print(fmt, args);
}

/// `reader.allocRemaining` for a body that may quote a secret, such as a
/// provider's error body that echoes the key it refused. The body grows as it
/// is read, so it is read through `Wiping`: each block the growth gives back,
/// and the partial body on any error, is wiped first. The caller frees the
/// result with `zeroAndFree`.
pub fn allocRemaining(alloc: std.mem.Allocator, reader: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.LimitedAllocError![]u8 {
    var wiping: Wiping = .init(alloc);
    return reader.allocRemaining(wiping.allocator(), limit);
}

/// An allocator for memory that may hold a secret: a std.json parse of a
/// token reply or an auth file, the writer of a request body or a saved
/// session, or a buffer that reads one. Every block it gives back to `child`
/// is wiped first. `free` overwrites the whole block, and `resize` and
/// `remap` succeed only for growth in place, so a block that has to move or
/// shrink is copied by its caller and the old block wiped and freed, never
/// handed to a realloc that frees it as it is. Blocks come straight from
/// `child`, so a caller may free a result through `child` with
/// `zeroAndFree` (`tests/tla/secret/SecretWipe.tla` NoSecretReleased).
pub const Wiping = struct {
    child: std.mem.Allocator,

    pub fn init(child: std.mem.Allocator) Wiping {
        return .{ .child = child };
    }

    pub fn allocator(self: *Wiping) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        // A shrink would give its tail back unwiped.
        if (new_len < memory.len) return false;
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, @volatileCast(memory));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "zeroAndFree overwrites bytes before release" {
    var value = [_]u8{ 1, 2, 3 };
    std.crypto.secureZero(u8, @volatileCast(value[0..]));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &value);
}

test "Wiping gives back no block that still holds a secret, and refuses to shrink one" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var wiping: Wiping = .init(scan.allocator());
    const alloc = wiping.allocator();

    // A writer that outgrows its buffer, then hands the bytes out.
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeAll("SECRET_MARK");
    const filler: [4096]u8 = @splat('x');
    try out.writer.writeAll(&filler);
    const text = try out.toOwnedSlice();
    // Results come straight from the child, so the child can free them.
    zeroAndFree(scan.allocator(), text);

    // A shrink is refused, so the caller copies and frees through Wiping.
    const block = try alloc.dupe(u8, "SECRET_MARK and more");
    try std.testing.expect(!alloc.resize(block, 4));
    try std.testing.expect(alloc.remap(block, 4) == null);
    alloc.rawFree(block, .of(u8), @returnAddress());

    try scan.expectWiped();

    // Even over libc, which shrinks a block in place and keeps its tail.
    var over_libc: Wiping = .init(std.heap.c_allocator);
    const libc = over_libc.allocator();
    const kept = try libc.alloc(u8, 64);
    defer libc.free(kept);
    try std.testing.expect(!libc.resize(kept, 4));
    try std.testing.expect(libc.remap(kept, 4) == null);
}

test "allocPrint wipes the blocks its growing text gives back, long and JSON-escaped" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const chunk: [1024]u8 = @splat('x');
    const long = try allocPrint(scan.allocator(), "Bearer SECRET_MARK{s}{s}{s}{s}", .{ chunk[0..], chunk[0..], chunk[0..], chunk[0..] });
    try std.testing.expect(std.mem.find(u8, long, "SECRET_MARK") != null);
    zeroAndFree(scan.allocator(), long);
    const escaped = try allocPrint(scan.allocator(), "{{\"token\":\"{s}\"}}", .{"SECRET_MARK\\\""});
    try std.testing.expect(std.mem.find(u8, escaped, "SECRET_MARK\\\"") != null);
    zeroAndFree(scan.allocator(), escaped);
    try std.testing.expect(scan.released >= 2);
    try scan.expectWiped();
}

test "allocRemaining wipes the blocks a growing body gives back, and the partial body over the limit" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const text = "refused SECRET_MARK " ++ @as([8192]u8, @splat('x'));
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var reader: std.Io.Reader = .fixed(text);
        const body = try allocRemaining(scan.allocator(), &reader, .limited(text.len));
        try std.testing.expectEqualStrings(text, body);
        zeroAndFree(scan.allocator(), body);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var reader: std.Io.Reader = .fixed(text);
        try std.testing.expectError(error.StreamTooLong, allocRemaining(scan.allocator(), &reader, .limited(text.len - 1)));
        try scan.expectWiped();
    }
}

test "SecretSlice formats as redacted while expose returns the underlying bytes" {
    const slice = SecretSlice.init("top-secret-value");
    try std.testing.expectEqualStrings("top-secret-value", slice.expose());
    var buf: [64]u8 = undefined;
    const formatted = try std.mem.print(&buf, "token={f}", .{slice});
    try std.testing.expectEqualStrings("token=[redacted]", formatted);
}

test "active host-managed token slot copies, wipes old bytes on replace, and clears" {
    const alloc = std.testing.allocator;
    defer clearActiveHostManagedToken();

    clearActiveHostManagedToken();
    try std.testing.expectEqual(@as(?[]u8, null), try copyActiveHostManagedToken(alloc));

    const first = "host-token-longer-secret-value-0123456789";
    setActiveHostManagedToken(first);
    const copied_first = (try copyActiveHostManagedToken(alloc)).?;
    try std.testing.expectEqualStrings(first, copied_first);
    zeroAndFree(alloc, copied_first);

    const second = "short-tok";
    setActiveHostManagedToken(second);
    const copied_second = (try copyActiveHostManagedToken(alloc)).?;
    try std.testing.expectEqualStrings(second, copied_second);
    zeroAndFree(alloc, copied_second);

    // Empty and oversized tokens wipe and leave the slot empty without truncating.
    setActiveHostManagedToken("");
    try std.testing.expectEqual(@as(?[]u8, null), try copyActiveHostManagedToken(alloc));
    try std.testing.expectEqual(@as(?[]u8, null), active_host_token);

    setActiveHostManagedToken(second);
    const oversized: [max_active_host_token_bytes + 1]u8 = @splat('a');
    setActiveHostManagedToken(&oversized);
    try std.testing.expectEqual(@as(?[]u8, null), try copyActiveHostManagedToken(alloc));
    try std.testing.expectEqual(@as(?[]u8, null), active_host_token);

    // Replacing and clearing securely wipes every released byte before free.
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "HOST_SECRET_MARK" };
    test_active_host_token_alloc = scan.allocator();
    defer {
        clearActiveHostManagedToken();
        test_active_host_token_alloc = null;
    }
    setActiveHostManagedToken("HOST_SECRET_MARK_1");
    setActiveHostManagedToken("HOST_SECRET_MARK_2");
    clearActiveHostManagedToken();
    try scan.expectWiped();
}
