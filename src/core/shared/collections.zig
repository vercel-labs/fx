const std = @import("std");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub fn freeStringList(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| alloc.free(item);
    list.deinit(alloc);
}

/// Mirrors Zig 0.17.1 `std.array_hash_map.IndexHeader`'s `max_capacity`
/// (`(1 << @min(32, @bitSizeOf(usize) - 4)) - 1`), which std checks only after
/// growing `entries` with unchecked `MultiArrayList.capacityInBytes`.
const max_index_capacity: usize = (@as(usize, 1) << @min(32, @bitSizeOf(usize) - 4)) - 1;
const index_entry_bytes: usize = @sizeOf([]const u8) + @sizeOf(u32);

fn growRawCapacity(cap: usize, new_cap: usize) usize {
    var better = cap;
    while (better < new_cap) {
        better = better +| (better / 2 + 8);
    }
    return better;
}

noinline fn validateGrowth(
    index_cap: usize,
    vals_cap: usize,
    elem_size: usize,
    new_cap: usize,
) Allocator.Error!void {
    if (new_cap > index_cap) {
        if (new_cap > max_index_capacity) return error.OutOfMemory;
        const grown_index = std.array_hash_map.String(void).DataList.growCapacity(new_cap);
        _ = std.math.mul(usize, grown_index, index_entry_bytes) catch return error.OutOfMemory;
    }
    if (elem_size > 0 and new_cap > vals_cap) {
        const better = growRawCapacity(vals_cap, new_cap);
        _ = std.math.mul(usize, better, elem_size) catch return error.OutOfMemory;
    }
}

noinline fn ensureRawCapacity(
    ptr: *?[*]u8,
    cap: *usize,
    len: usize,
    elem_size: usize,
    alignment: Alignment,
    gpa: Allocator,
    new_cap: usize,
) Allocator.Error!void {
    if (new_cap <= cap.*) return;
    if (elem_size == 0) {
        cap.* = new_cap;
        return;
    }
    const better = growRawCapacity(cap.*, new_cap);
    const old_bytes = cap.* * elem_size;
    const new_bytes = std.math.mul(usize, better, elem_size) catch return error.OutOfMemory;
    if (ptr.*) |old_ptr| {
        const old_slice = old_ptr[0..old_bytes];
        if (gpa.rawRemap(old_slice, alignment, new_bytes, @returnAddress())) |remapped| {
            ptr.* = remapped;
            cap.* = better;
            return;
        }
        const fresh = gpa.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
        const used_bytes = len * elem_size;
        if (used_bytes > 0) @memcpy(fresh[0..used_bytes], old_ptr[0..used_bytes]);
        gpa.rawFree(old_slice, alignment, @returnAddress());
        ptr.* = fresh;
        cap.* = better;
    } else {
        const fresh = gpa.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
        ptr.* = fresh;
        cap.* = better;
    }
}

noinline fn freeRawBuf(ptr: *?[*]u8, cap: *usize, elem_size: usize, alignment: Alignment, gpa: Allocator) void {
    if (ptr.*) |old_ptr| {
        if (elem_size > 0 and cap.* > 0) {
            gpa.rawFree(old_ptr[0 .. cap.* * elem_size], alignment, @returnAddress());
        }
    }
    ptr.* = null;
    cap.* = 0;
}

/// Drop-in replacement for `std.array_hash_map.String(V)` and
/// `std.StringHashMapUnmanaged(V)` that shares one string-keyed hash index
/// (`std.array_hash_map.String(void)`) and one byte-erased value-storage
/// growth helper across all value types `V`.
pub fn StringArrayMap(comptime V: type) type {
    return struct {
        const Self = @This();
        const is_zero_sized = @sizeOf(V) == 0;
        const elem_align: Alignment = if (is_zero_sized) .@"1" else .fromByteUnits(@alignOf(V));

        index: std.array_hash_map.String(void) = .empty,
        vals_ptr: if (is_zero_sized) void else ?[*]u8 = if (is_zero_sized) {} else null,
        vals_cap: if (is_zero_sized) void else usize = if (is_zero_sized) {} else 0,

        pub const empty: Self = .{};

        pub const KV = struct {
            key: []const u8,
            value: V,
        };

        pub const Entry = struct {
            key_ptr: *[]const u8,
            value_ptr: *V,
        };

        pub const GetOrPutResult = struct {
            key_ptr: *[]const u8,
            value_ptr: *V,
            found_existing: bool,
            index: usize,
        };

        pub const Iterator = struct {
            keys_slice: [][]const u8,
            vals_slice: []V,
            idx: usize = 0,

            pub fn next(it: *Iterator) ?Entry {
                if (it.idx >= it.keys_slice.len) return null;
                const i = it.idx;
                it.idx += 1;
                return .{
                    .key_ptr = &it.keys_slice[i],
                    .value_ptr = if (comptime is_zero_sized) &zero_val else &it.vals_slice[i],
                };
            }
        };

        pub const KeyIterator = struct {
            keys_slice: [][]const u8,
            idx: usize = 0,

            pub fn next(it: *KeyIterator) ?*[]const u8 {
                if (it.idx >= it.keys_slice.len) return null;
                const i = it.idx;
                it.idx += 1;
                return &it.keys_slice[i];
            }
        };

        pub const ValueIterator = struct {
            vals_slice: []V,
            idx: usize = 0,

            pub fn next(it: *ValueIterator) ?*V {
                if (it.idx >= it.vals_slice.len) return null;
                const i = it.idx;
                it.idx += 1;
                return if (comptime is_zero_sized) &zero_val else &it.vals_slice[i];
            }
        };

        var zero_val: V = undefined;

        fn valsBase(self: Self) [*]V {
            if (comptime is_zero_sized) return @ptrFromInt(@alignOf(V));
            const raw = self.vals_ptr orelse return @ptrFromInt(@alignOf(V));
            return @ptrCast(@alignCast(raw));
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.index.deinit(gpa);
            if (comptime !is_zero_sized) {
                freeRawBuf(&self.vals_ptr, &self.vals_cap, @sizeOf(V), elem_align, gpa);
            }
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.index.clearRetainingCapacity();
        }

        pub fn count(self: Self) usize {
            return self.index.count();
        }

        pub fn keys(self: Self) [][]const u8 {
            return self.index.keys();
        }

        pub fn values(self: Self) []V {
            return self.valsBase()[0..self.index.count()];
        }

        pub fn contains(self: Self, key: []const u8) bool {
            return self.index.contains(key);
        }

        pub fn get(self: Self, key: []const u8) ?V {
            const idx = self.index.getIndex(key) orelse return null;
            if (comptime is_zero_sized) return zeroValue();
            return self.valsBase()[idx];
        }

        pub fn getPtr(self: Self, key: []const u8) ?*V {
            const idx = self.index.getIndex(key) orelse return null;
            if (comptime is_zero_sized) return &zero_val;
            return &self.valsBase()[idx];
        }

        pub fn getKeyPtr(self: Self, key: []const u8) ?*[]const u8 {
            const idx = self.index.getIndex(key) orelse return null;
            return &self.index.keys()[idx];
        }

        pub fn getEntry(self: Self, key: []const u8) ?Entry {
            const idx = self.index.getIndex(key) orelse return null;
            return .{
                .key_ptr = &self.index.keys()[idx],
                .value_ptr = if (comptime is_zero_sized) &zero_val else &self.valsBase()[idx],
            };
        }

        pub fn ensureTotalCapacity(self: *Self, gpa: Allocator, new_capacity: usize) Allocator.Error!void {
            try validateGrowth(
                self.index.capacity(),
                if (comptime is_zero_sized) 0 else self.vals_cap,
                @sizeOf(V),
                new_capacity,
            );
            try self.index.ensureTotalCapacity(gpa, new_capacity);
            if (comptime !is_zero_sized) {
                try ensureRawCapacity(&self.vals_ptr, &self.vals_cap, self.index.count(), @sizeOf(V), elem_align, gpa, new_capacity);
            }
        }

        pub fn ensureUnusedCapacity(self: *Self, gpa: Allocator, additional_count: usize) Allocator.Error!void {
            const total = std.math.add(usize, self.index.count(), additional_count) catch return error.OutOfMemory;
            try self.ensureTotalCapacity(gpa, total);
        }

        pub fn getOrPut(self: *Self, gpa: Allocator, key: []const u8) Allocator.Error!GetOrPutResult {
            const old_len = self.index.count();
            const gop = try self.index.getOrPut(gpa, key);
            if (!gop.found_existing) {
                if (comptime !is_zero_sized) {
                    errdefer _ = self.index.pop();
                    try ensureRawCapacity(&self.vals_ptr, &self.vals_cap, old_len, @sizeOf(V), elem_align, gpa, old_len + 1);
                }
            }
            return .{
                .key_ptr = gop.key_ptr,
                .value_ptr = if (comptime is_zero_sized) &zero_val else &self.valsBase()[gop.index],
                .found_existing = gop.found_existing,
                .index = gop.index,
            };
        }

        pub fn getOrPutAssumeCapacity(self: *Self, key: []const u8) GetOrPutResult {
            const gop = self.index.getOrPutAssumeCapacity(key);
            return .{
                .key_ptr = gop.key_ptr,
                .value_ptr = if (comptime is_zero_sized) &zero_val else &self.valsBase()[gop.index],
                .found_existing = gop.found_existing,
                .index = gop.index,
            };
        }

        pub fn put(self: *Self, gpa: Allocator, key: []const u8, value: V) Allocator.Error!void {
            const gop = try self.getOrPut(gpa, key);
            if (comptime !is_zero_sized) gop.value_ptr.* = value;
        }

        pub fn putAssumeCapacity(self: *Self, key: []const u8, value: V) void {
            const gop = self.index.getOrPutAssumeCapacity(key);
            if (comptime !is_zero_sized) self.valsBase()[gop.index] = value;
        }

        pub fn putAssumeCapacityNoClobber(self: *Self, key: []const u8, value: V) void {
            const gop = self.index.getOrPutAssumeCapacity(key);
            std.debug.assert(!gop.found_existing);
            if (comptime !is_zero_sized) self.valsBase()[gop.index] = value;
        }

        pub fn swapRemoveAt(self: *Self, idx: usize) void {
            const last = self.index.count() - 1;
            self.index.swapRemoveAt(idx);
            if (comptime !is_zero_sized) {
                if (idx != last) {
                    self.valsBase()[idx] = self.valsBase()[last];
                }
            }
        }

        pub fn orderedRemoveAt(self: *Self, idx: usize) void {
            const len = self.index.count();
            self.index.orderedRemoveAt(idx);
            if (comptime !is_zero_sized) {
                if (idx + 1 < len) {
                    const base = self.valsBase();
                    @memmove(base[idx .. len - 1], base[idx + 1 .. len]);
                }
            }
        }

        pub fn swapRemove(self: *Self, key: []const u8) bool {
            const idx = self.index.getIndex(key) orelse return false;
            self.swapRemoveAt(idx);
            return true;
        }

        pub fn remove(self: *Self, key: []const u8) bool {
            return self.swapRemove(key);
        }

        pub fn fetchSwapRemove(self: *Self, key: []const u8) ?KV {
            const idx = self.index.getIndex(key) orelse return null;
            const removed_key = self.index.keys()[idx];
            const removed_val = if (comptime is_zero_sized) zeroValue() else self.valsBase()[idx];
            self.swapRemoveAt(idx);
            return .{ .key = removed_key, .value = removed_val };
        }

        pub fn fetchRemove(self: *Self, key: []const u8) ?KV {
            return self.fetchSwapRemove(key);
        }

        pub fn fetchOrderedRemove(self: *Self, key: []const u8) ?KV {
            const idx = self.index.getIndex(key) orelse return null;
            const removed_key = self.index.keys()[idx];
            const removed_val = if (comptime is_zero_sized) zeroValue() else self.valsBase()[idx];
            self.orderedRemoveAt(idx);
            return .{ .key = removed_key, .value = removed_val };
        }

        pub fn iterator(self: Self) Iterator {
            return .{
                .keys_slice = self.keys(),
                .vals_slice = self.values(),
            };
        }

        pub fn keyIterator(self: Self) KeyIterator {
            return .{ .keys_slice = self.keys() };
        }

        pub fn valueIterator(self: Self) ValueIterator {
            return .{ .vals_slice = self.values() };
        }

        pub fn jsonStringify(self: Self, jws: anytype) !void {
            try jws.beginObject();
            var it = self.iterator();
            while (it.next()) |entry| {
                try jws.objectField(entry.key_ptr.*);
                try jws.write(entry.value_ptr.*);
            }
            try jws.endObject();
        }

        fn zeroValue() V {
            const z: V = undefined;
            return z;
        }
    };
}

test "freeStringList frees and deinits an owned string list" {
    const alloc = std.testing.allocator;
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }

    try list.append(alloc, try alloc.dupe(u8, "alpha"));
    try list.append(alloc, try alloc.dupe(u8, "beta"));

    freeStringList(alloc, &list);
}

test "StringArrayMap insert, overwrite, get, remove, and iteration order" {
    const alloc = std.testing.allocator;
    var map: StringArrayMap(u32) = .empty;
    defer map.deinit(alloc);

    try map.put(alloc, "alpha", 10);
    try map.put(alloc, "beta", 20);
    try map.put(alloc, "gamma", 30);
    try std.testing.expectEqual(@as(usize, 3), map.count());
    try std.testing.expectEqual(@as(?u32, 10), map.get("alpha"));
    try std.testing.expectEqual(@as(?u32, 20), map.get("beta"));
    try std.testing.expectEqual(@as(?u32, 30), map.get("gamma"));
    try std.testing.expectEqual(@as(?u32, null), map.get("missing"));

    // Overwrite preserves insertion order.
    try map.put(alloc, "beta", 25);
    try std.testing.expectEqual(@as(usize, 3), map.count());
    try std.testing.expectEqual(@as(?u32, 25), map.get("beta"));
    try std.testing.expectEqualStrings("alpha", map.keys()[0]);
    try std.testing.expectEqualStrings("beta", map.keys()[1]);
    try std.testing.expectEqualStrings("gamma", map.keys()[2]);
    try std.testing.expectEqualSlices(u32, &.{ 10, 25, 30 }, map.values());

    // Mutate via getPtr and getOrPut.
    map.getPtr("gamma").?.* = 35;
    const gop = try map.getOrPut(alloc, "delta");
    try std.testing.expect(!gop.found_existing);
    gop.value_ptr.* = 40;
    try std.testing.expectEqual(@as(?u32, 35), map.get("gamma"));
    try std.testing.expectEqual(@as(?u32, 40), map.get("delta"));

    // orderedRemove preserves order of remaining entries.
    const ordered = map.fetchOrderedRemove("beta").?;
    try std.testing.expectEqualStrings("beta", ordered.key);
    try std.testing.expectEqual(@as(u32, 25), ordered.value);
    try std.testing.expectEqualSlices(u32, &.{ 10, 35, 40 }, map.values());
    try std.testing.expectEqualStrings("alpha", map.keys()[0]);
    try std.testing.expectEqualStrings("gamma", map.keys()[1]);
    try std.testing.expectEqualStrings("delta", map.keys()[2]);

    // swapRemove moves last element into removed slot.
    const swapped = map.fetchRemove("alpha").?;
    try std.testing.expectEqualStrings("alpha", swapped.key);
    try std.testing.expectEqual(@as(u32, 10), swapped.value);
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expect(!map.contains("alpha"));
    try std.testing.expectEqual(@as(?u32, 40), map.get("delta"));
    try std.testing.expectEqual(@as(?u32, 35), map.get("gamma"));

    var iter_sum: u32 = 0;
    var it = map.iterator();
    while (it.next()) |entry| {
        iter_sum += entry.value_ptr.*;
        try std.testing.expectEqual(entry.value_ptr.*, map.get(entry.key_ptr.*).?);
    }
    try std.testing.expectEqual(@as(u32, 75), iter_sum);

    map.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), map.count());
    try std.testing.expectEqual(@as(?u32, null), map.get("delta"));
}

test "StringArrayMap grows cleanly across reallocations and supports void values" {
    const alloc = std.testing.allocator;
    var map: StringArrayMap(usize) = .empty;
    defer {
        for (map.keys()) |k| alloc.free(k);
        map.deinit(alloc);
    }

    const total: usize = 200;
    for (0..total) |i| {
        const key = try alloc.print("key-{d}", .{i});
        errdefer alloc.free(key);
        try map.put(alloc, key, i * 3);
    }
    try std.testing.expectEqual(total, map.count());
    for (0..total) |i| {
        var buf: [32]u8 = undefined;
        const key = try std.mem.print(&buf, "key-{d}", .{i});
        try std.testing.expectEqual(@as(?usize, i * 3), map.get(key));
        try std.testing.expectEqualStrings(key, map.keys()[i]);
    }

    var set: StringArrayMap(void) = .empty;
    defer set.deinit(alloc);
    try set.put(alloc, "one", {});
    try set.put(alloc, "two", {});
    try std.testing.expect(set.contains("one"));
    try std.testing.expect(set.remove("one"));
    try std.testing.expect(!set.contains("one"));
    try std.testing.expectEqual(@as(usize, 1), set.count());
}

test "StringArrayMap rolls back key insertion on value-buffer OOM" {
    const testing_allocator = @import("testing_allocator.zig");
    const alloc = testing_allocator.no_resize;

    var key_storage: [20][16]u8 = undefined;
    var keys: [20][]const u8 = undefined;
    for (0..keys.len) |i| {
        keys[i] = std.mem.print(&key_storage[i], "k{d}", .{i}) catch unreachable;
    }

    // Exhaust every allocation point cleanly with FailingAllocator backed by no_resize.
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var probe: StringArrayMap(u64) = .empty;
        defer probe.deinit(failing.allocator());

        var inserted: usize = 0;
        for (keys, 0..) |k, i| {
            probe.put(failing.allocator(), k, i * 10 + 1) catch break;
            inserted += 1;
        }
        try std.testing.expectEqual(inserted, probe.count());
        try std.testing.expectEqual(probe.keys().len, probe.values().len);
        for (0..inserted) |j| {
            try std.testing.expectEqualStrings(keys[j], probe.keys()[j]);
            try std.testing.expectEqual(@as(?u64, j * 10 + 1), probe.get(keys[j]));
        }
        if (inserted < keys.len) {
            try std.testing.expect(!probe.contains(keys[inserted]));
        }
    }
}

test "StringArrayMap.jsonStringify matches std.json.ArrayHashMap" {
    const alloc = std.testing.allocator;
    const Payload = struct {
        count: u32,
        label: ?[]const u8,
    };

    var map: StringArrayMap(Payload) = .empty;
    defer map.deinit(alloc);
    var ref: std.json.ArrayHashMap(Payload) = .{};
    defer ref.deinit(alloc);

    const expectSameJson = struct {
        fn check(a: Allocator, actual_map: StringArrayMap(Payload), expected_map: std.json.ArrayHashMap(Payload)) !void {
            var actual_out: std.Io.Writer.Allocating = .init(a);
            defer actual_out.deinit();
            var expected_out: std.Io.Writer.Allocating = .init(a);
            defer expected_out.deinit();
            try std.json.Stringify.value(actual_map, .{}, &actual_out.writer);
            try std.json.Stringify.value(expected_map, .{}, &expected_out.writer);
            try std.testing.expectEqualStrings(expected_out.written(), actual_out.written());
        }
    }.check;

    try expectSameJson(alloc, map, ref);

    const entries = [_]struct { []const u8, Payload }{
        .{ "plain", .{ .count = 1, .label = "ok" } },
        .{ "quote\"and\\slash\nctrl\x01", .{ .count = 2, .label = null } },
        .{ "utf8-Ω-界", .{ .count = 3, .label = "line1\tline2" } },
    };
    for (entries) |entry| {
        try map.put(alloc, entry[0], entry[1]);
        try ref.map.put(alloc, entry[0], entry[1]);
    }
    try expectSameJson(alloc, map, ref);
}

test "StringArrayMap supports over-aligned value types" {
    const testing_allocator = @import("testing_allocator.zig");
    const alloc = testing_allocator.no_resize;
    const Aligned = struct {
        value: u64 align(64),
    };

    var map: StringArrayMap(Aligned) = .empty;
    defer map.deinit(alloc);

    var key_storage: [40][16]u8 = undefined;
    var keys: [40][]const u8 = undefined;
    for (0..keys.len) |i| {
        keys[i] = std.mem.print(&key_storage[i], "a{d}", .{i}) catch unreachable;
        try map.put(alloc, keys[i], .{ .value = i * 7 });
        const ptr = map.getPtr(keys[i]).?;
        try std.testing.expectEqual(@as(usize, 0), @intFromPtr(ptr) % 64);
    }
    for (keys, 0..) |k, i| {
        try std.testing.expectEqual(@as(u64, i * 7), map.get(k).?.value);
    }

    const removed_ordered = map.fetchOrderedRemove(keys[5]).?;
    try std.testing.expectEqual(@as(u64, 35), removed_ordered.value.value);
    try std.testing.expectEqualStrings(keys[6], map.keys()[5]);

    const removed_swap = map.fetchSwapRemove(keys[0]).?;
    try std.testing.expectEqual(@as(u64, 0), removed_swap.value.value);
    try std.testing.expectEqual(@as(usize, keys.len - 2), map.count());

    map.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), map.count());
}

test "StringArrayMap capacity arithmetic returns OutOfMemory on overflow" {
    const alloc = std.testing.allocator;
    var map: StringArrayMap(u64) = .empty;
    defer map.deinit(alloc);

    try map.put(alloc, "one", 1);
    try std.testing.expectError(error.OutOfMemory, map.ensureUnusedCapacity(alloc, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 1), map.count());
    try std.testing.expectEqual(@as(?u64, 1), map.get("one"));

    var ptr: ?[*]u8 = null;
    var cap: usize = 0;
    const elem_size = @sizeOf(u64);
    const overflow_cap = std.math.maxInt(usize) / elem_size + 1;
    try std.testing.expectError(
        error.OutOfMemory,
        ensureRawCapacity(&ptr, &cap, 0, elem_size, .fromByteUnits(@alignOf(u64)), alloc, overflow_cap),
    );
    try std.testing.expectEqual(@as(?[*]u8, null), ptr);
    try std.testing.expectEqual(@as(usize, 0), cap);
}

test "StringArrayMap rejects overflowing empty ensureUnusedCapacity without corrupting map" {
    const alloc = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    var map: StringArrayMap(u64) = .empty;
    defer map.deinit(alloc);

    try std.testing.expectError(error.OutOfMemory, map.ensureUnusedCapacity(counting.allocator(), std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), map.count());

    try map.put(alloc, "first", 10);
    try map.put(alloc, "second", 20);
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqual(@as(?u64, 10), map.get("first"));
    try std.testing.expectEqual(@as(?u64, 20), map.get("second"));
    try std.testing.expectEqualStrings("first", map.keys()[0]);
    try std.testing.expectEqualStrings("second", map.keys()[1]);
}

test "StringArrayMap rejects overflowing ensureTotalCapacity without corrupting map" {
    const alloc = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    var map: StringArrayMap(u64) = .empty;
    defer map.deinit(alloc);

    try map.put(alloc, "alpha", 1);
    try map.put(alloc, "beta", 2);

    const elem_overflow = std.math.maxInt(usize) / @sizeOf(u64) + 1;
    try std.testing.expectError(error.OutOfMemory, map.ensureTotalCapacity(counting.allocator(), elem_overflow));
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);

    try map.put(alloc, "gamma", 3);
    try std.testing.expectEqual(@as(usize, 3), map.count());
    try std.testing.expectEqual(@as(?u64, 1), map.get("alpha"));
    try std.testing.expectEqual(@as(?u64, 2), map.get("beta"));
    try std.testing.expectEqual(@as(?u64, 3), map.get("gamma"));
    try std.testing.expectEqualStrings("alpha", map.keys()[0]);
    try std.testing.expectEqualStrings("beta", map.keys()[1]);
    try std.testing.expectEqualStrings("gamma", map.keys()[2]);
}

test "StringArrayMap rejects index wrap-around capacity in ReleaseFast without corrupting map" {
    const alloc = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    var map: StringArrayMap(u64) = .empty;
    defer map.deinit(alloc);

    const wrap_cap: usize = if (@bitSizeOf(usize) == 64) 614891469123651716 else std.math.maxInt(usize) / 12 + 1;
    try std.testing.expectError(error.OutOfMemory, map.ensureTotalCapacity(counting.allocator(), wrap_cap));
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), map.count());

    try map.put(alloc, "after", 1);
    try map.put(alloc, "next", 2);
    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqual(@as(?u64, 1), map.get("after"));
    try std.testing.expectEqual(@as(?u64, 2), map.get("next"));
    try std.testing.expectEqualStrings("after", map.keys()[0]);
    try std.testing.expectEqualStrings("next", map.keys()[1]);
}

test "StringArrayMap rejects capacities above std index limit or value-buffer overflow without allocating" {
    const alloc = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    var map: StringArrayMap(u64) = .empty;
    defer map.deinit(alloc);

    try map.put(alloc, "kept", 42);
    try std.testing.expectError(error.OutOfMemory, map.ensureTotalCapacity(counting.allocator(), max_index_capacity + 1));
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);
    try std.testing.expectEqual(@as(usize, 1), map.count());
    try std.testing.expectEqual(@as(?u64, 42), map.get("kept"));
    try std.testing.expectEqualStrings("kept", map.keys()[0]);

    // Value-buffer byte overflow for a capacity within std's index limit must fail before std allocates.
    const huge_elem_size = std.math.maxInt(usize) / 16 + 1;
    try std.testing.expectError(error.OutOfMemory, validateGrowth(0, 0, huge_elem_size, 16));
}
