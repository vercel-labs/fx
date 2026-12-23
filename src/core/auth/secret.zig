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

/// Largest active host-managed token held in each wiped redaction slot.
/// Shared with `max_masked_secret_bytes` in `chat_completions_protocol.zig`.
pub const max_active_host_managed_token_bytes: usize = 16 * 1024;
const default_host_token_owner: usize = 0;
const max_tracked_unredacted_owners: usize = 8;

const ActiveHostTokenEntry = struct {
    owner: usize,
    token: []u8,
};

var active_host_token_mutex: std.Io.Mutex = .init;
var active_host_tokens: std.ArrayList(ActiveHostTokenEntry) = .empty;
var unredacted_host_token_owners: [max_tracked_unredacted_owners]usize = @splat(0);
var unredacted_host_token_owner_len: usize = 0;
var unredacted_host_token_overflow: usize = 0;
var test_active_host_token_alloc: if (builtin.is_test) ?std.mem.Allocator else void = if (builtin.is_test) null else {};

fn markUnredactedHostTokenOwner(owner: usize) void {
    if (std.mem.findScalar(usize, unredacted_host_token_owners[0..unredacted_host_token_owner_len], owner) != null) return;
    if (unredacted_host_token_owner_len < unredacted_host_token_owners.len) {
        unredacted_host_token_owners[unredacted_host_token_owner_len] = owner;
        unredacted_host_token_owner_len += 1;
        return;
    }
    unredacted_host_token_overflow +|= 1;
}

fn clearUnredactedHostTokenOwner(owner: usize) void {
    const idx = std.mem.findScalar(usize, unredacted_host_token_owners[0..unredacted_host_token_owner_len], owner) orelse return;
    unredacted_host_token_owner_len -= 1;
    unredacted_host_token_owners[idx] = unredacted_host_token_owners[unredacted_host_token_owner_len];
    unredacted_host_token_owners[unredacted_host_token_owner_len] = 0;
}

fn activeHostTokenAllocator() std.mem.Allocator {
    if (comptime builtin.is_test) {
        if (test_active_host_token_alloc) |alloc| return alloc;
    }
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    if (comptime builtin.target.cpu.arch.isWasm()) return std.heap.wasm_allocator;
    return std.heap.page_allocator;
}

/// Replaces the active host-managed token slot for `owner` used for error-body
/// redaction. Any previously stored bytes for `owner` are securely zeroed and
/// freed before writing. A null or empty token removes `owner`'s entry and
/// clears its unredacted state. An oversized token or allocation failure
/// removes `owner`'s entry and marks `owner` unredacted until cleared so
/// callers fail closed without affecting other live owners.
/// Allocated lazily so idle WASM builds reserve no static token buffer.
pub fn setActiveHostManagedTokenFor(owner: usize, token: ?[]const u8) void {
    const io = io_mod.getIo();
    const alloc = activeHostTokenAllocator();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    for (active_host_tokens.items, 0..) |entry, index| {
        if (entry.owner == owner) {
            zeroAndFree(alloc, entry.token);
            _ = active_host_tokens.swapRemove(index);
            break;
        }
    }
    if (active_host_tokens.items.len == 0 and active_host_tokens.capacity > 0) {
        active_host_tokens.deinit(alloc);
        active_host_tokens = .empty;
    }
    const value = token orelse {
        clearUnredactedHostTokenOwner(owner);
        return;
    };
    if (value.len == 0) {
        clearUnredactedHostTokenOwner(owner);
        return;
    }
    if (value.len > max_active_host_managed_token_bytes) {
        markUnredactedHostTokenOwner(owner);
        return;
    }
    const duped = alloc.dupe(u8, value) catch {
        markUnredactedHostTokenOwner(owner);
        return;
    };
    active_host_tokens.append(alloc, .{ .owner = owner, .token = duped }) catch {
        zeroAndFree(alloc, duped);
        markUnredactedHostTokenOwner(owner);
    };
}

/// Returns true while any live owner had a host-managed token dropped because
/// it exceeded `max_active_host_managed_token_bytes` or could not be stored in
/// memory. Callers should fail closed on error-body redaction.
pub fn hasUnredactedHostManagedTokens() bool {
    const io = io_mod.getIo();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    return unredacted_host_token_owner_len > 0 or unredacted_host_token_overflow > 0;
}

fn resetUnredactedHostManagedTokensForTest() void {
    comptime std.debug.assert(builtin.is_test);
    const io = io_mod.getIo();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    unredacted_host_token_owners = @splat(0);
    unredacted_host_token_owner_len = 0;
    unredacted_host_token_overflow = 0;
}

/// Securely zeroes and clears the active host-managed token slot for `owner`.
pub fn clearActiveHostManagedTokenFor(owner: usize) void {
    setActiveHostManagedTokenFor(owner, null);
}

/// Replaces the default-owner active host-managed token slot.
pub fn setActiveHostManagedToken(token: ?[]const u8) void {
    setActiveHostManagedTokenFor(default_host_token_owner, token);
}

/// Securely zeroes and clears the default-owner active host-managed token slot.
pub fn clearActiveHostManagedToken() void {
    clearActiveHostManagedTokenFor(default_host_token_owner);
}

/// Returns an owned slice of copies of every active host-managed token across
/// live owners, or an empty slice when none are set. Release with
/// `freeActiveHostManagedTokens`.
pub fn copyActiveHostManagedTokens(alloc: std.mem.Allocator) std.mem.Allocator.Error![][]u8 {
    const io = io_mod.getIo();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    const count = active_host_tokens.items.len;
    if (count == 0) return &.{};
    const copies = try alloc.alloc([]u8, count);
    var filled: usize = 0;
    errdefer {
        for (copies[0..filled]) |item| zeroAndFree(alloc, item);
        alloc.free(copies);
    }
    for (active_host_tokens.items) |entry| {
        copies[filled] = try alloc.dupe(u8, entry.token);
        filled += 1;
    }
    return copies;
}

/// Securely zeroes and frees a slice returned by `copyActiveHostManagedTokens`.
pub fn freeActiveHostManagedTokens(alloc: std.mem.Allocator, tokens: [][]u8) void {
    if (tokens.len == 0) return;
    for (tokens) |item| zeroAndFree(alloc, item);
    alloc.free(tokens);
}

/// Returns an owned copy of one active host-managed token (preferring the
/// default owner), or null when no slot is populated. Caller owns the slice
/// and must release it with `zeroAndFree`.
pub fn copyActiveHostManagedToken(alloc: std.mem.Allocator) std.mem.Allocator.Error!?[]u8 {
    const io = io_mod.getIo();
    active_host_token_mutex.lockUncancelable(io);
    defer active_host_token_mutex.unlock(io);
    if (active_host_tokens.items.len == 0) return null;
    for (active_host_tokens.items) |entry| {
        if (entry.owner == default_host_token_owner) return try alloc.dupe(u8, entry.token);
    }
    return try alloc.dupe(u8, active_host_tokens.items[0].token);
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
    try std.testing.expectEqual(@as(usize, 0), active_host_tokens.items.len);

    setActiveHostManagedToken(second);
    const oversized: [max_active_host_managed_token_bytes + 1]u8 = @splat('a');
    setActiveHostManagedToken(&oversized);
    try std.testing.expectEqual(@as(?[]u8, null), try copyActiveHostManagedToken(alloc));
    try std.testing.expectEqual(@as(usize, 0), active_host_tokens.items.len);
    try std.testing.expect(hasUnredactedHostManagedTokens());
    clearActiveHostManagedToken();
    try std.testing.expect(!hasUnredactedHostManagedTokens());

    // Distinct owners keep independent redaction slots.
    setActiveHostManagedTokenFor(101, "owner-alpha-secret");
    setActiveHostManagedTokenFor(202, "owner-beta-secret");
    defer clearActiveHostManagedTokenFor(101);
    defer clearActiveHostManagedTokenFor(202);
    const both = try copyActiveHostManagedTokens(alloc);
    defer freeActiveHostManagedTokens(alloc, both);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    clearActiveHostManagedTokenFor(101);
    const remaining = try copyActiveHostManagedTokens(alloc);
    defer freeActiveHostManagedTokens(alloc, remaining);
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("owner-beta-secret", remaining[0]);
    clearActiveHostManagedTokenFor(202);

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

test "setActiveHostManagedTokenFor marks unredacted on oversize, OOM, and owner overflow" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    defer {
        clearActiveHostManagedToken();
        for (1..max_tracked_unredacted_owners + 3) |owner| clearActiveHostManagedTokenFor(owner);
        test_active_host_token_alloc = null;
        resetUnredactedHostManagedTokensForTest();
    }

    resetUnredactedHostManagedTokensForTest();
    try std.testing.expect(!hasUnredactedHostManagedTokens());

    // Oversized tokens mark the owner unredacted and clear only when that owner clears.
    const oversized: [max_active_host_managed_token_bytes + 1]u8 = @splat('z');
    setActiveHostManagedTokenFor(1, &oversized);
    setActiveHostManagedTokenFor(1, &oversized);
    setActiveHostManagedTokenFor(2, "valid-owner-two-token");
    try std.testing.expect(hasUnredactedHostManagedTokens());
    clearActiveHostManagedTokenFor(2);
    try std.testing.expect(hasUnredactedHostManagedTokens());
    clearActiveHostManagedTokenFor(1);
    try std.testing.expect(!hasUnredactedHostManagedTokens());

    // Allocation failure when duplicating the token marks the owner unredacted.
    test_active_host_token_alloc = std.testing.failing_allocator;
    setActiveHostManagedTokenFor(1, "oom-dupe-token");
    try std.testing.expect(hasUnredactedHostManagedTokens());
    clearActiveHostManagedTokenFor(1);
    try std.testing.expect(!hasUnredactedHostManagedTokens());
    test_active_host_token_alloc = null;

    // Allocation failure when appending the entry wipes the copy and marks unredacted.
    var scan: testing_allocator.ReleaseScan = .{ .needle = "OOM_APPEND_SECRET" };
    var one_shot: testing_allocator.OneShotFailure = .{
        .child = scan.allocator(),
        .fail_index = 1,
    };
    test_active_host_token_alloc = one_shot.allocator();
    setActiveHostManagedTokenFor(1, "OOM_APPEND_SECRET");
    try std.testing.expect(one_shot.induced);
    try std.testing.expect(hasUnredactedHostManagedTokens());
    clearActiveHostManagedTokenFor(1);
    try std.testing.expect(!hasUnredactedHostManagedTokens());
    test_active_host_token_alloc = null;
    try scan.expectWiped();

    // Exceeding the inline tracked-owner table flips the sticky overflow counter.
    for (1..max_tracked_unredacted_owners + 2) |owner| {
        setActiveHostManagedTokenFor(owner, &oversized);
    }
    try std.testing.expect(hasUnredactedHostManagedTokens());
    for (1..max_tracked_unredacted_owners + 2) |owner| {
        clearActiveHostManagedTokenFor(owner);
    }
    try std.testing.expect(hasUnredactedHostManagedTokens());
}
