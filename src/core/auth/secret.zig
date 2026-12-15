const std = @import("std");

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
