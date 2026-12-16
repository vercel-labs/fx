const std = @import("std");

/// An allocator that wipes every block before it gives it back to `child`.
/// `resize` and `remap` succeed only for growth in place, so a block that
/// has to move or shrink is copied by its caller and the old one freed, and
/// so wiped, never handed to a realloc that frees it as it is. Blocks come
/// straight from `child`, so one may be freed through `child` once wiped.
/// The engine imports only `std`, so it keeps this one of its own
/// (`tests/tla/secret/SecretWipe.tla` NoSecretReleased).
pub const Wiping = struct {
    child: std.mem.Allocator,

    pub fn allocator(w: *Wiping) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        return w.child.rawAlloc(len, a, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        // A shrink would give its tail back unwiped.
        if (new_len < memory.len) return false;
        return w.child.rawResize(memory, a, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, a, new_len, ra)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const w: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, @volatileCast(memory));
        w.child.rawFree(memory, a, ra);
    }
};
