const std = @import("std");
const json_decode = @import("json_decode.zig");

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
const max_raw_bytes: usize = std.math.maxInt(isize);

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
        const new_bytes = std.math.mul(usize, better, elem_size) catch return error.OutOfMemory;
        if (new_bytes > max_raw_bytes) return error.OutOfMemory;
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
    if (new_bytes > max_raw_bytes) return error.OutOfMemory;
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

const RawList = struct {
    ptr: [*]u8,
    len: usize,
    cap: usize,
};

fn packMeta(comptime elem_size: usize, comptime alignment: Alignment) usize {
    return (elem_size << 6) | @as(usize, @backingInt(alignment));
}

fn unpackElemSize(meta: usize) usize {
    return meta >> 6;
}

fn unpackAlignment(meta: usize) Alignment {
    return @fromBackingInt(@intCast(@as(u6, @truncate(meta & 0x3f))));
}

noinline fn ensureListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
    new_cap: usize,
) Allocator.Error!void {
    if (new_cap <= raw.cap) return;
    var p: ?[*]u8 = if (raw.cap == 0) null else raw.ptr;
    try ensureRawCapacity(&p, &raw.cap, raw.len, unpackElemSize(meta), unpackAlignment(meta), gpa, new_cap);
    if (p) |q| raw.ptr = q;
}

noinline fn freeListRaw(raw: *RawList, meta: usize, gpa: Allocator) void {
    var p: ?[*]u8 = if (raw.cap == 0) null else raw.ptr;
    freeRawBuf(&p, &raw.cap, unpackElemSize(meta), unpackAlignment(meta), gpa);
    raw.len = 0;
}

noinline fn appendListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
    src: *const anyopaque,
) Allocator.Error!void {
    const next_len = std.math.add(usize, raw.len, 1) catch return error.OutOfMemory;
    if (next_len > raw.cap) {
        try ensureListRaw(raw, meta, gpa, next_len);
    }
    const elem_size = unpackElemSize(meta);
    if (elem_size > 0) {
        const off = raw.len * elem_size;
        @memcpy(raw.ptr[off .. off + elem_size], @as([*]const u8, @ptrCast(src))[0..elem_size]);
    }
    raw.len = next_len;
}

noinline fn appendSliceListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
    src: [*]const u8,
    count: usize,
) Allocator.Error!void {
    if (count == 0) return;
    const next_len = std.math.add(usize, raw.len, count) catch return error.OutOfMemory;
    if (next_len > raw.cap) {
        try ensureListRaw(raw, meta, gpa, next_len);
    }
    const elem_size = unpackElemSize(meta);
    if (elem_size > 0) {
        const off = raw.len * elem_size;
        const nbytes = count * elem_size;
        @memcpy(raw.ptr[off .. off + nbytes], src[0..nbytes]);
    }
    raw.len = next_len;
}

noinline fn toOwnedSliceListRaw(
    raw: *RawList,
    meta: usize,
    gpa: Allocator,
) Allocator.Error!?[*]u8 {
    const elem_size = unpackElemSize(meta);
    if (raw.len == 0 or elem_size == 0) {
        freeListRaw(raw, meta, gpa);
        return null;
    }
    const alignment = unpackAlignment(meta);
    const old_ptr = raw.ptr;
    const old_bytes = raw.cap * elem_size;
    const new_bytes = raw.len * elem_size;
    const old_slice = old_ptr[0..old_bytes];
    if (gpa.rawResize(old_slice, alignment, new_bytes, @returnAddress())) {
        raw.cap = 0;
        raw.len = 0;
        return old_ptr;
    }
    const fresh = gpa.rawAlloc(new_bytes, alignment, @returnAddress()) orelse return error.OutOfMemory;
    @memcpy(fresh[0..new_bytes], old_ptr[0..new_bytes]);
    gpa.rawFree(old_slice, alignment, @returnAddress());
    raw.cap = 0;
    raw.len = 0;
    return fresh;
}

noinline fn orderedRemoveRaw(
    ptr: [*]u8,
    len: *usize,
    elem_size: usize,
    index: usize,
    dst: *anyopaque,
) void {
    const old_len = len.*;
    const off = index * elem_size;
    if (elem_size > 0) {
        @memcpy(@as([*]u8, @ptrCast(dst))[0..elem_size], ptr[off .. off + elem_size]);
        const tail_bytes = (old_len - index - 1) * elem_size;
        if (tail_bytes > 0) {
            @memmove(ptr[off .. off + tail_bytes], ptr[off + elem_size .. off + elem_size + tail_bytes]);
        }
    }
    len.* = old_len - 1;
}

/// Type-erased growable list for cold, non-`u8` element types. Shares one
/// byte-erased growth, append, shrink-to-owned, ordered-remove, and free core
/// across element types `T` instead of monomorphizing `std.ArrayList(T)` once
/// per `T`. Keep `u8` builders and hot paths on `std.ArrayList` directly.
pub fn List(comptime T: type) type {
    return struct {
        const Self = @This();
        const is_zero_sized = @sizeOf(T) == 0;
        const elem_align: Alignment = if (is_zero_sized) .@"1" else .fromByteUnits(@alignOf(T));
        const elem_meta: usize = packMeta(@sizeOf(T), elem_align);

        fn emptySlice() []T {
            return @as([*]T, @ptrFromInt(@alignOf(T)))[0..0];
        }

        items: []T = emptySlice(),
        capacity: usize = 0,

        pub const empty: Self = .{};

        fn toRaw(self: Self) RawList {
            return .{
                .ptr = if (comptime is_zero_sized) @ptrFromInt(1) else @ptrCast(self.items.ptr),
                .len = self.items.len,
                .cap = self.capacity,
            };
        }

        fn applyRaw(self: *Self, raw: RawList) void {
            const typed: [*]T = if (comptime is_zero_sized)
                @ptrFromInt(@alignOf(T))
            else
                @ptrCast(@alignCast(raw.ptr));
            self.items = typed[0..raw.len];
            self.capacity = raw.cap;
        }

        fn zeroValue() T {
            const z: T = undefined;
            return z;
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            if (comptime !is_zero_sized) {
                var raw = self.toRaw();
                freeListRaw(&raw, elem_meta, gpa);
            }
            self.items = emptySlice();
            self.capacity = 0;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.items.len = 0;
        }

        pub fn ensureTotalCapacity(self: *Self, gpa: Allocator, new_capacity: usize) Allocator.Error!void {
            if (new_capacity <= self.capacity) return;
            if (comptime is_zero_sized) {
                self.capacity = new_capacity;
                return;
            }
            var raw = self.toRaw();
            try ensureListRaw(&raw, elem_meta, gpa, new_capacity);
            self.applyRaw(raw);
        }

        pub fn ensureUnusedCapacity(self: *Self, gpa: Allocator, additional_count: usize) Allocator.Error!void {
            const total = std.math.add(usize, self.items.len, additional_count) catch return error.OutOfMemory;
            try self.ensureTotalCapacity(gpa, total);
        }

        pub fn append(self: *Self, gpa: Allocator, item: T) Allocator.Error!void {
            if (comptime is_zero_sized) {
                const next_len = std.math.add(usize, self.items.len, 1) catch return error.OutOfMemory;
                self.items.len = next_len;
                if (next_len > self.capacity) self.capacity = next_len;
                return;
            }
            var raw = self.toRaw();
            const copy = item;
            try appendListRaw(&raw, elem_meta, gpa, @ptrCast(&copy));
            self.applyRaw(raw);
        }

        pub fn appendAssumeCapacity(self: *Self, item: T) void {
            std.debug.assert(self.items.len < self.capacity);
            const idx = self.items.len;
            self.items.len = idx + 1;
            if (comptime !is_zero_sized) {
                self.items[idx] = item;
            }
        }

        pub fn appendSlice(self: *Self, gpa: Allocator, slice: []const T) Allocator.Error!void {
            if (slice.len == 0) return;
            if (comptime is_zero_sized) {
                const next_len = std.math.add(usize, self.items.len, slice.len) catch return error.OutOfMemory;
                self.items.len = next_len;
                if (next_len > self.capacity) self.capacity = next_len;
                return;
            }
            var raw = self.toRaw();
            try appendSliceListRaw(&raw, elem_meta, gpa, @ptrCast(slice.ptr), slice.len);
            self.applyRaw(raw);
        }

        /// Caller owns the returned slice and frees it with `gpa.free`.
        pub fn toOwnedSlice(self: *Self, gpa: Allocator) Allocator.Error![]T {
            const old_len = self.items.len;
            if (comptime is_zero_sized) {
                self.items = emptySlice();
                self.capacity = 0;
                return @as([*]T, @ptrFromInt(@alignOf(T)))[0..old_len];
            }
            var raw = self.toRaw();
            const owned = try toOwnedSliceListRaw(&raw, elem_meta, gpa);
            self.items = emptySlice();
            self.capacity = 0;
            const typed: [*]T = if (owned) |p| @ptrCast(@alignCast(p)) else @ptrFromInt(@alignOf(T));
            return typed[0..old_len];
        }

        pub fn orderedRemove(self: *Self, index: usize) T {
            _ = self.items[index];
            if (comptime is_zero_sized) {
                self.items.len -= 1;
                return zeroValue();
            }
            var out: T = undefined;
            var len = self.items.len;
            orderedRemoveRaw(@ptrCast(self.items.ptr), &len, @sizeOf(T), index, @ptrCast(&out));
            self.items.len = len;
            return out;
        }

        pub fn swapRemove(self: *Self, index: usize) T {
            const val = self.items[index];
            const last = self.items.len - 1;
            if (comptime !is_zero_sized) {
                if (index != last) self.items[index] = self.items[last];
            }
            self.items.len = last;
            return val;
        }
    };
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

        pub fn jsonParse(
            allocator: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            var map: Self = .empty;
            errdefer map.deinit(allocator);

            if (.object_begin != try source.next()) return error.UnexpectedToken;
            const max_value_len = options.max_value_len orelse std.json.default_max_value_len;
            while (true) {
                const token = try source.nextAllocMax(allocator, options.allocate.?, max_value_len);
                switch (token) {
                    inline .string, .allocated_string => |k| {
                        const gop = map.getOrPut(allocator, k) catch |err| {
                            if (token == .allocated_string) allocator.free(k);
                            return err;
                        };
                        if (gop.found_existing) {
                            if (token == .allocated_string) allocator.free(k);
                            switch (options.duplicate_field_behavior) {
                                .use_first => {
                                    // Parse and ignore the redundant value so type checks still run.
                                    _ = try parseJsonValue(allocator, source, options);
                                    continue;
                                },
                                .@"error" => return error.DuplicateField,
                                .use_last => {},
                            }
                        }
                        const parsed = try parseJsonValue(allocator, source, options);
                        if (comptime !is_zero_sized) gop.value_ptr.* = parsed;
                    },
                    .object_end => break,
                    else => return error.UnexpectedToken,
                }
            }
            return map;
        }

        fn parseJsonValue(
            allocator: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!V {
            if (comptime @TypeOf(source) == *std.json.Scanner) {
                return json_decode.innerParse(V, allocator, source, options);
            }
            return std.json.innerParse(V, allocator, source, options);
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

test "List growth, append, appendSlice, removes, clear, and toOwnedSlice" {
    const testing_allocator = @import("testing_allocator.zig");
    const alloc = testing_allocator.no_resize;

    var list: List(u32) = .empty;
    defer list.deinit(alloc);

    // Empty toOwnedSlice allocates nothing and returns empty slice.
    const empty_owned = try list.toOwnedSlice(alloc);
    defer alloc.free(empty_owned);
    try std.testing.expectEqual(@as(usize, 0), empty_owned.len);

    // Grow across several reallocations.
    for (0..120) |i| {
        try list.append(alloc, @intCast(i * 3));
    }
    try std.testing.expectEqual(@as(usize, 120), list.items.len);
    for (0..120) |i| {
        try std.testing.expectEqual(@as(u32, @intCast(i * 3)), list.items[i]);
    }

    try list.appendSlice(alloc, &.{ 1000, 1001, 1002 });
    try std.testing.expectEqual(@as(usize, 123), list.items.len);
    try std.testing.expectEqual(@as(u32, 1002), list.items[122]);

    // orderedRemove preserves tail order.
    const removed_ord = list.orderedRemove(1);
    try std.testing.expectEqual(@as(u32, 3), removed_ord);
    try std.testing.expectEqual(@as(u32, 6), list.items[1]);
    try std.testing.expectEqual(@as(usize, 122), list.items.len);

    // swapRemove moves last element into removed slot.
    const removed_swp = list.swapRemove(0);
    try std.testing.expectEqual(@as(u32, 0), removed_swp);
    try std.testing.expectEqual(@as(u32, 1002), list.items[0]);
    try std.testing.expectEqual(@as(usize, 121), list.items.len);

    // Removing the last element works cleanly in both modes.
    try std.testing.expectEqual(@as(u32, 1001), list.orderedRemove(list.items.len - 1));
    try std.testing.expectEqual(@as(u32, 1000), list.swapRemove(list.items.len - 1));

    const cap_before = list.capacity;
    list.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expectEqual(cap_before, list.capacity);

    try list.appendSlice(alloc, &.{ 7, 8, 9 });
    const owned = try list.toOwnedSlice(alloc);
    defer alloc.free(owned);
    try std.testing.expectEqualSlices(u32, &.{ 7, 8, 9 }, owned);
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expectEqual(@as(usize, 0), list.capacity);

    try list.ensureUnusedCapacity(alloc, 2);
    list.appendAssumeCapacity(10);
    list.appendAssumeCapacity(11);
    try std.testing.expectEqualSlices(u32, &.{ 10, 11 }, list.items);
}

test "List handles OOM at every allocation without leaks or corruption" {
    const testing_allocator = @import("testing_allocator.zig");
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            var list: List(u64) = .empty;
            defer list.deinit(alloc);

            for (0..30) |i| {
                const prev_len = list.items.len;
                list.append(alloc, i * 11 + 3) catch |err| {
                    try std.testing.expectEqual(prev_len, list.items.len);
                    for (0..prev_len) |j| {
                        try std.testing.expectEqual(@as(u64, j * 11 + 3), list.items[j]);
                    }
                    return err;
                };
            }

            const batch = [_]u64{ 900, 901, 902, 903, 904, 905, 906, 907, 908, 909 };
            list.appendSlice(alloc, &batch) catch |err| {
                try std.testing.expectEqual(@as(usize, 30), list.items.len);
                for (0..30) |j| {
                    try std.testing.expectEqual(@as(u64, j * 11 + 3), list.items[j]);
                }
                return err;
            };

            const owned = list.toOwnedSlice(alloc) catch |err| {
                try std.testing.expectEqual(@as(usize, 40), list.items.len);
                try std.testing.expectEqual(@as(u64, 909), list.items[39]);
                return err;
            };
            defer alloc.free(owned);
            try std.testing.expectEqual(@as(usize, 40), owned.len);
            try std.testing.expectEqual(@as(u64, 3), owned[0]);
            try std.testing.expectEqual(@as(u64, 909), owned[39]);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

test "List preserves every element alignment including odd-sized and over-aligned types" {
    const testing_allocator = @import("testing_allocator.zig");
    const alloc = testing_allocator.no_resize;

    const Odd3 = struct { a: u8, b: u8, c: u8 };
    const Align2 = struct { v: u16 };
    const Align4 = struct { v: u32 };
    const Align8 = struct { ptr: []const u8, n: usize };
    const Align16 = struct { ts: i96, id: u64 };
    const Align64 = struct { v: u64 align(64) };

    const checkAligned = struct {
        fn run(comptime T: type, a: Allocator, make: fn (usize) T, read: fn (T) usize) !void {
            var list: List(T) = .empty;
            defer list.deinit(a);

            for (0..40) |i| {
                try list.append(a, make(i));
                try std.testing.expectEqual(@as(usize, 0), @intFromPtr(list.items.ptr) % @alignOf(T));
            }
            try list.appendSlice(a, &.{ make(40), make(41), make(42) });
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(list.items.ptr) % @alignOf(T));

            const removed = list.orderedRemove(5);
            try std.testing.expectEqual(read(make(5)), read(removed));
            try std.testing.expectEqual(read(make(6)), read(list.items[5]));

            const swapped = list.swapRemove(0);
            try std.testing.expectEqual(read(make(0)), read(swapped));
            try std.testing.expectEqual(read(make(42)), read(list.items[0]));

            const owned = try list.toOwnedSlice(a);
            defer a.free(owned);
            try std.testing.expectEqual(@as(usize, 0), @intFromPtr(owned.ptr) % @alignOf(T));
            try std.testing.expectEqual(@as(usize, 41), owned.len);
            try std.testing.expectEqual(read(make(42)), read(owned[0]));
        }
    }.run;

    try checkAligned(bool, alloc, struct {
        fn f(i: usize) bool {
            return (i & 1) == 1;
        }
    }.f, struct {
        fn r(v: bool) usize {
            return if (v) 1 else 0;
        }
    }.r);
    try checkAligned(Odd3, alloc, struct {
        fn f(i: usize) Odd3 {
            return .{ .a = @truncate(i), .b = @truncate(i + 1), .c = @truncate(i + 2) };
        }
    }.f, struct {
        fn r(v: Odd3) usize {
            return v.a;
        }
    }.r);
    try checkAligned(Align2, alloc, struct {
        fn f(i: usize) Align2 {
            return .{ .v = @intCast(i) };
        }
    }.f, struct {
        fn r(v: Align2) usize {
            return v.v;
        }
    }.r);
    try checkAligned(Align4, alloc, struct {
        fn f(i: usize) Align4 {
            return .{ .v = @intCast(i) };
        }
    }.f, struct {
        fn r(v: Align4) usize {
            return v.v;
        }
    }.r);
    try checkAligned(Align8, alloc, struct {
        fn f(i: usize) Align8 {
            return .{ .ptr = "x", .n = i };
        }
    }.f, struct {
        fn r(v: Align8) usize {
            return v.n;
        }
    }.r);
    try checkAligned(Align16, alloc, struct {
        fn f(i: usize) Align16 {
            return .{ .ts = @intCast(i), .id = i };
        }
    }.f, struct {
        fn r(v: Align16) usize {
            return @intCast(v.id);
        }
    }.r);
    try checkAligned(Align64, alloc, struct {
        fn f(i: usize) Align64 {
            return .{ .v = i };
        }
    }.f, struct {
        fn r(v: Align64) usize {
            return @intCast(v.v);
        }
    }.r);
}

test "List supports zero-sized element types without allocating" {
    const alloc = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(alloc, .{});
    const Empty = struct {};

    var list: List(Empty) = .empty;
    defer list.deinit(counting.allocator());

    try list.ensureTotalCapacity(counting.allocator(), 10);
    try list.append(counting.allocator(), .{});
    try list.appendSlice(counting.allocator(), &.{ .{}, .{}, .{} });
    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    _ = list.orderedRemove(1);
    _ = list.swapRemove(0);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);

    // Overflow on ZST ensureUnusedCapacity returns OutOfMemory cleanly.
    try std.testing.expectError(error.OutOfMemory, list.ensureUnusedCapacity(counting.allocator(), std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 2), list.items.len);

    const owned = try list.toOwnedSlice(counting.allocator());
    defer counting.allocator().free(owned);
    try std.testing.expectEqual(@as(usize, 2), owned.len);
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);
}

test "List rejects overflowing capacity requests without allocating or corrupting state" {
    const alloc = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(alloc, .{});

    // Empty 1-byte element list: maxInt(usize) and maxInt(isize)+1 must fail with zero allocations.
    var flags: List(bool) = .empty;
    defer flags.deinit(alloc);
    try std.testing.expectError(error.OutOfMemory, flags.ensureUnusedCapacity(counting.allocator(), std.math.maxInt(usize)));
    try std.testing.expectError(error.OutOfMemory, flags.ensureTotalCapacity(counting.allocator(), @as(usize, std.math.maxInt(isize)) + 1));
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);
    try flags.append(alloc, true);
    try flags.append(alloc, false);
    try std.testing.expectEqualSlices(bool, &.{ true, false }, flags.items);

    // Non-empty u64 list: elem_size multiply overflow and add overflow leave state intact.
    var nums: List(u64) = .empty;
    defer nums.deinit(alloc);
    try nums.append(alloc, 10);
    try nums.append(alloc, 20);
    const elem_overflow = std.math.maxInt(usize) / @sizeOf(u64) + 1;
    try std.testing.expectError(error.OutOfMemory, nums.ensureTotalCapacity(counting.allocator(), elem_overflow));
    try std.testing.expectError(error.OutOfMemory, nums.ensureUnusedCapacity(counting.allocator(), std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);

    try nums.append(alloc, 30);
    try std.testing.expectEqualSlices(u64, &.{ 10, 20, 30 }, nums.items);
    const owned = try nums.toOwnedSlice(alloc);
    defer alloc.free(owned);
    try std.testing.expectEqualSlices(u64, &.{ 10, 20, 30 }, owned);
}

test "List zero-capacity ensure calls on empty, post-toOwnedSlice, and post-deinit lists are safe no-ops" {
    const alloc = std.testing.allocator;
    const Align64 = struct { v: u64 align(64) };

    const check = struct {
        fn run(comptime T: type, a: Allocator, sample: T) !void {
            var counting = std.testing.FailingAllocator.init(a, .{});
            var list: List(T) = .empty;
            defer list.deinit(a);

            try list.ensureTotalCapacity(counting.allocator(), 0);
            try list.ensureUnusedCapacity(counting.allocator(), 0);
            try list.appendSlice(counting.allocator(), &.{});
            try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);

            try list.append(a, sample);
            const owned = try list.toOwnedSlice(a);
            defer a.free(owned);

            try list.ensureTotalCapacity(counting.allocator(), 0);
            try list.ensureUnusedCapacity(counting.allocator(), 0);
            try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);

            try list.append(a, sample);
            list.deinit(a);

            try list.ensureTotalCapacity(counting.allocator(), 0);
            try list.ensureUnusedCapacity(counting.allocator(), 0);
            try std.testing.expectEqual(@as(usize, 0), counting.alloc_index);
        }
    }.run;

    try check(u32, alloc, 7);
    try check(u64, alloc, 11);
    try check(Align64, alloc, .{ .v = 13 });
}

test "StringArrayMap.jsonParse matches std.json.ArrayHashMap semantics" {
    const alloc = std.testing.allocator;
    const Map = StringArrayMap(json_decode.Text);
    const StdMap = std.json.ArrayHashMap(json_decode.Text);

    const docs = [_][]const u8{
        "{}",
        "{\"a\":\"one\",\"b\":\"two\"}",
        "{\"\\u0061\":\"escaped\",\"b\":\"two\"}",
        "{\"a\":\"first\",\"a\":\"second\"}",
        "{\"a\":\"first\",\"\\u0061\":\"second\"}",
        "{\"a\":\"first\",\"a\":123}",
        "{\"a\":[27,91]}",
        "[]",
        "null",
    };
    const all_opts = [_]std.json.ParseOptions{
        .{},
        .{ .allocate = .alloc_always },
        .{ .duplicate_field_behavior = .use_first },
        .{ .duplicate_field_behavior = .use_last },
        .{ .duplicate_field_behavior = .use_last, .allocate = .alloc_always },
    };

    for (docs) |doc| {
        for (all_opts) |opts| {
            var expected_arena: std.heap.ArenaAllocator = .init(alloc);
            defer expected_arena.deinit();
            var actual_arena: std.heap.ArenaAllocator = .init(alloc);
            defer actual_arena.deinit();

            const expected = json_decode.parseFromSliceLeaky(StdMap, expected_arena.allocator(), doc, opts);
            const actual = json_decode.parseFromSliceLeaky(Map, actual_arena.allocator(), doc, opts);
            if (expected) |ev| {
                const av = try actual;
                try std.testing.expectEqual(ev.map.count(), av.count());
                for (ev.map.keys(), ev.map.values(), av.keys(), av.values()) |ek, e_val, ak, a_val| {
                    try std.testing.expectEqualStrings(ek, ak);
                    try std.testing.expectEqualStrings(e_val.text, a_val.text);
                }
            } else |ee| {
                try std.testing.expectError(ee, actual);
            }
        }
    }

    // Verify max_value_len and non-leaky parseFromSlice cleanup on success and error.
    var parsed = try json_decode.parseFromSlice(StringArrayMap(u32), alloc, "{\"k\":7,\"\\u006d\":9}", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?u32, 7), parsed.value.get("k"));
    try std.testing.expectEqual(@as(?u32, 9), parsed.value.get("m"));

    try std.testing.expectError(
        error.ValueTooLong,
        json_decode.parseFromSlice(StringArrayMap(u32), alloc, "{\"toolong\":1}", .{ .max_value_len = 4, .allocate = .alloc_always }),
    );
    try std.testing.expectError(
        error.ValueTooLong,
        json_decode.parseFromSlice(StringArrayMap(u32), alloc, "{\"\\u0074oolong\":1}", .{ .max_value_len = 4 }),
    );
    try std.testing.expectError(
        error.DuplicateField,
        json_decode.parseFromSlice(StringArrayMap(u32), alloc, "{\"a\":1,\"\\u0061\":2}", .{}),
    );
}
