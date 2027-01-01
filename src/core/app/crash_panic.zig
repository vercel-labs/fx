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
const app_lifecycle = @import("app_lifecycle.zig");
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

extern const __ehdr_start: u8;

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
    const base = @intFromPtr(&__ehdr_start);
    const base_bytes: [*]const u8 = @ptrFromInt(base);
    const ehdr = std.mem.bytesToValue(std.elf.ElfN.Ehdr, base_bytes[0..@sizeOf(std.elf.ElfN.Ehdr)]);
    if (!std.mem.eql(u8, &ehdr.ident.magic, std.elf.MAGIC)) return null;
    if (ehdr.phentsize < @sizeOf(std.elf.ElfN.Phdr) or ehdr.phnum == 0 or ehdr.phoff == 0) return null;
    const phoff = std.math.cast(usize, ehdr.phoff) orelse return null;
    const phentsize: usize = ehdr.phentsize;
    const phnum: usize = ehdr.phnum;

    var base_vaddr: ?std.elf.ElfN.Addr = null;
    for (0..phnum) |i| {
        const entry_off = std.math.add(usize, phoff, std.math.mul(usize, i, phentsize) catch return null) catch return null;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, base_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
        if (phdr.type == .LOAD and phdr.offset == 0) {
            base_vaddr = phdr.vaddr;
            break;
        }
    }
    const load_vaddr = base_vaddr orelse return null;

    var max_exec_end: usize = 0;
    for (0..phnum) |i| {
        const entry_off = std.math.add(usize, phoff, std.math.mul(usize, i, phentsize) catch return null) catch return null;
        const phdr = std.mem.bytesToValue(std.elf.ElfN.Phdr, base_bytes[entry_off..][0..@sizeOf(std.elf.ElfN.Phdr)]);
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
fn saveOnceWithPcOffset(error_name: []const u8, msg: []const u8, pc_offset: ?usize) void {
    defer app_lifecycle.restoreTerminalForCrash();
    if (claimSave()) saveRecordWithPcOffset(error_name, msg, pc_offset);
}

pub fn handle(msg: []const u8, first_trace_addr: ?usize) noreturn {
    const pc = first_trace_addr orelse @returnAddress();
    saveOnceWithPcOffset("panic", msg, pcOffsetFromBase(pc, imageRange()));
    var masked_buf: [masked_buf_bytes]u8 = undefined;
    const masked = text_utils.maskSecretsCutShortInto(masked_buf_bytes, &masked_buf, msg);
    std.debug.defaultPanic(keptMessage(masked), first_trace_addr);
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
        realtimeMilliTimestamp(),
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

/// Current wall-clock time in milliseconds via `clock_gettime(CLOCK_REALTIME)`,
/// returning `0` on failure or non-POSIX targets so `writeLines` omits the time.
/// Async-signal-safe and avoids `io_mod.getIo()` / `fallbackIo()`.
fn realtimeMilliTimestamp() i64 {
    switch (comptime builtin.target.os.tag) {
        .windows, .wasi, .freestanding => return 0,
        else => {},
    }
    if (comptime std.c.timespec == void) return 0;
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    const sec_ms = std.math.mul(i64, @as(i64, ts.sec), 1_000) catch return 0;
    return std.math.add(i64, sec_ms, @divTrunc(@as(i64, ts.nsec), 1_000_000)) catch return 0;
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
    // Restore before writing stderr so leaving the alternate screen keeps the notice.
    app_lifecycle.restoreTerminalForCrash();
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
    // Restore before writing stderr so leaving the alternate screen keeps the notice.
    app_lifecycle.restoreTerminalForCrash();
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
/// `fatal_error` record whose error is `error_name`, with `"pc_offset":"0x..."`
/// when `pc_offset` is known. Returns an empty slice when `buf` is too small,
/// so a partial record is never saved.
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
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "boom", null);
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
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &message, null);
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
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &controls, null);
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
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &msg, null);
    try std.testing.expectEqualSlices(u8, msg[0..511], try fatalMessage(arena.allocator(), record));
}

test "crash panic keeps a message of exactly 512 bytes, and a character that ends at the cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [record_buf_bytes]u8 = undefined;

    const ascii: [512]u8 = @splat('x');
    const kept_ascii = try fatalMessage(arena.allocator(), formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &ascii, null));
    try std.testing.expectEqualSlices(u8, &ascii, kept_ascii);

    // The two bytes of the character end at 512, so the whole character is kept.
    var ending: [512]u8 = @splat('x');
    ending[510] = 0xc3;
    ending[511] = 0xa9;
    const kept_ending = try fatalMessage(arena.allocator(), formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &ending, null));
    try std.testing.expectEqualSlices(u8, &ending, kept_ending);
}

test "crash panic keeps a note instead of a message that is not UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [record_buf_bytes]u8 = undefined;
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "bad \xff byte", null);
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
    saveRecordWithPcOffset("panic", "no folder yet", null);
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
    saveRecordWithPcOffset("panic", "renamed into place", null);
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
    saveRecordWithPcOffset("panic", "not saved", null);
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
    const record = formatRecordWithPcOffset(buf, "0.0.17", "abc1234", 1_700_000_000_123, "signal", segfaultMessageForPc(msg_buf, addr, name, null), null);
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
    const message = segfaultMessageForPc(&buf, 0x1234, "Segmentation fault", contextPc(&ctx));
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
        segfaultMessageForPc(&buf, 0x1234, "Segmentation fault", null),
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
    saveRecordWithPcOffset("panic", "saved past a fifo", null);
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

    saveRecordWithPcOffset("panic", "saved over a leftover file", null);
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
    saveRecordWithPcOffset("panic", "no fx folder at all", null);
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
    saveRecordWithPcOffset("panic", "boom from the file test", null);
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
    saveOnceWithPcOffset("panic", "short panic record", null);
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
    saveRecordWithPcOffset("panic", "through the link", null);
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
    saveRecordWithPcOffset("panic", "through the link", null);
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
    saveRecordWithPcOffset("panic", "blocked", null);
}

fn panicAfterFullReport() void {
    saveOnceWithPcOffset("panic", "short panic record", null);
}

fn saveWithoutPath() void {
    path_len = 0;
    saveRecordWithPcOffset("panic", "no path", null);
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
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", msg, null);
    for ([_][]const u8{ "abcdefghijklmnop", "abcdefghijklmnopqrstuvwx", "abcdefghijklmnopqrstuvwxyz123456", "abcdefghijklmnopqrstuvwxyz1234567890", "fakepass123" }) |secret| {
        try std.testing.expect(std.mem.find(u8, record, secret) == null);
    }
    try std.testing.expect(std.mem.find(u8, record, "[redacted]") != null);
}

test "crash panic record masks a key that a cut marker ends" {
    var buf: [record_buf_bytes]u8 = undefined;
    const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "label Running ghp_SplitValue123456... and \x1b(0sk-proj-abc\u{2026}", null);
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
            const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &msg, null);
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
            const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", &msg, null);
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
        const record = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", msg[0..end], null);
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
    const bad = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", "bad \xff byte", null);
    try std.testing.expectEqualStrings(not_utf8_note, try fatalMessage(arena.allocator(), bad));
    const text = "say \"hi\"\n\x01 caf\xc3\xa9 tab\there";
    const good = formatRecordWithPcOffset(&buf, "0.0.17", "abc1234", 1_700_000_000_123, "panic", text, null);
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

test "single_url_rule: panic stderr masks URL in message" {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const tok_prefix = "tok_test_";
    const tok_suffix = "CP1";
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        _ = std.c.close(fds[0]);
        if (std.c.dup2(fds[1], std.posix.STDERR_FILENO) < 0) std.c._exit(2);
        _ = std.c.close(fds[1]);
        path_len = 0;
        var msg_buf: [64]u8 = undefined;
        const msg = std.mem.print(&msg_buf, "boom https://{s}{s}@example.com/y", .{ tok_prefix, tok_suffix }) catch std.c._exit(3);
        handle(msg, null);
    }
    _ = std.c.close(fds[1]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var chunk: [1024]u8 = undefined;
    while (true) {
        const n = std.c.read(fds[0], &chunk, chunk.len);
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            break;
        }
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (out.items.len < 65536) try out.appendSlice(std.testing.allocator, chunk[0..@min(count, 65536 - out.items.len)]);
    }
    _ = std.c.close(fds[0]);
    var status: c_int = 0;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited != -1 or std.posix.errno(waited) != .INTR) break;
    }
    try std.testing.expect(std.mem.find(u8, out.items, tok_prefix ++ tok_suffix) == null);
    try std.testing.expect(std.mem.find(u8, out.items, "[redacted]") != null);
}

test "crash_panic.handle restores terminal before crash notice when armed" {
    const test_pty = @import("../shared/test_pty.zig");
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    defer handling.store(false, .seq_cst);
    defer path_len = 0;
    defer app_lifecycle.CrashRestoreTest.reset();

    for ([_]bool{ false, true }) |use_simple_panic| {
        handling.store(false, .seq_cst);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
        defer std.testing.allocator.free(home);
        prepare(home);

        const setup = try app_lifecycle.CrashRestoreTest.openCookedAndRawPty();
        defer setup.pty.close();
        app_lifecycle.CrashRestoreTest.arm(setup.found, false, false);

        const pid = std.c.fork();
        if (pid < 0) return error.Unexpected;
        if (pid == 0) {
            _ = std.c.close(setup.pty.master);
            if (std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) < 0) std.c._exit(2);
            if (std.c.dup2(setup.pty.slave, std.posix.STDOUT_FILENO) < 0) std.c._exit(3);
            if (std.c.dup2(setup.pty.slave, std.posix.STDERR_FILENO) < 0) std.c._exit(4);
            _ = std.c.close(setup.pty.slave);
            if (use_simple_panic) {
                SimplePanic(handle).outOfBounds(1, 0);
            } else {
                handle("boom", null);
            }
        }

        const res = try app_lifecycle.CrashRestoreTest.drainUntilExit(std.testing.allocator, setup.pty.master, pid);
        defer std.testing.allocator.free(res.out);
        try std.testing.expect(std.c.W.IFSIGNALED(res.status));
        try std.testing.expectEqual(std.posix.SIG.ABRT, std.c.W.TERMSIG(res.status));

        const after = try io_mod.tcgetattr(setup.pty.slave);
        try std.testing.expect(after.lflag.ICANON);
        try std.testing.expect(after.lflag.ECHO);
        try std.testing.expect(after.lflag.ISIG);

        const seq = app_lifecycle.CrashRestoreTest.normal_sequence;
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.out, seq));
        const seq_pos = std.mem.find(u8, res.out, seq).?;
        const notice_pos = std.mem.find(u8, res.out, "fx: crash report saved to").?;
        try std.testing.expect(seq_pos < notice_pos);

        const report = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
        defer std.testing.allocator.free(report);
        try std.testing.expect(std.mem.find(u8, report, "\"error\":\"panic\"") != null);
    }
}

test "crash_panic.handle still restores terminal after noteReportSaved" {
    const test_pty = @import("../shared/test_pty.zig");
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    defer handling.store(false, .seq_cst);
    defer path_len = 0;
    defer app_lifecycle.CrashRestoreTest.reset();

    handling.store(false, .seq_cst);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, ".fx/diagnostics");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".fx/diagnostics/last-crash.jsonl", .data = "full report\n" });
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    prepare(home);
    noteReportSaved();

    const setup = try app_lifecycle.CrashRestoreTest.openCookedAndRawPty();
    defer setup.pty.close();
    app_lifecycle.CrashRestoreTest.arm(setup.found, false, false);

    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        _ = std.c.close(setup.pty.master);
        if (std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) < 0) std.c._exit(2);
        if (std.c.dup2(setup.pty.slave, std.posix.STDOUT_FILENO) < 0) std.c._exit(3);
        if (std.c.dup2(setup.pty.slave, std.posix.STDERR_FILENO) < 0) std.c._exit(4);
        _ = std.c.close(setup.pty.slave);
        handle("second panic", null);
    }

    const res = try app_lifecycle.CrashRestoreTest.drainUntilExit(std.testing.allocator, setup.pty.master, pid);
    defer std.testing.allocator.free(res.out);
    try std.testing.expect(std.c.W.IFSIGNALED(res.status));
    try std.testing.expectEqual(std.posix.SIG.ABRT, std.c.W.TERMSIG(res.status));

    const after = try io_mod.tcgetattr(setup.pty.slave);
    try std.testing.expect(after.lflag.ICANON);
    try std.testing.expect(after.lflag.ECHO);
    try std.testing.expect(after.lflag.ISIG);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.out, app_lifecycle.CrashRestoreTest.normal_sequence));

    const report = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(report);
    try std.testing.expectEqualStrings("full report\n", report);
}

test "crash_panic.handle emits no restore escapes when disarmed" {
    if (comptime builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    defer handling.store(false, .seq_cst);
    defer path_len = 0;
    defer app_lifecycle.CrashRestoreTest.reset();

    handling.store(false, .seq_cst);
    path_len = 0;
    app_lifecycle.CrashRestoreTest.reset();

    var out_pipe: [2]std.c.fd_t = undefined;
    var err_pipe: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&out_pipe));
    defer _ = std.c.close(out_pipe[0]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&err_pipe));
    defer _ = std.c.close(err_pipe[0]);

    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        _ = std.c.close(out_pipe[0]);
        _ = std.c.close(err_pipe[0]);
        if (std.c.dup2(out_pipe[1], std.posix.STDOUT_FILENO) < 0) std.c._exit(2);
        if (std.c.dup2(err_pipe[1], std.posix.STDERR_FILENO) < 0) std.c._exit(3);
        _ = std.c.close(out_pipe[1]);
        _ = std.c.close(err_pipe[1]);
        handle("cli panic", null);
    }
    _ = std.c.close(out_pipe[1]);
    _ = std.c.close(err_pipe[1]);

    var chunk: [1024]u8 = undefined;
    var stdout_bytes: usize = 0;
    while (true) {
        const n = std.c.read(err_pipe[0], &chunk, chunk.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
    }
    while (true) {
        const n = std.c.read(out_pipe[0], &chunk, chunk.len);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) break;
        stdout_bytes += @intCast(n);
    }
    var status: c_int = 0;
    while (true) {
        const waited = std.c.waitpid(pid, &status, 0);
        if (waited != -1 or std.posix.errno(waited) != .INTR) break;
    }
    const raw_status: u32 = @bitCast(status);
    try std.testing.expect(std.c.W.IFSIGNALED(raw_status));
    try std.testing.expectEqual(std.posix.SIG.ABRT, std.c.W.TERMSIG(raw_status));
    try std.testing.expectEqual(@as(usize, 0), stdout_bytes);
}

test "crash_panic.handleSegfault restores terminal before crash notice when armed" {
    const test_pty = @import("../shared/test_pty.zig");
    if (comptime !test_pty.supports_test_pty) return error.SkipZigTest;
    defer handling.store(false, .seq_cst);
    defer path_len = 0;
    defer app_lifecycle.CrashRestoreTest.reset();

    handling.store(false, .seq_cst);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(home);
    prepare(home);

    const setup = try app_lifecycle.CrashRestoreTest.openCookedAndRawPty();
    defer setup.pty.close();
    app_lifecycle.CrashRestoreTest.arm(setup.found, false, false);

    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        _ = std.c.close(setup.pty.master);
        if (std.c.dup2(setup.pty.slave, std.posix.STDIN_FILENO) < 0) std.c._exit(2);
        if (std.c.dup2(setup.pty.slave, std.posix.STDOUT_FILENO) < 0) std.c._exit(3);
        if (std.c.dup2(setup.pty.slave, std.posix.STDERR_FILENO) < 0) std.c._exit(4);
        _ = std.c.close(setup.pty.slave);
        handleSegfault(0x1234, "Segmentation fault", null);
    }

    const res = try app_lifecycle.CrashRestoreTest.drainUntilExit(std.testing.allocator, setup.pty.master, pid);
    defer std.testing.allocator.free(res.out);
    try std.testing.expect(std.c.W.IFSIGNALED(res.status));
    try std.testing.expectEqual(std.posix.SIG.ABRT, std.c.W.TERMSIG(res.status));

    const after = try io_mod.tcgetattr(setup.pty.slave);
    try std.testing.expect(after.lflag.ICANON);
    try std.testing.expect(after.lflag.ECHO);
    try std.testing.expect(after.lflag.ISIG);

    const seq = app_lifecycle.CrashRestoreTest.normal_sequence;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.out, seq));
    const seq_pos = std.mem.find(u8, res.out, seq).?;
    const notice_pos = std.mem.find(u8, res.out, "fx: crash report saved to").?;
    try std.testing.expect(seq_pos < notice_pos);

    const report = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path_buf[0..path_len], std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.find(u8, report, "\"error\":\"signal\"") != null);
}
