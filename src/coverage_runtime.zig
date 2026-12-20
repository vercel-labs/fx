//! The coverage recorder of `zig build -Dcoverage=<folder>`, a build that only
//! the nightly CI run makes. The compiler instruments every edge of fx's code
//! and calls `__sanitizer_cov_trace_pc_guard` the first time each edge runs.
//! Each process writes the address of each edge it ran into
//! `<folder>/<pid>.cov`, a file mapped into memory, so a crash or an `_exit`
//! keeps everything recorded so far. The folder is built in, not read from the
//! environment, because tests start fx with an environment of their own. When
//! the file cannot be made, every edge is switched off and costs one load.
//!
//! This file is compiled without the instrumentation and linked into the
//! instrumented executable: the compiler declares the hooks itself, so they
//! cannot live in an instrumented module.

const builtin = @import("builtin");
const coverage_options = @import("coverage_options");

extern "c" fn getpid() c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
extern "c" fn mmap(addr: ?*anyopaque, length: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) *anyopaque;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn snprintf(buffer: [*]u8, size: usize, format: [*:0]const u8, ...) c_int;

/// The stack depth the instrumentation tracks; unused, but it must exist.
export threadlocal var __sancov_lowest_stack: usize = 0;

/// Room for this many edges; fx has far fewer. The file is sparse, so only the
/// pages of edges that ran take space.
const capacity: usize = 1 << 22;

var table: ?[*]usize = null;
var opened = false;
var next_index: u32 = 0;

fn openTable() void {
    opened = true;
    if (builtin.target.os.tag != .linux) return;
    const dir: [:0]const u8 = coverage_options.dir ++ "";
    var path: [4096]u8 = undefined;
    const written = snprintf(&path, path.len, "%s/%d.cov", dir.ptr, getpid());
    if (written <= 0 or written >= path.len) return;
    const o_rdwr = 0o2;
    const o_creat = 0o100;
    const o_cloexec = 0o2000000;
    const fd = open(@ptrCast(&path), o_rdwr | o_creat | o_cloexec, @as(c_uint, 0o644));
    if (fd < 0) return;
    defer _ = close(fd);
    const size = capacity * @sizeOf(usize);
    if (ftruncate(fd, @intCast(size)) != 0) return;
    const prot_read_write = 0x3;
    const map_shared = 0x01;
    const mapped = mmap(null, size, prot_read_write, map_shared, fd, 0);
    if (@intFromPtr(mapped) == ~@as(usize, 0)) return;
    table = @ptrCast(@alignCast(mapped));
}

export fn __sanitizer_cov_trace_pc_guard_init(start: [*]u32, stop: [*]u32) void {
    if (@intFromPtr(start) == @intFromPtr(stop) or start[0] != 0) return;
    if (!opened) openTable();
    const count = (@intFromPtr(stop) - @intFromPtr(start)) / @sizeOf(u32);
    for (start[0..count]) |*guard| {
        if (table == null or next_index >= capacity) {
            guard.* = 0;
            continue;
        }
        next_index += 1;
        guard.* = next_index;
    }
}

export fn __sanitizer_cov_trace_pc_guard(guard: *u32) void {
    const index = guard.*;
    if (index == 0) return;
    guard.* = 0;
    const pcs = table orelse return;
    pcs[index - 1] = @returnAddress();
}
