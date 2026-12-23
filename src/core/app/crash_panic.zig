//! Saves a crash record when fx panics or takes a segfault, so `/trace` can show it as `last_crash`.
//!
//! When a panic or a segfault starts, the handler writes two JSON lines to
//! `~/.fx/diagnostics/last-crash.jsonl.<pid>.tmp`, syncs it to disk, and renames
//! it over `last-crash.jsonl`, so a failed write keeps the last saved record. The
//! lines are the `fx_trace` header and a `fatal_error` record. Its error is
//! `panic` for a panic and `signal` for a segfault. `trace_report.zig` reads that
//! file. The message is masked for secrets first, whole or ended by a cut
//! marker, by `text_utils.maskSecretsCutShortInto`, which reads past the kept
//! bytes for a cut marker that ends a secret they hold. The handler then calls `std.debug.defaultPanic` or
//! `std.debug.defaultHandleSegfault`, so stderr and the abort stay as they were.
//!
//! The handler can run on any thread and in any state, so it does not allocate
//! or take a lock. `prepare` computes the paths at startup. The handler creates
//! the fx folder and the `diagnostics` folder when they are missing, both private
//! to the user, and writes only through folders it opened without following links.
//! A call that fails is ignored, except that a failed save, a refused folder, and
//! the saved path are written to stderr.
//! The renderer event ring is not saved, because reading it needs a blocking
//! lock that the handler does not take. fx's `main` attaches Zig's segfault
//! handler first, because fx exports its own C `main` and Zig's start code does
//! not attach it. That handler calls `root.debug.handleSegfault`, which
//! `main.zig` sets to `handleSegfault` here. It covers SIGSEGV, SIGBUS, SIGILL,
//! and SIGFPE, and ends in `std.debug.defaultHandleSegfault`, which prints the
//! signal and its address, then a stack trace only in builds with debug info.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");
const local_time = @import("../shared/local_time.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const trace_report = @import("trace_report.zig");
const writeJsonStr = @import("../../acp/jsonrpc.zig").writeJsonStr;

/// The most bytes of a message that the record keeps. Escaping can make
/// the kept text up to six times longer, which still fits `record_buf_bytes`.
const max_message_bytes = 512;
/// The masked message is taken one byte past `max_message_bytes`, so the UTF-8
/// cut sees the byte after the kept text, as it does on the whole message.
const masked_buf_bytes = max_message_bytes + 1;
/// Holds both lines at the longest kept message, with room for long version
/// and commit text.
const record_buf_bytes = 8192;
const path_max_bytes = 1024;
const not_utf8_note = "panic message is not valid UTF-8";

/// The fx folder's path (`~/.fx` by default), with a zero after it. `prepare` sets it.
var fx_dir_buf: [path_max_bytes:0]u8 = undefined;
/// The diagnostics folder's path, with a zero after it. `prepare` sets it.
var dir_buf: [path_max_bytes:0]u8 = undefined;
/// The crash file's path, with a zero after it. `prepare` sets it.
var path_buf: [path_max_bytes:0]u8 = undefined;
/// The temporary file's path, with a zero after it. The handler writes the
/// record there, then renames it over the crash file. The name ends in the
/// process ID, so two fx processes that panic at once never share it.
/// `prepare` sets it.
var tmp_path_buf: [path_max_bytes:0]u8 = undefined;
/// Where the temporary file's name starts in `tmp_path_buf`, after the folder.
var tmp_name_offset: usize = 0;
/// Zero means no path is set, so the handler writes no record.
var path_len: usize = 0;
/// Set by the first crash, panic or segfault. A crash that finds it set skips the save.
var handling: std.atomic.Value(bool) = .init(false);
/// Storage for the record, so the handler needs no stack space for it.
var record_buf: [record_buf_bytes]u8 = undefined;

/// Computes the fx folder, the diagnostics folder, the crash file's path, and the
/// temporary file's path under `home`, in the folder that `trace_report.zig` reads
/// `last-crash.jsonl` from. It allocates nothing, does no file I/O, and creates
/// no folder. A path that does not fit leaves no path set, so the handler writes
/// no record.
pub fn prepare(home: []const u8) void {
    path_len = 0;
    const fx_len = printPath(&fx_dir_buf, "{s}/{s}", .{
        profile_paths.rootParent(home),
        profile_paths.rootName(),
    }) orelse return;
    const dir_len = printPath(&dir_buf, "{s}/{s}", .{
        fx_dir_buf[0..fx_len],
        profile_paths.diagnostics_dir_name,
    }) orelse return;
    const dir = dir_buf[0..dir_len];
    const file_len = printPath(&path_buf, "{s}/{s}", .{ dir, profile_paths.last_crash_report_file_name }) orelse return;
    _ = printPath(&tmp_path_buf, "{s}/{s}.{d}.tmp", .{
        dir,
        profile_paths.last_crash_report_file_name,
        std.c.getpid(),
    }) orelse return;
    tmp_name_offset = dir.len + 1;
    if (computeImageRange()) |range| {
        cached_image_base.store(range.base, .monotonic);
        cached_image_extent.store(range.extent, .release);
    }
    path_len = file_len;
}

/// Prints a path into `buf` with a zero after it, and returns its length. Null
/// when the path and its zero do not fit, so a path is never cut short.
fn printPath(buf: *[path_max_bytes:0]u8, comptime fmt: []const u8, args: anytype) ?usize {
    const text = std.mem.print(buf[0 .. path_max_bytes - 1], fmt, args) catch return null;
    buf[text.len] = 0;
    return text.len;
}

/// Called once a full crash report is saved. A crash that comes later in this
/// process, such as one during shutdown, then skips its save, so it does not
/// replace the full report with the short crash record. It still prints and aborts.
pub fn noteReportSaved() void {
    handling.store(true, .seq_cst);
}

/// Whether this crash may save its record: only the first one may.
fn claimSave() bool {
    return !handling.swap(true, .seq_cst);
}

const ImageRange = struct {
    base: usize,
    extent: usize,
};

var cached_image_base: std.atomic.Value(usize) = .init(0);
var cached_image_extent: std.atomic.Value(usize) = .init(0);

/// Load address and executable extent of the main executable image, computed at
/// startup so crash handlers never call into dyld or walk headers while
/// panicking or handling a signal.
fn computeImageRange() ?ImageRange {
    if (comptime builtin.output_mode != .Exe) return null;
    return switch (comptime builtin.target.ofmt) {
        .macho => computeMachoImageRange(),
        .elf => computeElfImageRange(),
        else => null,
    };
}

fn computeMachoImageRange() ?ImageRange {
    // Zig's std.c exports a weak dummy `_mh_execute_header` in __DATA,
    // which sits above __TEXT when linked into an executable. Ask dyld
    // once at startup for image 0's real Mach-O header and walk its load
    // commands for `__TEXT`'s `vmsize`.
    const header = std.c._dyld_get_image_header(0) orelse return null;
    if (header.magic != std.macho.MH_MAGIC_64) return null;
    const base = @intFromPtr(header);
    const cmds_ptr: [*]const u8 = @ptrFromInt(base + @sizeOf(std.macho.mach_header_64));
    const total: usize = header.sizeofcmds;
    var offset: usize = 0;
    for (0..header.ncmds) |_| {
        if (offset + @sizeOf(std.macho.load_command) > total) break;
        const lc = std.mem.bytesToValue(
            std.macho.load_command,
            cmds_ptr[offset..][0..@sizeOf(std.macho.load_command)],
        );
        if (lc.cmdsize < @sizeOf(std.macho.load_command) or offset + lc.cmdsize > total) break;
        if (lc.cmd == .SEGMENT_64 and lc.cmdsize >= @sizeOf(std.macho.segment_command_64)) {
            const seg = std.mem.bytesToValue(
                std.macho.segment_command_64,
                cmds_ptr[offset..][0..@sizeOf(std.macho.segment_command_64)],
            );
            if (std.mem.eql(u8, std.mem.sliceTo(&seg.segname, 0), "__TEXT")) {
                const extent = std.math.cast(usize, seg.vmsize) orelse return null;
                if (extent == 0) return null;
                return .{ .base = base, .extent = extent };
            }
        }
        offset += lc.cmdsize;
    }
    return null;
}

fn computeElfImageRange() ?ImageRange {
    if (comptime builtin.target.os.tag == .linux) {
        const getauxval = if (builtin.link_libc) std.c.getauxval else std.os.linux.getauxval;
        const phdr_addr = getauxval(std.elf.AT.PHDR);
        const phentsize = getauxval(std.elf.AT.PHENT);
        const phnum = getauxval(std.elf.AT.PHNUM);
        if (phdr_addr == 0 or phentsize < @sizeOf(std.elf.ElfN.Phdr) or phnum == 0) return null;
        return computeElfImageRangeFromPhdrs(@ptrFromInt(phdr_addr), phdr_addr, phentsize, phnum, null);
    } else {
        const Ehdr = struct {
            extern const __ehdr_start: u8;
        };
        const base = @intFromPtr(&Ehdr.__ehdr_start);
        const base_bytes: [*]const u8 = @ptrFromInt(base);
        const ehdr = std.mem.bytesToValue(std.elf.ElfN.Ehdr, base_bytes[0..@sizeOf(std.elf.ElfN.Ehdr)]);
        if (!std.mem.eql(u8, &ehdr.ident.magic, std.elf.MAGIC)) return null;
        if (ehdr.phentsize < @sizeOf(std.elf.ElfN.Phdr) or ehdr.phnum == 0 or ehdr.phoff == 0) return null;
        const phoff = std.math.cast(usize, ehdr.phoff) orelse return null;
        const phdr_addr = std.math.add(usize, base, phoff) catch return null;
        return computeElfImageRangeFromPhdrs(base_bytes + phoff, phdr_addr, ehdr.phentsize, ehdr.phnum, base);
    }
}

fn computeElfImageRangeFromPhdrs(
    phdr_bytes: [*]const u8,
    phdr_addr: usize,
    phentsize: usize,
    phnum: usize,
    known_base: ?usize,
) ?ImageRange {
    if (phentsize < @sizeOf(std.elf.ElfN.Phdr) or phnum == 0) return null;
    const table_bytes = std.math.mul(usize, phnum, phentsize) catch return null;
    const phdr_end = std.math.add(usize, phdr_addr, table_bytes) catch return null;

    var pt_phdr_vaddr: ?std.elf.ElfN.Addr = null;
    var base_vaddr: ?std.elf.ElfN.Addr = null;
    var phdr_in_unrelocated_load = false;
    for (0..phnum) |i| {
        const entry_off = i * phentsize;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, phdr_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type == .PHDR and pt_phdr_vaddr == null) {
            pt_phdr_vaddr = phdr.vaddr;
        } else if (phdr.type == .LOAD) {
            if (phdr.offset == 0 and base_vaddr == null) {
                base_vaddr = phdr.vaddr;
            }
            if (!phdr_in_unrelocated_load) {
                if (std.math.cast(usize, phdr.vaddr)) |seg_start| {
                    if (std.math.cast(usize, phdr.memsz)) |seg_memsz| {
                        if (phdr_addr >= seg_start and phdr_end - seg_start <= seg_memsz) {
                            phdr_in_unrelocated_load = true;
                        }
                    }
                }
            }
        }
    }
    const load_vaddr = base_vaddr orelse return null;
    const base = known_base orelse blk: {
        const load_bias: usize = if (pt_phdr_vaddr) |vaddr| bias: {
            const pt_vaddr = std.math.cast(usize, vaddr) orelse return null;
            if (phdr_addr < pt_vaddr) return null;
            break :bias phdr_addr - pt_vaddr;
        } else if (phdr_in_unrelocated_load) 0 else return null;
        const load_vaddr_usize = std.math.cast(usize, load_vaddr) orelse return null;
        break :blk std.math.add(usize, load_bias, load_vaddr_usize) catch return null;
    };
    if (base == 0) return null;

    var max_exec_end: usize = 0;
    for (0..phnum) |i| {
        const entry_off = i * phentsize;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, phdr_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type != .LOAD or !phdr.flags.X) continue;
        if (phdr.vaddr < load_vaddr) continue;
        const rel_start = std.math.cast(usize, phdr.vaddr - load_vaddr) orelse return null;
        const memsz = std.math.cast(usize, phdr.memsz) orelse return null;
        const seg_end = std.math.add(usize, rel_start, memsz) catch return null;
        if (seg_end > max_exec_end) max_exec_end = seg_end;
    }
    if (max_exec_end == 0) return null;
    return .{ .base = base, .extent = max_exec_end };
}

/// Async-signal-safe load address and executable extent of the main executable
/// image, so crash PCs inside fx can be saved as ASLR-independent offsets
/// (`pc - base`) and PCs in external libraries return null.
fn imageRange() ?ImageRange {
    if (comptime builtin.output_mode != .Exe) return null;
    const extent = cached_image_extent.load(.acquire);
    if (extent == 0) return null;
    const base = cached_image_base.load(.monotonic);
    if (base == 0) return null;
    return .{ .base = base, .extent = extent };
}

/// Offset of `pc` from `range.base`, or null when `pc` or `range` is missing or
/// `pc` falls outside `[range.base, range.base + range.extent)`.
fn pcOffsetFromBase(pc: ?usize, range: ?ImageRange) ?usize {
    const addr = pc orelse return null;
    const image = range orelse return null;
    if (addr < image.base) return null;
    const offset = addr - image.base;
    if (offset >= image.extent) return null;
    return offset;
}

/// The root panic handler. The first panic saves its record, and every panic
/// then goes to `std.debug.defaultPanic`, which prints the message and aborts.
/// A panic that comes during the save, from any thread or from this handler,
/// skips the save, and so does one after `noteReportSaved`.
/// Saves a crash record unless this process has already saved or noted a crash.
/// Panics and segfaults both save through here, so one gate covers both.
fn saveOnce(error_name: []const u8, msg: []const u8) void {
    saveOnceWithPcOffset(error_name, msg, null);
}

fn saveOnceWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    if (claimSave()) saveRecordWithPcOffset(error_name, msg, pc_offset);
}

pub fn handle(msg: []const u8, first_trace_addr: ?usize) noreturn {
    const pc = first_trace_addr orelse @returnAddress();
    saveOnceWithPcOffset("panic", msg, pcOffsetFromBase(pc, imageRange()));
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// Panic handler for release builds: keeps every safety check, one static
/// message per check kind, crash-record saving, and the failing check's return
/// address (for `pc_offset`), while dropping runtime arguments (`index`/`len`,
/// union tag names, error names) that bloat every safety-check call site.
pub fn SimplePanic(comptime panicFn: fn ([]const u8, ?usize) noreturn) type {
    return struct {
        pub const call = panicFn;
        pub fn sentinelMismatch(expected: anytype, found: @TypeOf(expected)) noreturn {
            @branchHint(.cold);
            _ = found;
            call("sentinel mismatch", @returnAddress());
        }
        pub fn unwrapError(err: anyerror) noreturn {
            @branchHint(.cold);
            _ = &err;
            call("attempt to unwrap error", @returnAddress());
        }
        pub fn outOfBounds(index: usize, len: usize) noreturn {
            @branchHint(.cold);
            _ = index;
            _ = len;
            call("index out of bounds", @returnAddress());
        }
        pub fn startGreaterThanEnd(start: usize, end: usize) noreturn {
            @branchHint(.cold);
            _ = start;
            _ = end;
            call("start index is larger than end index", @returnAddress());
        }
        pub fn inactiveUnionField(active: anytype, accessed: @TypeOf(active)) noreturn {
            @branchHint(.cold);
            _ = accessed;
            call("access of inactive union field", @returnAddress());
        }
        pub fn sliceCastLenRemainder(src_len: usize) noreturn {
            @branchHint(.cold);
            _ = src_len;
            call("slice length does not divide exactly into destination elements", @returnAddress());
        }
        pub fn reachedUnreachable() noreturn {
            @branchHint(.cold);
            call("reached unreachable code", @returnAddress());
        }
        pub fn unwrapNull() noreturn {
            @branchHint(.cold);
            call("attempt to use null value", @returnAddress());
        }
        pub fn castToNull() noreturn {
            @branchHint(.cold);
            call("cast causes pointer to be null", @returnAddress());
        }
        pub fn incorrectAlignment() noreturn {
            @branchHint(.cold);
            call("incorrect alignment", @returnAddress());
        }
        pub fn invalidErrorCode() noreturn {
            @branchHint(.cold);
            call("invalid error code", @returnAddress());
        }
        pub fn unexpectedErrorCode(err: anyerror) noreturn {
            @branchHint(.cold);
            _ = &err;
            call("unexpected error code", @returnAddress());
        }
        pub fn integerOutOfBounds() noreturn {
            @branchHint(.cold);
            call("integer does not fit in destination type", @returnAddress());
        }
        pub fn integerOverflow() noreturn {
            @branchHint(.cold);
            call("integer overflow", @returnAddress());
        }
        pub fn shlOverflow() noreturn {
            @branchHint(.cold);
            call("left shift overflowed bits", @returnAddress());
        }
        pub fn shrOverflow() noreturn {
            @branchHint(.cold);
            call("right shift overflowed bits", @returnAddress());
        }
        pub fn divideByZero() noreturn {
            @branchHint(.cold);
            call("division by zero", @returnAddress());
        }
        pub fn exactDivisionRemainder() noreturn {
            @branchHint(.cold);
            call("exact division produced remainder", @returnAddress());
        }
        pub fn integerPartOutOfBounds() noreturn {
            @branchHint(.cold);
            call("integer part of floating point value out of bounds", @returnAddress());
        }
        pub fn corruptSwitch() noreturn {
            @branchHint(.cold);
            call("switch on corrupt value", @returnAddress());
        }
        pub fn shiftRhsTooBig() noreturn {
            @branchHint(.cold);
            call("shift amount is greater than the type size", @returnAddress());
        }
        pub fn invalidEnumValue() noreturn {
            @branchHint(.cold);
            call("invalid enum value", @returnAddress());
        }
        pub fn forLenMismatch() noreturn {
            @branchHint(.cold);
            call("for loop over objects with non-equal lengths", @returnAddress());
        }
        pub fn copyLenMismatch() noreturn {
            @branchHint(.cold);
            call("source and destination arguments have non-equal lengths", @returnAddress());
        }
        pub fn memcpyAlias() noreturn {
            @branchHint(.cold);
            call("@memcpy arguments alias", @returnAddress());
        }
        pub fn noreturnReturned() noreturn {
            @branchHint(.cold);
            call("'noreturn' function returned", @returnAddress());
        }
        pub fn loadUninstantiableType() noreturn {
            @branchHint(.cold);
            call("attempt to load uninstantiable type", @returnAddress());
        }
    };
}

/// Zig's segfault handler calls this through `root.debug.handleSegfault`, which
/// `main.zig` sets to this function. It shares `handling` with `handle`, so the
/// first crash of either kind saves its record, and a later one skips the save.
/// Then it calls Zig's default handler, which prints the signal's name and its
/// address, then a stack trace only in builds with debug info, and aborts.
pub fn handleSegfault(addr: ?usize, name: []const u8, opt_ctx: ?std.debug.CpuContextPtr) noreturn {
    const pc = contextPc(opt_ctx);
    saveOnceWithPcOffset("signal", segfaultMessageForPc(&segfault_msg_buf, addr, name, pc), pcOffsetFromBase(pc, imageRange()));
    std.debug.defaultHandleSegfault(addr, name, opt_ctx);
}

/// The message of a segfault record: the words Zig's default handler prints, then
/// the program counter when the handler has the CPU context. The counter is an
/// offset from `handleSegfault`, so an unstripped build of the same commit maps
/// it to a line. Formats into `buf`, so the handler does not allocate.
fn segfaultMessage(buf: []u8, addr: ?usize, name: []const u8, opt_ctx: ?std.debug.CpuContextPtr) []const u8 {
    return segfaultMessageForPc(buf, addr, name, contextPc(opt_ctx));
}

fn segfaultMessageForPc(buf: []u8, addr: ?usize, name: []const u8, pc: ?usize) []const u8 {
    return formatSegfault(buf, addr, name, pc) catch name;
}

/// Zig's `CpuContextPtr` is `noreturn` where it has no CPU context, so the
/// program counter is read only where that type exists.
const has_cpu_context = std.debug.CpuContextPtr != noreturn;

fn contextPc(opt_ctx: ?std.debug.CpuContextPtr) ?usize {
    if (comptime !has_cpu_context) return null;
    const ctx = opt_ctx orelse return null;
    return ctx.getPc();
}

/// Formats a segfault message into `buf`. `addr` and `pc` may each be null.
fn formatSegfault(buf: []u8, addr: ?usize, name: []const u8, pc: ?usize) ![]const u8 {
    // A signal that `kill` sent has no fault address. Zig reads `si_addr` for
    // every `si_code` and does not pass `si_code`, so for such a signal the
    // address printed here is not a fault address: the sender's pid and uid on
    // Linux, and zero on macOS.
    const base = @intFromPtr(&handleSegfault);
    if (pc) |p| {
        const forward = p >= base;
        const distance = if (forward) p - base else base - p;
        const sign: []const u8 = if (forward) "+" else "-";
        if (addr) |a| return std.mem.print(buf, "{s} at address 0x{x} (pc 0x{x}, handleSegfault{s}0x{x})", .{ name, a, p, sign, distance });
        return std.mem.print(buf, "{s} (no address available, pc 0x{x}, handleSegfault{s}0x{x})", .{ name, p, sign, distance });
    }
    if (addr) |a| return std.mem.print(buf, "{s} at address 0x{x}", .{ name, a });
    return std.mem.print(buf, "{s} (no address available)", .{name});
}

/// Holds a segfault message. Its longest name is "General protection exception".
const segfault_msg_bytes = 128;
var segfault_msg_buf: [segfault_msg_bytes]u8 = undefined;

/// Writes the record to the temporary file, then renames it over the crash file.
/// Creates the fx folder and the diagnostics folder when they are missing. Every
/// error is ignored, because the panic or segfault must still reach Zig's default
/// handler, except that a failed save, a folder it refuses, and the saved path are
/// written to stderr.
fn saveRecord(error_name: []const u8, msg: []const u8) void {
    saveRecordWithPcOffset(error_name, msg, null);
}

fn saveRecordWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    if (path_len == 0) return;
    // Creates the fx folder, then the diagnostics folder, both private to the user,
    // when they are missing. The results are not checked: "already exists" is
    // expected, and any other failure shows up in the open below. Each folder is
    // then opened without following a link, and the rest of the save goes through
    // those descriptors, so a link in the way is refused, never written through.
    _ = std.c.mkdir(&fx_dir_buf, 0o700);
    const fx_fd = std.c.open(&fx_dir_buf, folder_open_flags);
    if (fx_fd < 0) return noteRefused(std.mem.sliceTo(&fx_dir_buf, 0));
    defer _ = std.c.close(fx_fd);
    _ = std.c.mkdirat(fx_fd, profile_paths.diagnostics_dir_name, 0o700);
    const dir_fd = std.c.openat(fx_fd, profile_paths.diagnostics_dir_name, folder_open_flags);
    if (dir_fd < 0) return noteRefused(std.mem.sliceTo(&dir_buf, 0));
    defer _ = std.c.close(dir_fd);
    const record = formatRecordWithPcOffset(
        &record_buf,
        build_options.app_version,
        build_options.git_commit,
        io_mod.milliTimestamp(),
        error_name,
        msg,
        pc_offset,
    );
    if (record.len == 0) return noteNotSaved();
    // The record goes to the temporary file first. The rename replaces the crash
    // file in one step, and only after every byte is written, so a failed write
    // leaves the last saved record in place. Any file already at the temporary path
    // is removed first, so a planted FIFO or an old file of any mode is never reused.
    // The unlink result is not checked: when nothing is there, it fails, as expected.
    // The open must then create a new file, private to the user. A symbolic link, or
    // anything else still in the way, makes the open fail, and the save is skipped
    // without blocking.
    const tmp_name: [*:0]const u8 = tmp_path_buf[tmp_name_offset..].ptr;
    _ = std.c.unlinkat(dir_fd, tmp_name, 0);
    const fd = std.c.openat(dir_fd, tmp_name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c_uint, 0o600));
    if (fd < 0) return noteNotSaved();
    const written = writeAll(fd, record);
    // The record reaches the disk before the rename makes it the crash file. The
    // result is ignored, as with the other calls here. A failed sync still renames,
    // so the newest record replaces the old one, but it may not survive a power loss.
    if (written) _ = std.c.fsync(fd);
    _ = std.c.close(fd);
    if (!written or std.c.renameat(dir_fd, tmp_name, dir_fd, profile_paths.last_crash_report_file_name) != 0) {
        _ = std.c.unlinkat(dir_fd, tmp_name, 0);
        return noteNotSaved();
    }
    writeNotice("fx: crash report saved to ", std.mem.sliceTo(&path_buf, 0), "\n");
}

/// The flags that open a folder without following a link at its end.
const folder_open_flags: std.c.O = .{ .DIRECTORY = true, .NOFOLLOW = true };

fn noteRefused(path: []const u8) void {
    writeNotice("fx: crash report not saved: ", path, " could not be opened as a folder.\n");
}

/// Says on stderr that a save failed after its folders were opened: the temporary
/// file could not be opened, written, or renamed, or the record did not format. A
/// save skipped on purpose never reaches here. A constant, so it needs no buffer.
fn noteNotSaved() void {
    _ = writeAll(2, "fx: crash report not saved\n");
}

/// The longest notice: a prefix, a path up to `path_max_bytes`, and a suffix.
const notice_bytes = path_max_bytes + 96;
/// Holds one notice. A static buffer, so the handler needs no stack space for it.
var notice_buf: [notice_bytes]u8 = undefined;

/// Joins a notice into `buf`. Null when it does not fit, so a path is never cut short.
fn noticeText(buf: []u8, prefix: []const u8, path: []const u8, suffix: []const u8) ?[]const u8 {
    const len = prefix.len + path.len + suffix.len;
    if (len > buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..path.len], path);
    @memcpy(buf[prefix.len + path.len ..][0..suffix.len], suffix);
    return buf[0..len];
}

/// Writes one notice to stderr. It allocates nothing, and a failed write is
/// ignored: the panic that follows still prints and aborts.
fn writeNotice(prefix: []const u8, path: []const u8, suffix: []const u8) void {
    const line = noticeText(&notice_buf, prefix, path, suffix) orelse return;
    _ = writeAll(2, line);
}

/// Writes all of `bytes` to `fd`. Returns false when a write fails.
fn writeAll(fd: c_int, bytes: []const u8) bool {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (n <= 0) return false;
        written += @intCast(n);
    }
    return true;
}

/// Writes the record's two lines into `buf` and returns them. The first line is
/// the `fx_trace` header that `trace_report.zig` writes, and the second is a
/// `fatal_error` record whose error is `error_name`. Returns an empty slice when
/// `buf` is too small, so a partial record is never saved.
pub fn formatRecord(buf: []u8, fx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8) []const u8 {
    return formatRecordWithPcOffset(buf, fx_version, git_commit, now_ms, error_name, msg, null);
}

/// Like `formatRecord`, and also writes `"pc_offset":"0x..."` on the
/// `fatal_error` line when `pc_offset` is known.
pub fn formatRecordWithPcOffset(buf: []u8, fx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8, pc_offset: ?usize) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writeLines(&writer, fx_version, git_commit, now_ms, error_name, msg, pc_offset) catch return buf[0..0];
    return writer.buffered();
}

fn writeLines(w: *std.Io.Writer, fx_version: []const u8, git_commit: []const u8, now_ms: i64, error_name: []const u8, msg: []const u8, pc_offset: ?usize) !void {
    // Like `trace_report.zig`, leave out a time that is unknown or outside the
    // years 1970 to 9999.
    var utc_buf: [40]u8 = undefined;
    const utc: ?[]const u8 = if (now_ms > 0 and now_ms <= local_time.max_timestamp_ms)
        try local_time.formatUtc(&utc_buf, now_ms)
    else
        null;

    try w.writeAll("{\"type\":\"fx_trace\",\"format_version\":");
    try w.print("{d}", .{trace_report.format_version});
    try w.writeAll(",\"fx_version\":");
    try writeJsonStr(fx_version, w);
    try w.writeAll(",\"git_commit\":");
    try writeJsonStr(git_commit, w);
    try w.writeAll(",\"update_channel\":");
    try writeJsonStr(build_options.update_channel, w);
    if (utc) |text| try writeTime(w, "written_at", text, now_ms);
    try w.writeAll(",\"notice\":");
    try writeJsonStr(trace_report.notice_text, w);
    try w.writeAll("}\n");

    try w.writeAll("{\"type\":\"fatal_error\",\"error\":");
    try writeJsonStr(error_name, w);
    try w.writeAll(",\"message\":");
    var masked_buf: [masked_buf_bytes]u8 = undefined;
    try writeJsonStr(keptMessage(text_utils.maskSecretsCutShortInto(masked_buf_bytes, &masked_buf, msg)), w);
    if (pc_offset) |offset| try w.print(",\"pc_offset\":\"0x{x}\"", .{offset});
    if (utc) |text| try writeTime(w, "at", text, now_ms);
    try w.writeAll("}\n");
}

/// Writes the `"<name>":<utc>,"<name>_ms":<now_ms>` pair that the record uses for
/// each time. `utc` is the UTC text of `now_ms`.
fn writeTime(w: *std.Io.Writer, name: []const u8, utc: []const u8, now_ms: i64) !void {
    try w.print(",\"{s}\":", .{name});
    try writeJsonStr(utc, w);
    try w.print(",\"{s}_ms\":{d}", .{ name, now_ms });
}

/// The masked message cut to `max_message_bytes` at a UTF-8 boundary, which
/// `text_utils.utf8PrefixByBytes` does without allocating. When the kept bytes
/// are not valid UTF-8, the record holds a fixed note instead.
fn keptMessage(masked: []const u8) []const u8 {
    const kept = text_utils.utf8PrefixByBytes(masked, max_message_bytes);
    if (!std.unicode.utf8ValidateSlice(kept)) return not_utf8_note;
    return kept;
}

fn parseRecordLine(arena: std.mem.Allocator, line: []const u8) !std.json.ObjectMap {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    try std.testing.expect(value == .object);
    return value.object;
}

test "crash panic record is two JSON lines the reader takes" {
    var buf: [record_buf_bytes]u8 = undefined;
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "boom");
    try std.testing.expect(record.len > 0);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, record, "\n"), '\n');
    const header = try parseRecordLine(a, lines.next().?);
    try std.testing.expectEqualStrings("fx_trace", header.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 1), header.get("format_version").?.integer);
    try std.testing.expectEqualStrings("0.0.17", header.get("fx_version").?.string);
    try std.testing.expectEqualStrings("abc1234", header.get("git_commit").?.string);
    try std.testing.expectEqualStrings(build_options.update_channel, header.get("update_channel").?.string);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", header.get("written_at").?.string);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123), header.get("written_at_ms").?.integer);
    try std.testing.expectEqualStrings(trace_report.notice_text, header.get("notice").?.string);

    const fatal = try parseRecordLine(a, lines.next().?);
    try std.testing.expectEqualStrings("fatal_error", fatal.get("type").?.string);
    try std.testing.expectEqualStrings("panic", fatal.get("error").?.string);
    try std.testing.expectEqualStrings("boom", fatal.get("message").?.string);
    try std.testing.expectEqualStrings("2023-11-14T22:13:20.123Z", fatal.get("at").?.string);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123), fatal.get("at_ms").?.integer);
    try std.testing.expect(lines.next() == null);
}

test "crash panic record escapes a long message and cuts it to fit" {
    var message: [5000]u8 = @splat('x');
    const head = "say \"hi\"\nline";
    @memcpy(message[0..head.len], head);
    var buf: [4096]u8 = undefined;
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &message);
    try std.testing.expect(record.len > 0);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, record, "\n"), '\n');
    _ = try parseRecordLine(arena.allocator(), lines.next().?);
    const fatal = try parseRecordLine(arena.allocator(), lines.next().?);
    const kept = fatal.get("message").?.string;
    try std.testing.expectEqual(@as(usize, max_message_bytes), kept.len);
    try std.testing.expect(std.mem.startsWith(u8, kept, head));
}

test "crash panic record fits a message made of control bytes" {
    // Each control byte escapes to six bytes, so the kept text grows to 3072.
    const controls: [max_message_bytes + 88]u8 = @splat(0x01);
    var buf: [4096]u8 = undefined;
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &controls);
    try std.testing.expect(record.len > 0);
    try std.testing.expect(record.len <= buf.len);
}

/// The message of the `fatal_error` line in `record`.
fn fatalMessage(arena: std.mem.Allocator, record: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, record, "\n"), '\n');
    _ = lines.next();
    const fatal = try parseRecordLine(arena, lines.next().?);
    return fatal.get("message").?.string;
}

test "crash panic cut at 512 bytes drops a character that the cut splits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The two bytes of the character sit at 511 and 512, so the cut at 512 splits it.
    var msg: [514]u8 = @splat('x');
    msg[511] = 0xc3;
    msg[512] = 0xa9;
    msg[513] = 't';
    var buf: [record_buf_bytes]u8 = undefined;
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &msg);
    try std.testing.expectEqualSlices(u8, msg[0..511], try fatalMessage(arena.allocator(), record));
}

test "crash panic keeps a message of exactly 512 bytes, and a character that ends at the cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [record_buf_bytes]u8 = undefined;

    const ascii: [512]u8 = @splat('x');
    const kept_ascii = try fatalMessage(arena.allocator(), formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &ascii));
    try std.testing.expectEqualSlices(u8, &ascii, kept_ascii);

    // The two bytes of the character end at 512, so the whole character is kept.
    var ending: [512]u8 = @splat('x');
    ending[510] = 0xc3;
    ending[511] = 0xa9;
    const kept_ending = try fatalMessage(arena.allocator(), formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &ending));
    try std.testing.expectEqualSlices(u8, &ending, kept_ending);
}

test "crash panic keeps a note instead of a message that is not UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [record_buf_bytes]u8 = undefined;
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "bad \xff byte");
    try std.testing.expectEqualStrings(not_utf8_note, try fatalMessage(arena.allocator(), record));
}

test "crash panic writes the record when only the fx folder exists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    saveRecord("panic", "no folder yet");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "no folder yet") != null);
}

test "crash panic renames the temporary file over the crash file and leaves none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    saveRecord("panic", "renamed into place");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "renamed into place") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(std.testing.io, std.mem.sliceTo(&tmp_path_buf, 0), .{}));
}

test "crash panic keeps the last record when the temporary file cannot be written" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/diagnostics/last-crash.jsonl", .data = "last saved record\n" });
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    // A folder at the temporary file's path makes the open of that path fail.
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.mem.sliceTo(&tmp_path_buf, 0));
    saveRecord("panic", "not saved");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("last saved record\n", bytes);
}

/// Formats a signal record for `name` at `addr`, or with no address when `addr` is
/// null, and returns its `fatal_error` line. The record's buffers come from `arena`,
/// so the returned object stays valid while the arena lives.
fn signalFatal(arena: std.mem.Allocator, addr: ?usize, name: []const u8) !std.json.ObjectMap {
    const msg_buf = try arena.alloc(u8, segfault_msg_bytes);
    const buf = try arena.alloc(u8, record_buf_bytes);
    const record = formatRecord(buf, "0.0.17", "abc1234", 1_700_000_000_123, "signal", segfaultMessage(msg_buf, addr, name, null));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, record, "\n"), '\n');
    _ = try parseRecordLine(arena, lines.next().?);
    return parseRecordLine(arena, lines.next().?);
}

test "crash panic record for a signal has error signal and the address in its message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fatal = try signalFatal(arena.allocator(), 0x1234, "Segmentation fault");
    try std.testing.expectEqualStrings("signal", fatal.get("error").?.string);
    try std.testing.expectEqualStrings("Segmentation fault at address 0x1234", fatal.get("message").?.string);
}

test "crash panic record for a signal without an address says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fatal = try signalFatal(arena.allocator(), null, "General protection exception");
    try std.testing.expectEqualStrings("signal", fatal.get("error").?.string);
    try std.testing.expectEqualStrings("General protection exception (no address available)", fatal.get("message").?.string);
}

test "crash panic segfault message names the program counter when the handler has the CPU context" {
    if (comptime !has_cpu_context) return error.SkipZigTest;
    const Context = @typeInfo(std.debug.CpuContextPtr).pointer.child;
    const ctx: Context = std.mem.zeroes(Context);
    var buf: [segfault_msg_bytes]u8 = undefined;
    const message = segfaultMessage(&buf, 0x1234, "Segmentation fault", &ctx);
    var expected_buf: [segfault_msg_bytes]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "Segmentation fault at address 0x1234 (pc 0x0, handleSegfault-0x{x})",
        .{@intFromPtr(&handleSegfault)},
    );
    try std.testing.expectEqualStrings(expected, message);
}

test "crash panic segfault message without a CPU context has no program counter" {
    var buf: [segfault_msg_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Segmentation fault at address 0x1234",
        segfaultMessage(&buf, 0x1234, "Segmentation fault", null),
    );
}

test "crash panic segfault message gives the program counter as a signed offset from handleSegfault" {
    var buf: [segfault_msg_bytes]u8 = undefined;
    const base = @intFromPtr(&handleSegfault);
    const after = try formatSegfault(&buf, null, "Segmentation fault", base + 0x40);
    try std.testing.expect(std.mem.endsWith(u8, after, "handleSegfault+0x40)"));
    const before = try formatSegfault(&buf, null, "Segmentation fault", base - 0x20);
    try std.testing.expect(std.mem.endsWith(u8, before, "handleSegfault-0x20)"));
}

test "crash panic segfault message fits the longest name and two full addresses" {
    var buf: [segfault_msg_bytes]u8 = undefined;
    const message = try formatSegfault(&buf, std.math.maxInt(usize), "General protection exception", std.math.maxInt(usize));
    try std.testing.expect(std.mem.startsWith(u8, message, "General protection exception at address 0xffffffffffffffff"));
    try std.testing.expect(std.mem.find(u8, message, "(pc 0xffffffffffffffff, handleSegfault+0x") != null);
}

test "crash panic saves the record when a FIFO sits at the temporary path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    // A FIFO with no reader. Opening it for writing would block the handler forever.
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(&tmp_path_buf, 0o600));
    saveRecord("panic", "saved past a fifo");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "saved past a fifo") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(std.testing.io, std.mem.sliceTo(&tmp_path_buf, 0), .{}));
}

test "crash panic saves a private file over a leftover file of another mode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    // A file that fx did not create, at the temporary path.
    const leftover = try std.testing.allocator.print(".fx/diagnostics/last-crash.jsonl.{d}.tmp", .{std.c.getpid()});
    defer std.testing.allocator.free(leftover);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = leftover, .data = "stale\n" });
    // chmod ignores the umask, so the leftover file is 0644 even under a strict umask.
    if (std.c.chmod(&tmp_path_buf, 0o644) != 0) return error.TestChmodFailed;
    const before = try std.Io.Dir.cwd().statFile(std.testing.io, std.mem.sliceTo(&tmp_path_buf, 0), .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), before.permissions.toMode() & 0o777);

    saveRecord("panic", "saved over a leftover file");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "saved over a leftover file") != null);
    const saved = try std.Io.Dir.cwd().statFile(std.testing.io, path_buf[0..path_len], .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), saved.permissions.toMode() & 0o777);
}

test "crash panic creates the fx folder and the diagnostics folder when both are missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    saveRecord("panic", "no fx folder at all");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "no fx folder at all") != null);
    for ([_][]const u8{ std.mem.sliceTo(&fx_dir_buf, 0), std.mem.sliceTo(&dir_buf, 0) }) |folder| {
        const st = try std.Io.Dir.cwd().statFile(std.testing.io, folder, .{});
        try std.testing.expect(st.kind == .directory);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), st.permissions.toMode() & 0o777);
    }
}

test "crash panic prepare sets no path when the crash file path is too long" {
    defer path_len = 0;
    const long_home: [path_max_bytes]u8 = @splat('h');
    prepare(&long_home);
    try std.testing.expectEqual(@as(usize, 0), path_len);

    prepare("/tmp/fake-home");
    try std.testing.expectEqualStrings(
        "/tmp/fake-home/.fx/diagnostics/last-crash.jsonl",
        path_buf[0..path_len],
    );
    const expected_tmp = try std.testing.allocator.print("/tmp/fake-home/.fx/diagnostics/last-crash.jsonl.{d}.tmp", .{std.c.getpid()});
    defer std.testing.allocator.free(expected_tmp);
    try std.testing.expectEqualStrings(expected_tmp, std.mem.sliceTo(&tmp_path_buf, 0));
}

test "crash panic writes the record to the prepared file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    saveRecord("panic", "boom from the file test");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    _ = try parseRecordLine(arena.allocator(), lines.next().?);
    const fatal = try parseRecordLine(arena.allocator(), lines.next().?);
    try std.testing.expectEqualStrings("boom from the file test", fatal.get("message").?.string);
}

test "crash panic keeps a full report on disk once it is noted as saved" {
    defer handling.store(false, .seq_cst);
    handling.store(false, .seq_cst);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/diagnostics/last-crash.jsonl", .data = "full report\n" });
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    noteReportSaved();
    saveOnce("panic", "short panic record");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("full report\n", bytes);
}

test "crash panic does not write through a link at the diagnostics folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    try tmp.dir.createDirPath(std.testing.io, "elsewhere");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    const elsewhere = try std.testing.allocator.print("{s}/elsewhere", .{home});
    defer std.testing.allocator.free(elsewhere);
    try tmp.dir.symLink(std.testing.io, elsewhere, ".fx/diagnostics", .{});
    defer path_len = 0;

    prepare(home);
    saveRecord("panic", "through the link");
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "elsewhere/last-crash.jsonl", .{ .follow_symlinks = false }),
    );
}

test "crash panic does not write through a link at the fx folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "elsewhere");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    const elsewhere = try std.testing.allocator.print("{s}/elsewhere", .{home});
    defer std.testing.allocator.free(elsewhere);
    try tmp.dir.symLink(std.testing.io, elsewhere, ".fx", .{});
    defer path_len = 0;

    prepare(home);
    saveRecord("panic", "through the link");
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "elsewhere/diagnostics", .{ .follow_symlinks = false }),
    );
}

/// Runs `run` with stderr written to a file in `tmp`, and returns what it wrote.
fn stderrWhile(tmp: *std.testing.TmpDir, name: []const u8, run: *const fn () void) ![]u8 {
    const out = try tmp.dir.createFile(std.testing.io, name, .{ .read = true });
    defer out.close(std.testing.io);
    const saved = std.c.dup(2);
    if (saved < 0) return error.StderrUnavailable;
    defer _ = std.c.close(saved);
    _ = std.c.dup2(out.handle, 2);
    run();
    _ = std.c.dup2(saved, 2);
    return tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(4096));
}

fn saveBlocked() void {
    saveRecord("panic", "blocked");
}

fn panicAfterFullReport() void {
    saveOnce("panic", "short panic record");
}

fn saveWithoutPath() void {
    path_len = 0;
    saveRecord("panic", "no path");
}

test "crash panic says on stderr when its save fails, and says nothing when a save is skipped" {
    defer handling.store(false, .seq_cst);
    handling.store(false, .seq_cst);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    defer path_len = 0;

    prepare(home);
    // A folder at the temporary file's path makes its open fail.
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.mem.sliceTo(&tmp_path_buf, 0));
    const failed = try stderrWhile(&tmp, "failed.txt", saveBlocked);
    defer std.testing.allocator.free(failed);
    try std.testing.expectEqualStrings("fx: crash report not saved\n", failed);

    noteReportSaved();
    const claimed = try stderrWhile(&tmp, "claimed.txt", panicAfterFullReport);
    defer std.testing.allocator.free(claimed);
    try std.testing.expectEqualStrings("", claimed);

    const no_path = try stderrWhile(&tmp, "no-path.txt", saveWithoutPath);
    defer std.testing.allocator.free(no_path);
    try std.testing.expectEqualStrings("", no_path);
}

test "crash panic notices name the saved report and a folder it refuses" {
    var buf: [notice_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "fx: crash report saved to /home/a/.fx/diagnostics/last-crash.jsonl\n",
        noticeText(&buf, "fx: crash report saved to ", "/home/a/.fx/diagnostics/last-crash.jsonl", "\n").?,
    );
    try std.testing.expectEqualStrings(
        "fx: crash report not saved: /home/a/.fx/diagnostics could not be opened as a folder.\n",
        noticeText(&buf, "fx: crash report not saved: ", "/home/a/.fx/diagnostics", " could not be opened as a folder.\n").?,
    );
    var small: [8]u8 = undefined;
    try std.testing.expect(noticeText(&small, "fx: crash report saved to ", "/x", "\n") == null);
}

test "crash panic record masks each secret shape in the written record" {
    var buf: [record_buf_bytes]u8 = undefined;
    const msg = "env AI_GATEWAY_API_KEY=abcdefghijklmnop; auth Bearer abcdefghijklmnopqrstuvwx; key sk-abcdefghijklmnopqrstuvwxyz123456; gh gho_abcdefghijklmnopqrstuvwxyz1234567890; url https://fxuser:fakepass123@example.com/p";
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", msg);
    for ([_][]const u8{ "abcdefghijklmnop", "abcdefghijklmnopqrstuvwx", "abcdefghijklmnopqrstuvwxyz123456", "abcdefghijklmnopqrstuvwxyz1234567890", "fakepass123" }) |secret| {
        try std.testing.expect(std.mem.find(u8, record, secret) == null);
    }
    try std.testing.expect(std.mem.find(u8, record, "[redacted]") != null);
}

test "crash panic record masks a key that a cut marker ends" {
    var buf: [record_buf_bytes]u8 = undefined;
    const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "label Running ghp_SplitValue123456... and \x1b(0sk-proj-abc\u{2026}");
    try std.testing.expect(std.mem.find(u8, record, "SplitValue") == null);
    try std.testing.expect(std.mem.find(u8, record, "sk-proj") == null);
    try std.testing.expect(std.mem.find(u8, record, "Running [redacted]...") != null);
}

test "crash panic record leaves no secret byte when a secret crosses the 512-byte cut" {
    var buf: [record_buf_bytes]u8 = undefined;
    const Shape = struct { token: []const u8, body: []const u8 };
    const shapes = [_]Shape{
        .{ .token = "sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
        .{ .token = "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .body = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" },
    };
    for (shapes) |shape| {
        var msg: [640]u8 = undefined;
        for (490..513) |offset| {
            @memset(&msg, 'a');
            msg[offset - 1] = ' ';
            @memcpy(msg[offset..][0..shape.token.len], shape.token);
            const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &msg);
            var window: usize = 0;
            while (window + 6 <= shape.body.len) : (window += 1) {
                if (std.mem.find(u8, record, shape.body[window..][0..6]) != null) {
                    std.debug.print("\nLEAK offset={d} token={s}\n", .{ offset, shape.token[0..4] });
                    return error.SecretLeaked;
                }
            }
        }
    }
}

test "crash panic record leaves no secret byte when a key that a cut marker ends crosses the 512-byte cut" {
    var buf: [record_buf_bytes]u8 = undefined;
    const body = "SplitValue123456";
    for ([_][]const u8{ "...", "\u{2026}" }) |marker| {
        var msg: [640]u8 = undefined;
        for (490..513) |offset| {
            @memset(&msg, 'a');
            msg[offset - 1] = ' ';
            const cut_key = "ghp_" ++ body;
            @memcpy(msg[offset..][0..cut_key.len], cut_key);
            @memcpy(msg[offset + cut_key.len ..][0..marker.len], marker);
            msg[offset + cut_key.len + marker.len] = ' ';
            const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &msg);
            var window: usize = 0;
            while (window + 6 <= body.len) : (window += 1) {
                if (std.mem.find(u8, record, body[window..][0..6]) != null) {
                    std.debug.print("\nLEAK offset={d} marker={s}\n", .{ offset, marker });
                    return error.SecretLeaked;
                }
            }
        }
    }
}

test "crash panic record leaves no secret byte when keys that cut markers end shorten the message before a split one" {
    var buf: [record_buf_bytes]u8 = undefined;
    const body = "SplitValue0123456789ABCDEFGHIJKL";
    const cut_key = "ghp_" ++ body ++ "... ";
    for (0..cut_key.len) |lead| {
        var msg: [2048]u8 = undefined;
        @memset(msg[0..lead], 'a');
        if (lead > 0) msg[lead - 1] = ' ';
        var end = lead;
        while (end + cut_key.len <= msg.len) : (end += cut_key.len) {
            @memcpy(msg[end..][0..cut_key.len], cut_key);
        }
        const record = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", msg[0..end]);
        try std.testing.expect(std.mem.find(u8, record, "[redacted]...") != null);
        var window: usize = 0;
        while (window + 6 <= body.len) : (window += 1) {
            if (std.mem.find(u8, record, body[window..][0..6]) != null) {
                std.debug.print("\nLEAK lead={d}\n", .{lead});
                return error.SecretLeaked;
            }
        }
    }
}

test "crash panic record keeps the not-UTF-8 note and escapes quotes, controls, and multibyte text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [record_buf_bytes]u8 = undefined;
    const bad = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "bad \xff byte");
    try std.testing.expectEqualStrings(not_utf8_note, try fatalMessage(arena.allocator(), bad));
    const text = "say \"hi\"\n\x01 caf\xc3\xa9 tab\there";
    const good = formatRecord(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", text);
    try std.testing.expectEqualStrings(text, try fatalMessage(arena.allocator(), good));
}

test "crash panic record writes pc_offset as lowercase hex when known and omits it when null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [record_buf_bytes]u8 = undefined;

    const with_pc = formatRecordWithPcOffset(&buf, "0.0.18", "abc1234", 1_700_000_000_123, "panic", "index out of bounds", 0x1a2b3c);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, with_pc, "\n"), '\n');
    _ = try parseRecordLine(a, lines.next().?);
    const fatal = try parseRecordLine(a, lines.next().?);
    try std.testing.expectEqualStrings("panic", fatal.get("error").?.string);
    try std.testing.expectEqualStrings("index out of bounds", fatal.get("message").?.string);
    try std.testing.expectEqualStrings("0x1a2b3c", fatal.get("pc_offset").?.string);

    const signal_with_pc = formatRecordWithPcOffset(&buf, "0.0.18", "abc1234", 1_700_000_000_123, "signal", "Segmentation fault at address 0x0", 0x4567);
    var sig_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, signal_with_pc, "\n"), '\n');
    _ = try parseRecordLine(a, sig_lines.next().?);
    const sig_fatal = try parseRecordLine(a, sig_lines.next().?);
    try std.testing.expectEqualStrings("0x4567", sig_fatal.get("pc_offset").?.string);

    const without_pc = formatRecordWithPcOffset(&buf, "0.0.18", "abc1234", 1_700_000_000_123, "panic", "boom", null);
    var no_pc_lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, without_pc, "\n"), '\n');
    _ = try parseRecordLine(a, no_pc_lines.next().?);
    const no_pc_fatal = try parseRecordLine(a, no_pc_lines.next().?);
    try std.testing.expect(no_pc_fatal.get("pc_offset") == null);
}

test "crash panic pcOffsetFromBase subtracts image base and rejects out-of-range addresses" {
    const sample: ImageRange = .{ .base = 0x1000_0000, .extent = 0x1000 };
    try std.testing.expectEqual(@as(?usize, 0x200), pcOffsetFromBase(0x1000_0200, sample));
    try std.testing.expectEqual(@as(?usize, 0), pcOffsetFromBase(0x1000_0000, sample));
    try std.testing.expectEqual(@as(?usize, 0xfff), pcOffsetFromBase(0x1000_0fff, sample));
    try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(0x1000_1000, sample));
    try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(0x1000_2000, sample));
    try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(0x0fff_ffff, sample));
    try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(0x1000_0000, .{ .base = 0x1000_0000, .extent = 0 }));
    try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(null, sample));
    try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(0x1000_0200, null));

    if (computeImageRange()) |range| {
        if (comptime builtin.target.ofmt == .elf) {
            try std.testing.expectEqual(std.process.getBaseAddress(), range.base);
        }
        try std.testing.expect(range.extent > 0);
        try std.testing.expect(range.extent < 512 * 1024 * 1024);

        const fn_offset = pcOffsetFromBase(@intFromPtr(&handle), range).?;
        try std.testing.expect(fn_offset > 0);
        try std.testing.expect(fn_offset < range.extent);
        try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(range.base + range.extent, range));
        try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(range.base + range.extent + 0x1000, range));

        defer path_len = 0;
        prepare("/tmp/fake-home");
        try std.testing.expectEqual(@as(?ImageRange, range), imageRange());
        try std.testing.expectEqual(@as(?usize, fn_offset), pcOffsetFromBase(@intFromPtr(&handle), imageRange()));
        try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(range.base + range.extent, imageRange()));
        try std.testing.expectEqual(@as(?usize, null), pcOffsetFromBase(range.base + 0x4000_0000, imageRange()));
    }
}

fn testPhdr(
    phdr_type: std.elf.PT,
    flags: std.elf.PF,
    offset: std.elf.ElfN.Off,
    vaddr: std.elf.ElfN.Addr,
    memsz: usize,
) std.elf.ElfN.Phdr {
    return .{
        .type = phdr_type,
        .flags = flags,
        .offset = offset,
        .vaddr = vaddr,
        .paddr = vaddr,
        .filesz = memsz,
        .memsz = memsz,
        .@"align" = 0x1000,
    };
}

test "crash panic computeElfImageRangeFromPhdrs computes base and extent for relocated and fixed images" {
    const Phdr = std.elf.ElfN.Phdr;
    const stride = @sizeOf(Phdr);
    const rx_flags: std.elf.PF = .{ .R = true, .X = true };
    const r_flags: std.elf.PF = .{ .R = true };
    const rw_flags: std.elf.PF = .{ .R = true, .W = true };

    // 1. Relocated PIE with PT_PHDR and multiple LOAD segments.
    const pie_phdrs = [_]Phdr{
        testPhdr(.PHDR, r_flags, 0x40, 0x40, 4 * stride),
        testPhdr(.LOAD, r_flags, 0, 0, 0x2000),
        testPhdr(.LOAD, rx_flags, 0x2000, 0x2000, 0x15000),
        testPhdr(.LOAD, rw_flags, 0x17000, 0x18000, 0x3000),
    };
    const pie_bias: usize = 0x5555_5555_0000;
    try std.testing.expectEqual(
        @as(?ImageRange, .{ .base = pie_bias, .extent = 0x17000 }),
        computeElfImageRangeFromPhdrs(@ptrCast(&pie_phdrs), pie_bias + 0x40, stride, pie_phdrs.len, null),
    );

    // 2. Relocated image where PT_LOAD precedes PT_PHDR and base vaddr is non-zero.
    const reordered_phdrs = [_]Phdr{
        testPhdr(.LOAD, r_flags, 0, 0x10000, 0x1000),
        testPhdr(.PHDR, r_flags, 0x40, 0x10040, 3 * stride),
        testPhdr(.LOAD, rx_flags, 0x1000, 0x11000, 0x4000),
    };
    const reordered_bias: usize = 0x7f00_0000_0000;
    try std.testing.expectEqual(
        @as(?ImageRange, .{ .base = reordered_bias + 0x10000, .extent = 0x5000 }),
        computeElfImageRangeFromPhdrs(@ptrCast(&reordered_phdrs), reordered_bias + 0x10040, stride, reordered_phdrs.len, null),
    );

    // 3. Fixed non-PIE image with PT_PHDR (load bias == 0).
    const fixed_with_phdr = [_]Phdr{
        testPhdr(.PHDR, r_flags, 0x40, 0x100_0040, 2 * stride),
        testPhdr(.LOAD, rx_flags, 0, 0x100_0000, 0x8000),
    };
    try std.testing.expectEqual(
        @as(?ImageRange, .{ .base = 0x100_0000, .extent = 0x8000 }),
        computeElfImageRangeFromPhdrs(@ptrCast(&fixed_with_phdr), 0x100_0040, stride, fixed_with_phdr.len, null),
    );

    // 4. Fixed non-PIE image without PT_PHDR, where AT_PHDR sits inside an un-relocated LOAD.
    const fixed_no_phdr = [_]Phdr{
        testPhdr(.LOAD, r_flags, 0, 0x40_0000, 0x1000),
        testPhdr(.LOAD, rx_flags, 0x1000, 0x40_1000, 0x6000),
    };
    try std.testing.expectEqual(
        @as(?ImageRange, .{ .base = 0x40_0000, .extent = 0x7000 }),
        computeElfImageRangeFromPhdrs(@ptrCast(&fixed_no_phdr), 0x40_0040, stride, fixed_no_phdr.len, null),
    );

    // 5. Relocated image without PT_PHDR: AT_PHDR falls outside un-relocated LOADs, so reject instead of miscomputing base.
    try std.testing.expectEqual(
        @as(?ImageRange, null),
        computeElfImageRangeFromPhdrs(@ptrCast(&fixed_no_phdr), 0x5555_5555_0040, stride, fixed_no_phdr.len, null),
    );
    const pie_no_phdr = [_]Phdr{
        testPhdr(.LOAD, rx_flags, 0, 0, 0x5000),
    };
    try std.testing.expectEqual(
        @as(?ImageRange, null),
        computeElfImageRangeFromPhdrs(@ptrCast(&pie_no_phdr), 0x5555_5555_0040, stride, pie_no_phdr.len, null),
    );

    // 6. Larger entry stride (phentsize > @sizeOf(Phdr)) and multiple executable LOAD segments.
    const padded_stride = stride + 8;
    var padded_buf: [3 * padded_stride]u8 = @splat(0);
    const padded_entries = [_]Phdr{
        testPhdr(.PHDR, r_flags, 0x40, 0x40, 3 * padded_stride),
        testPhdr(.LOAD, rx_flags, 0, 0, 0x4000),
        testPhdr(.LOAD, rx_flags, 0x5000, 0x5000, 0x2000),
    };
    for (padded_entries, 0..) |entry, i| {
        @memcpy(padded_buf[i * padded_stride ..][0..stride], std.mem.asBytes(&entry));
    }
    try std.testing.expectEqual(
        @as(?ImageRange, .{ .base = 0x2000_0000, .extent = 0x7000 }),
        computeElfImageRangeFromPhdrs(&padded_buf, 0x2000_0040, padded_stride, padded_entries.len, null),
    );

    // 7. Invalid or incomplete headers return null safely.
    try std.testing.expectEqual(@as(?ImageRange, null), computeElfImageRangeFromPhdrs(@ptrCast(&pie_phdrs), pie_bias + 0x40, stride - 1, pie_phdrs.len, null));
    try std.testing.expectEqual(@as(?ImageRange, null), computeElfImageRangeFromPhdrs(@ptrCast(&pie_phdrs), pie_bias + 0x40, stride, 0, null));
    try std.testing.expectEqual(@as(?ImageRange, null), computeElfImageRangeFromPhdrs(@ptrCast(&pie_phdrs), 0x10, stride, pie_phdrs.len, null));

    const no_offset_zero = [_]Phdr{
        testPhdr(.PHDR, r_flags, 0x40, 0x40, 2 * stride),
        testPhdr(.LOAD, rx_flags, 0x1000, 0x1000, 0x2000),
    };
    try std.testing.expectEqual(
        @as(?ImageRange, null),
        computeElfImageRangeFromPhdrs(@ptrCast(&no_offset_zero), pie_bias + 0x40, stride, no_offset_zero.len, null),
    );

    const no_exec_load = [_]Phdr{
        testPhdr(.PHDR, r_flags, 0x40, 0x40, 2 * stride),
        testPhdr(.LOAD, r_flags, 0, 0, 0x2000),
    };
    try std.testing.expectEqual(
        @as(?ImageRange, null),
        computeElfImageRangeFromPhdrs(@ptrCast(&no_exec_load), pie_bias + 0x40, stride, no_exec_load.len, null),
    );
}
