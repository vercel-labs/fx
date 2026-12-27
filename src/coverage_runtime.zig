//! The coverage recorder of `zig build -Dcoverage=<folder>`, a build that only
//! the nightly CI run makes. The compiler instruments every edge of fx's code
//! and calls `__sanitizer_cov_trace_pc_guard` the first time each edge runs.
//! Each executable or shared library writes the link-time address of each edge
//! it ran into `<folder>/<pid>.cov` (or `<folder>/<pid>-<slide>.cov` for a
//! relocated shared library such as `libfx.node`), a file mapped into memory,
//! so a crash or an `_exit` keeps everything recorded so far. The default folder
//! is built in because tests start fx with an environment of their own; a
//! non-empty `FX_COVERAGE_DIR` overrides it. When the file cannot be made, every
//! edge is switched off and costs one load.
//!
//! This file is compiled without the instrumentation and linked into the
//! instrumented binary: the compiler declares the hooks itself, so they cannot
//! live in an instrumented module. Symbols are exported with hidden visibility
//! so two loaded copies of `libfx.node` in one process do not interpose on each
//! other, and guards are cleared atomically so worker threads and the addon's
//! background core thread can record concurrently without races.

const builtin = @import("builtin");
const std = @import("std");
const coverage_options = @import("coverage_options");

/// `coverage_runtime.o` is linked into both `fx` and `libfx.node`. Leaving
/// Zig's default 256 KiB thread-local signal stack out keeps the shared
/// library's static TLS block small enough for `dlopen` (including loading two
/// copies in one process).
pub const std_options: std.Options = .{
    .signal_stack_size = null,
};

const ElfPhdr = extern struct {
    p_type: u32,
    p_flags: u32,
    p_offset: u64,
    p_vaddr: u64,
    p_paddr: u64,
    p_filesz: u64,
    p_memsz: u64,
    p_align: u64,
};

const DlPhdrInfo = extern struct {
    dlpi_addr: usize,
    dlpi_name: ?[*:0]const u8,
    dlpi_phdr: [*]const ElfPhdr,
    dlpi_phnum: u16,
};

const DlIterateCallback = *const fn (*DlPhdrInfo, usize, ?*anyopaque) callconv(.c) c_int;

extern "c" fn getpid() c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn ftruncate(fd: c_int, length: i64) c_int;
extern "c" fn mmap(addr: ?*anyopaque, length: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) *anyopaque;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn snprintf(buffer: [*]u8, size: usize, format: [*:0]const u8, ...) c_int;
extern "c" fn dl_iterate_phdr(callback: DlIterateCallback, data: ?*anyopaque) c_int;

/// The stack depth the instrumentation tracks; unused, but it must exist.
export threadlocal var __sancov_lowest_stack: usize = 0;

/// Room for this many edges; fx has far fewer. The file is sparse, so only the
/// pages of edges that ran take space.
const capacity: usize = 1 << 22;

var init_lock: u32 = 0;
var table: ?[*]usize = null;
var load_slide: usize = 0;
var opened = false;
var next_index: u32 = 0;

const SlideLookup = struct {
    target: usize,
    slide: usize = 0,
};

fn findSlideCallback(info: *DlPhdrInfo, _: usize, raw: ?*anyopaque) callconv(.c) c_int {
    const lookup: *SlideLookup = @ptrCast(@alignCast(raw.?));
    const pt_load: u32 = 1;
    for (info.dlpi_phdr[0..info.dlpi_phnum]) |phdr| {
        if (phdr.p_type != pt_load) continue;
        const start = info.dlpi_addr +% @as(usize, @intCast(phdr.p_vaddr));
        const end = start +% @as(usize, @intCast(phdr.p_memsz));
        if (lookup.target >= start and lookup.target < end) {
            lookup.slide = info.dlpi_addr;
            return 1;
        }
    }
    return 0;
}

fn detectLoadSlide() usize {
    var lookup = SlideLookup{ .target = @intFromPtr(&sancovGuard) };
    _ = dl_iterate_phdr(findSlideCallback, &lookup);
    return lookup.slide;
}

fn openTable() void {
    opened = true;
    if (builtin.target.os.tag != .linux or @sizeOf(usize) != 8) return;
    load_slide = detectLoadSlide();
    const default_dir: [:0]const u8 = coverage_options.dir ++ "";
    const dir_ptr: [*:0]const u8 = if (getenv("FX_COVERAGE_DIR")) |env_dir|
        (if (env_dir[0] != 0) env_dir else default_dir.ptr)
    else
        default_dir.ptr;
    var path: [4096]u8 = undefined;
    const written = if (load_slide == 0)
        snprintf(&path, path.len, "%s/%d.cov", dir_ptr, getpid())
    else
        snprintf(&path, path.len, "%s/%d-%zx.cov", dir_ptr, getpid(), load_slide);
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

fn sancovGuardInit(start: [*]u32, stop: [*]u32) callconv(.c) void {
    if (@intFromPtr(start) == @intFromPtr(stop)) return;
    while (@cmpxchgWeak(u32, &init_lock, 0, 1, .acquire, .monotonic) != null) {}
    defer @atomicStore(u32, &init_lock, 0, .release);

    if (@atomicLoad(u32, &start[0], .monotonic) != 0) return;
    if (!opened) openTable();
    const count = (@intFromPtr(stop) - @intFromPtr(start)) / @sizeOf(u32);
    for (start[0..count]) |*guard| {
        if (table == null or next_index >= capacity) {
            @atomicStore(u32, guard, 0, .release);
            continue;
        }
        next_index += 1;
        @atomicStore(u32, guard, next_index, .release);
    }
}

fn sancovGuard(guard: *u32) callconv(.c) void {
    if (@atomicLoad(u32, guard, .monotonic) == 0) return;
    const index = @atomicRmw(u32, guard, .Xchg, 0, .acquire);
    if (index == 0) return;
    const pcs = table orelse return;
    @atomicStore(usize, &pcs[index - 1], @returnAddress() -% load_slide, .monotonic);
}

comptime {
    @export(&sancovGuardInit, .{ .name = "__sanitizer_cov_trace_pc_guard_init", .visibility = .hidden });
    @export(&sancovGuard, .{ .name = "__sanitizer_cov_trace_pc_guard", .visibility = .hidden });
}
