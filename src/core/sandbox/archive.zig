//! POSIX ustar archive writer (for uploading copy payloads without putting data
//! in CLI argv) and hardened gzip+tar extractor (for `fx sandbox pull <path>`
//! and `bring_back`).
//!
//! Security rules for extraction (R3.1, R3.2, R4.4):
//! - Regular files and directories only; symlinks, hardlinks, devices, and FIFOs
//!   are rejected.
//! - Paths must be relative, bounded, contain no NUL, `..`, or `.git` component
//!   (in any ASCII case).
//! - Total extracted bytes and entry count are strictly capped.
//! - Modes are masked to 0o755 (directories and executable files) or 0o644.
//! - Extraction opens destination directories without following symlinks.
const std = @import("std");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

pub const max_archive_bytes: usize = 200 * 1024 * 1024;
pub const max_extract_entries: usize = 50_000;
pub const max_entry_path_bytes: usize = 1024;
const tar_block_size: usize = 512;

pub const PayloadEntry = struct {
    name: []const u8,
    data: []const u8,
};

pub const ExtractError = error{
    InvalidGzip,
    InvalidTar,
    UnsafePath,
    UnsupportedEntryType,
    ArchiveTooLarge,
    TooManyEntries,
    OutOfMemory,
};

pub const ExtractedKind = enum { file, dir };

pub const ParsedEntry = struct {
    path: []const u8,
    kind: ExtractedKind,
    executable: bool,
    /// Sanitized source permission bits (defaults to private `0o600` when absent;
    /// strips setuid/setgid/sticky and group/other write bits, `vercel-labs/fx/226`).
    mode: std.posix.mode_t = 0o600,
    data: []const u8,
};

fn sanitizeTarFileMode(raw_mode: u64) std.posix.mode_t {
    if (raw_mode == 0) return 0o600;
    const masked: std.posix.mode_t = @intCast(raw_mode & 0o755);
    return masked | 0o600;
}

/// Writes a minimal POSIX ustar `.tar` containing `entries` to `dest_path` (mode 0600).
/// Entry names must be plain relative names <= 100 bytes.
pub fn writePayloadTar(alloc: Allocator, dest_path: []const u8, entries: []const PayloadEntry) !void {
    const zio = io_mod.getIo();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;

    for (entries) |entry| {
        if (entry.name.len == 0 or entry.name.len > 100) return error.InvalidArgument;
        var header: [tar_block_size]u8 = @splat(0);
        @memcpy(header[0..entry.name.len], entry.name);
        writeOctal(header[100..108], 0o600);
        writeOctal(header[108..116], 0);
        writeOctal(header[116..124], 0);
        writeOctal(header[124..136], entry.data.len);
        writeOctal(header[136..148], 0);
        @memset(header[148..156], ' ');
        header[156] = '0';
        @memcpy(header[257..263], "ustar\x00");
        @memcpy(header[263..265], "00");

        var checksum: u64 = 0;
        for (header) |b| checksum += b;
        writeOctal(header[148..155], checksum);
        header[155] = ' ';

        try w.writeAll(&header);
        try w.writeAll(entry.data);
        const rem = entry.data.len % tar_block_size;
        if (rem != 0) {
            const pad: [tar_block_size]u8 = @splat(0);
            try w.writeAll(pad[0 .. tar_block_size - rem]);
        }
    }

    // Two 512-byte zero blocks terminate a tar stream.
    const trailer: [tar_block_size * 2]u8 = @splat(0);
    try w.writeAll(&trailer);

    var file = try std.Io.Dir.createFileAbsolute(zio, dest_path, .{
        .truncate = true,
        .permissions = .fromMode(0o600),
    });
    defer file.close(zio);
    try file.writeStreamingAll(zio, out.written());
}

fn writeOctal(dst: []u8, value: u64) void {
    if (dst.len == 0) return;
    dst[dst.len - 1] = 0;
    var v = value;
    var i: usize = dst.len - 1;
    while (i > 0) {
        i -= 1;
        dst[i] = @as(u8, @intCast('0' + (v & 7)));
        v >>= 3;
    }
}

/// Returns true when `seg` is `.git` or an HFS+/NTFS alias of `.git`
/// (`vercel-labs/fx/231`, e.g. Unicode-ignorable/zero-width/BOM codepoints
/// inside `.git`, trailing dots/spaces, or `git~1` short names).
fn isForbiddenGitSegment(seg: []const u8) bool {
    var ascii_buf: [32]u8 = undefined;
    var ascii_len: usize = 0;
    for (seg) |b| {
        if (b < 0x20 or b == 0x7F or b >= 0x80) continue;
        if (ascii_len < ascii_buf.len) {
            ascii_buf[ascii_len] = std.ascii.toLower(b);
            ascii_len += 1;
        } else {
            return false;
        }
    }
    const trimmed = std.mem.trimEnd(u8, ascii_buf[0..ascii_len], ". ");
    if (std.mem.eql(u8, trimmed, ".git")) return true;
    if (trimmed.len >= 5 and std.mem.startsWith(u8, trimmed, "git~")) {
        var all_digits = true;
        for (trimmed[4..]) |c| {
            if (!std.ascii.isDigit(c)) {
                all_digits = false;
                break;
            }
        }
        if (all_digits) return true;
    }
    return false;
}

/// Validates and normalizes an archive entry path, returning a clean relative
/// path (allocated in `arena`) or `error.UnsafePath`.
pub fn sanitizeEntryPath(arena: Allocator, raw: []const u8) (Allocator.Error || error{UnsafePath})![]const u8 {
    if (raw.len == 0 or raw.len > max_entry_path_bytes) return error.UnsafePath;
    if (std.mem.findScalar(u8, raw, 0) != null) return error.UnsafePath;
    if (raw[0] == '/' or raw[0] == '\\') return error.UnsafePath;

    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return error.UnsafePath;
        if (std.mem.findScalar(u8, seg, '\\') != null) return error.UnsafePath;
        if (isForbiddenGitSegment(seg)) return error.UnsafePath;
        // Reject Windows drive-like prefix such as `C:` on first segment.
        if (parts.items.len == 0 and seg.len >= 2 and seg[1] == ':') return error.UnsafePath;
        try parts.append(arena, seg);
    }
    if (parts.items.len == 0) return error.UnsafePath;

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (parts.items, 0..) |seg, idx| {
        if (idx > 0) w.writeByte('/') catch return error.OutOfMemory;
        w.writeAll(seg) catch return error.OutOfMemory;
    }
    const result = try out.toOwnedSlice();
    if (result.len > max_entry_path_bytes) return error.UnsafePath;
    return result;
}

/// Inflates a bounded gzip stream into `arena`.
pub fn gunzipBounded(arena: Allocator, gzip_bytes: []const u8, max_bytes: usize) ExtractError![]u8 {
    var input = std.Io.Reader.fixed(gzip_bytes);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decomp = std.compress.flate.Decompress.init(&input, .gzip, window);
    var out: std.Io.Writer.Allocating = .init(arena);
    var buf: [8192]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = decomp.reader.readSliceShort(&buf) catch return error.InvalidGzip;
        if (n == 0) break;
        total += n;
        if (total > max_bytes) return error.ArchiveTooLarge;
        out.writer.writeAll(buf[0..n]) catch return error.OutOfMemory;
    }
    if (decomp.err != null) return error.InvalidGzip;
    return out.toOwnedSlice();
}

/// Pure tar decoder with strict security validation. Slices in returned entries
/// live in `arena` (or borrow from `tar_bytes`).
pub fn parseTarEntries(
    arena: Allocator,
    tar_bytes: []const u8,
    max_entries: usize,
    max_total_bytes: usize,
) ExtractError![]ParsedEntry {
    var entries: std.ArrayList(ParsedEntry) = .empty;
    var pos: usize = 0;
    var total_file_bytes: usize = 0;
    var next_pax_path: ?[]const u8 = null;
    var next_gnu_longname: ?[]const u8 = null;

    while (pos + tar_block_size <= tar_bytes.len) {
        const hdr = tar_bytes[pos .. pos + tar_block_size];
        if (isZeroBlock(hdr)) {
            pos += tar_block_size;
            continue;
        }
        if (!verifyHeaderChecksum(hdr)) return error.InvalidTar;

        const size = parseTarSize(hdr[124..136]) orelse return error.InvalidTar;
        if (size > max_total_bytes) return error.ArchiveTooLarge;
        const mode = parseOctal(hdr[100..108]) orelse 0o644;
        const typeflag = hdr[156];

        const data_start = pos + tar_block_size;
        const padded_size = alignUpTarBlock(size) orelse return error.ArchiveTooLarge;
        if (data_start > tar_bytes.len or size > tar_bytes.len - data_start) return error.InvalidTar;
        if (padded_size > tar_bytes.len - data_start) return error.InvalidTar;
        const data = tar_bytes[data_start .. data_start + size];
        pos = data_start + padded_size;

        // PAX extended header (`x`) or global PAX (`g`) or GNU LongName (`L`).
        if (typeflag == 'x') {
            next_pax_path = parsePaxPath(data);
            continue;
        }
        if (typeflag == 'g') {
            continue;
        }
        if (typeflag == 'L') {
            next_gnu_longname = trimNul(data);
            continue;
        }

        const raw_name = if (next_pax_path) |p|
            p
        else if (next_gnu_longname) |g|
            g
        else
            try joinUstarName(arena, hdr);
        next_pax_path = null;
        next_gnu_longname = null;

        // Directory entries may have a trailing slash or be `.` (root marker).
        const trimmed_name = std.mem.trimEnd(u8, raw_name, "/");
        if (typeflag == '5' and (trimmed_name.len == 0 or std.mem.eql(u8, trimmed_name, "."))) {
            continue;
        }

        const clean_path = sanitizeEntryPath(arena, trimmed_name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsafePath => return error.UnsafePath,
        };

        if (entries.items.len >= max_entries) return error.TooManyEntries;

        switch (typeflag) {
            '0', 0 => {
                total_file_bytes += size;
                if (total_file_bytes > max_total_bytes) return error.ArchiveTooLarge;
                const safe_mode = sanitizeTarFileMode(mode);
                try entries.append(arena, .{
                    .path = clean_path,
                    .kind = .file,
                    .executable = (safe_mode & 0o111) != 0,
                    .mode = safe_mode,
                    .data = data,
                });
            },
            '5' => {
                try entries.append(arena, .{
                    .path = clean_path,
                    .kind = .dir,
                    .executable = true,
                    .data = &.{},
                });
            },
            else => return error.UnsupportedEntryType,
        }
    }

    return entries.toOwnedSlice(arena);
}

/// Checks whether `entry_path` (already sanitized) is permitted by `allowed_paths`
/// (already sanitized).
/// - For regular files: must equal an allowed path or reside strictly under an
///   allowed directory prefix (`<allowed>/...`).
/// - For directories: must equal an allowed path, reside under an allowed path,
///   or be an ancestor directory of an allowed path (e.g. `zig-out` for `zig-out/bin`).
pub fn isEntryAllowed(entry_path: []const u8, kind: ExtractedKind, allowed_paths: []const []const u8) bool {
    for (allowed_paths) |allowed| {
        if (std.mem.eql(u8, entry_path, allowed)) return true;
        if (entry_path.len > allowed.len and
            std.mem.startsWith(u8, entry_path, allowed) and
            entry_path[allowed.len] == '/')
        {
            return true;
        }
        if (kind == .dir and
            allowed.len > entry_path.len and
            std.mem.startsWith(u8, allowed, entry_path) and
            allowed[entry_path.len] == '/')
        {
            return true;
        }
    }
    return false;
}

/// Extracts a gzipped tar buffer safely into `dest_dir_path`, creating
/// `dest_dir_path` if absent.
/// - Every returned entry must fall within `allowed_paths` (verified host-side
///   before creating any directory or writing any file).
/// - When `allow_overwrite` is false, checks before writing any file and returns
///   `error.FileAlreadyExists` if any target file already exists with different bytes.
/// Returns the number of extracted regular files.
pub fn extractGzipTarSafe(
    alloc: Allocator,
    gzip_bytes: []const u8,
    dest_dir_path: []const u8,
    allowed_paths: []const []const u8,
    allow_overwrite: bool,
) !usize {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (allowed_paths.len == 0) return error.UnsafePath;
    var clean_allowed: std.ArrayList([]const u8) = .empty;
    for (allowed_paths) |raw| {
        const clean = try sanitizeEntryPath(arena, std.mem.trimEnd(u8, raw, "/"));
        try clean_allowed.append(arena, clean);
    }

    const tar_bytes = try gunzipBounded(arena, gzip_bytes, max_archive_bytes);
    const entries = try parseTarEntries(arena, tar_bytes, max_extract_entries, max_archive_bytes);

    // Enforce requested-path allowlist on every returned entry BEFORE any disk I/O.
    for (entries) |entry| {
        if (!isEntryAllowed(entry.path, entry.kind, clean_allowed.items)) {
            return error.UnsafePath;
        }
    }

    const zio = io_mod.getIo();
    try std.Io.Dir.cwd().createDirPath(zio, dest_dir_path);
    const real_dest = try io_mod.realpathAlloc(arena, dest_dir_path);
    var root_dir = try io_mod.openDirAbsoluteNoFollow(real_dest, .{ .iterate = false });
    defer root_dir.close(zio);

    // Pre-check pass before mutating any destination file so a conflict or
    // symlink target leaves the host directory completely untouched.
    for (entries) |entry| {
        if (entry.kind != .file) continue;
        try checkDestinationBeforeWrite(arena, zio, root_dir, entry.path, entry.data, allow_overwrite);
    }

    var file_count: usize = 0;
    for (entries) |entry| {
        switch (entry.kind) {
            .dir => {
                try ensureRelativeDirSafe(zio, root_dir, entry.path);
            },
            .file => {
                if (std.Io.Dir.path.dirname(entry.path)) |parent_rel| {
                    try ensureRelativeDirSafe(zio, root_dir, parent_rel);
                }
                try writeRelativeFileSafe(arena, zio, root_dir, entry.path, entry.data, entry.mode, allow_overwrite);
                file_count += 1;
            },
        }
    }
    return file_count;
}

fn checkDestinationBeforeWrite(
    arena: Allocator,
    zio: std.Io,
    root_dir: std.Io.Dir,
    rel_path: []const u8,
    new_data: []const u8,
    allow_overwrite: bool,
) !void {
    var parent_dir = root_dir;
    var owned_parent = false;
    defer if (owned_parent) parent_dir.close(zio);

    const base_name = if (std.Io.Dir.path.dirname(rel_path)) |parent_rel| blk: {
        var it = std.mem.splitScalar(u8, parent_rel, '/');
        while (it.next()) |seg| {
            if (seg.len == 0) continue;
            const next_dir = parent_dir.openDir(zio, seg, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => return,
                error.NotDir, error.SymLinkLoop => return error.UnsafePath,
                else => return err,
            };
            if (owned_parent) parent_dir.close(zio);
            parent_dir = next_dir;
            owned_parent = true;
        }
        break :blk std.Io.Dir.path.basename(rel_path);
    } else rel_path;

    const st = parent_dir.statFile(zio, base_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (st.kind == .sym_link) return error.UnsafePath;
    if (st.kind != .file) return error.UnsafePath;
    if (allow_overwrite) return;

    // Allow idempotent re-pull of identical bytes; refuse overwriting differing host edits.
    if (st.size != new_data.len) return error.FileAlreadyExists;
    var existing = parent_dir.openFile(zio, base_name, .{ .mode = .read_only }) catch return error.FileAlreadyExists;
    defer existing.close(zio);
    const existing_bytes = io_mod.readFileToEnd(arena, &existing, new_data.len + 1) catch return error.FileAlreadyExists;
    if (!std.mem.eql(u8, existing_bytes, new_data)) return error.FileAlreadyExists;
}

fn ensureRelativeDirSafe(zio: std.Io, root_dir: std.Io.Dir, rel_path: []const u8) !void {
    var cur = root_dir;
    var owned = false;
    defer if (owned) cur.close(zio);

    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        cur.createDir(zio, seg, .fromMode(0o755)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const next_dir = try cur.openDir(zio, seg, .{ .follow_symlinks = false });
        if (owned) cur.close(zio);
        cur = next_dir;
        owned = true;
    }
}

fn writeRelativeFileSafe(
    arena: Allocator,
    zio: std.Io,
    root_dir: std.Io.Dir,
    rel_path: []const u8,
    data: []const u8,
    requested_mode: std.posix.mode_t,
    allow_overwrite: bool,
) !void {
    var parent_dir = root_dir;
    var owned_parent = false;
    defer if (owned_parent) parent_dir.close(zio);

    const base_name = if (std.Io.Dir.path.dirname(rel_path)) |parent_rel| blk: {
        var it = std.mem.splitScalar(u8, parent_rel, '/');
        while (it.next()) |seg| {
            if (seg.len == 0) continue;
            const next_dir = try parent_dir.openDir(zio, seg, .{ .follow_symlinks = false });
            if (owned_parent) parent_dir.close(zio);
            parent_dir = next_dir;
            owned_parent = true;
        }
        break :blk std.Io.Dir.path.basename(rel_path);
    } else rel_path;

    // Preserve restrictive permissions (`vercel-labs/fx/226`): never broaden an
    // existing destination's mode, skip rewriting identical files on non-force
    // pulls, and let `createFile` apply the process umask without an
    // unconditional `chmod` to world-readable modes.
    var effective_mode: std.posix.mode_t = requested_mode & 0o755;
    if (effective_mode == 0) effective_mode = 0o600;
    effective_mode |= 0o600;

    if (parent_dir.statFile(zio, base_name, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) return error.UnsafePath;
        if (st.kind == .file) {
            const existing_mode: std.posix.mode_t = @intCast(st.permissions.toMode() & 0o777);
            if (!allow_overwrite and st.size == data.len) {
                var existing = parent_dir.openFile(zio, base_name, .{ .mode = .read_only }) catch null;
                if (existing) |*ef| {
                    defer ef.close(zio);
                    if (io_mod.readFileToEnd(arena, ef, data.len + 1)) |existing_bytes| {
                        if (std.mem.eql(u8, existing_bytes, data)) return;
                    } else |_| {}
                }
            }
            // Never broaden an existing file's permissions (e.g. keep 0600 private).
            effective_mode = (effective_mode & existing_mode) | 0o600;
            // Removing an existing regular file before exclusive recreation; if another error occurs, createFile below reports it.
            parent_dir.deleteFile(zio, base_name) catch {};
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var file = try parent_dir.createFile(zio, base_name, .{
        .truncate = true,
        .exclusive = true,
        .permissions = .fromMode(effective_mode),
    });
    defer file.close(zio);
    try file.writeStreamingAll(zio, data);
}

fn isZeroBlock(block: []const u8) bool {
    for (block) |b| {
        if (b != 0) return false;
    }
    return true;
}

fn verifyHeaderChecksum(hdr: []const u8) bool {
    const stored = parseOctal(hdr[148..156]) orelse return false;
    var unsigned_sum: u64 = 0;
    var signed_sum: i64 = 0;
    for (hdr, 0..) |b, i| {
        const eff: u8 = if (i >= 148 and i < 156) ' ' else b;
        unsigned_sum += eff;
        signed_sum += @as(i8, @bitCast(eff));
    }
    return stored == unsigned_sum or (@as(i64, @intCast(stored)) == signed_sum);
}

fn parseOctal(field: []const u8) ?u64 {
    var start: usize = 0;
    while (start < field.len and (field[start] == ' ' or field[start] == 0)) start += 1;
    var end = start;
    while (end < field.len and field[end] >= '0' and field[end] <= '7') end += 1;
    if (end == start) return 0;
    var value: u64 = 0;
    for (field[start..end]) |c| {
        value = std.math.mul(u64, value, 8) catch return null;
        value = std.math.add(u64, value, c - '0') catch return null;
    }
    return value;
}

fn parseTarSize(field: []const u8) ?usize {
    if (field.len == 0) return null;
    // GNU base-256 size encoding (high bit set on byte 0).
    if ((field[0] & 0x80) != 0) {
        if ((field[0] & 0x40) != 0) return null; // reject negative sizes
        var val: u64 = field[0] & 0x3f;
        for (field[1..]) |b| {
            val = std.math.shlExact(u64, val, 8) catch return null;
            val |= b;
        }
        return std.math.cast(usize, val);
    }
    const oct = parseOctal(field) orelse return null;
    return std.math.cast(usize, oct);
}

fn alignUpTarBlock(size: usize) ?usize {
    const rem = size % tar_block_size;
    if (rem == 0) return size;
    return std.math.add(usize, size, tar_block_size - rem) catch null;
}

fn trimNul(slice: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, slice, 0) orelse slice.len;
    return slice[0..end];
}

fn joinUstarName(arena: Allocator, hdr: []const u8) Allocator.Error![]const u8 {
    const name = trimNul(hdr[0..100]);
    const prefix = if (std.mem.startsWith(u8, hdr[257..262], "ustar")) trimNul(hdr[345..500]) else "";
    if (prefix.len == 0) return name;
    return arena.print("{s}/{s}", .{ prefix, name });
}

fn parsePaxPath(data: []const u8) ?[]const u8 {
    var pos: usize = 0;
    var path_val: ?[]const u8 = null;
    while (pos < data.len) {
        const sp = std.mem.findScalarPos(u8, data, pos, ' ') orelse break;
        const rec_len = std.fmt.parseUnsigned(usize, data[pos..sp], 10) catch break;
        if (rec_len == 0 or pos + rec_len > data.len or sp + 1 >= pos + rec_len) break;
        const record = data[sp + 1 .. pos + rec_len];
        const trimmed = std.mem.trimEnd(u8, record, "\n");
        if (std.mem.startsWith(u8, trimmed, "path=")) {
            path_val = trimmed["path=".len..];
        }
        pos += rec_len;
    }
    return path_val;
}

fn gzipForTest(alloc: Allocator, plain: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(alloc, 256);
    errdefer out.deinit();
    var scratch: [std.compress.flate.max_window_len]u8 = undefined;
    var comp = try std.compress.flate.Compress.init(&out.writer, &scratch, .gzip, .fastest);
    try comp.writer.writeAll(plain);
    try comp.finish();
    return out.toOwnedSlice();
}

test "writePayloadTar and parseTarEntries round-trip regular files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const tar_path = try std.Io.Dir.path.join(arena, &.{ dir_path, "payload.tar" });
    try writePayloadTar(std.testing.allocator, tar_path, &.{
        .{ .name = "bundle", .data = "BUNDLE-BYTES" },
        .{ .name = "exclude", .data = "*.tmp\n" },
    });

    const zio = io_mod.getIo();
    var f = try std.Io.Dir.openFileAbsolute(zio, tar_path, .{});
    defer f.close(zio);
    const raw = try io_mod.readFileToEnd(arena, &f, 1024 * 1024);

    const entries = try parseTarEntries(arena, raw, 100, 1024 * 1024);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("bundle", entries[0].path);
    try std.testing.expectEqualStrings("BUNDLE-BYTES", entries[0].data);
    try std.testing.expectEqualStrings("exclude", entries[1].path);
    try std.testing.expectEqualStrings("*.tmp\n", entries[1].data);
}

test "sanitizeEntryPath rejects traversal, absolute, NUL, and .git paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("zig-out/bin/fx", try sanitizeEntryPath(arena, "./zig-out/bin/fx"));
    try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, "../escape"));
    try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, "a/../../escape"));
    try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, "/etc/passwd"));
    try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, ".git/hooks/post-checkout"));
    try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, "sub/.GIT/config"));
    try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, "foo\x00bar"));
}

test "parseTarEntries rejects symlinks and hardlinks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [tar_block_size * 3]u8 = @splat(0);
    @memcpy(buf[0..4], "link");
    writeOctal(buf[100..108], 0o777);
    writeOctal(buf[124..136], 0);
    @memset(buf[148..156], ' ');
    buf[156] = '2'; // symlink
    @memcpy(buf[257..263], "ustar\x00");
    var sum: u64 = 0;
    for (buf[0..tar_block_size]) |b| sum += b;
    writeOctal(buf[148..155], sum);
    buf[155] = ' ';

    try std.testing.expectError(error.UnsupportedEntryType, parseTarEntries(arena, &buf, 100, 1024 * 1024));
}

test "extractGzipTarSafe extracts regular files safely" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const tar_path = try std.Io.Dir.path.join(arena, &.{ dir_path, "src.tar" });
    try writePayloadTar(std.testing.allocator, tar_path, &.{
        .{ .name = "zig-out/bin/tool", .data = "#!/bin/sh\necho ok\n" },
    });
    const zio = io_mod.getIo();
    var f = try std.Io.Dir.openFileAbsolute(zio, tar_path, .{});
    defer f.close(zio);
    const tar_bytes = try io_mod.readFileToEnd(arena, &f, 1024 * 1024);
    const gz = try gzipForTest(std.testing.allocator, tar_bytes);
    defer std.testing.allocator.free(gz);

    const out_dir = try std.Io.Dir.path.join(arena, &.{ dir_path, "out" });
    const count = try extractGzipTarSafe(std.testing.allocator, gz, out_dir, &.{"zig-out/bin"}, false);
    try std.testing.expectEqual(@as(usize, 1), count);

    const extracted = try std.Io.Dir.path.join(arena, &.{ out_dir, "zig-out", "bin", "tool" });
    var ef = try std.Io.Dir.openFileAbsolute(zio, extracted, .{});
    const body = try io_mod.readFileToEnd(arena, &ef, 1024);
    ef.close(zio);
    try std.testing.expectEqualStrings("#!/bin/sh\necho ok\n", body);

    // Modify destination file; without allow_overwrite extraction must refuse and preserve edit.
    try io_mod.writeFileAtomic(arena, extracted, "local-edit\n");
    try std.testing.expectError(error.FileAlreadyExists, extractGzipTarSafe(std.testing.allocator, gz, out_dir, &.{"zig-out/bin"}, false));
    // With allow_overwrite=true it overwrites cleanly.
    try std.testing.expectEqual(@as(usize, 1), try extractGzipTarSafe(std.testing.allocator, gz, out_dir, &.{"zig-out/bin"}, true));
}

test "extractGzipTarSafe rejects entries outside requested allowlist before writing anything (fx/69)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dir_path = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const tar_path = try std.Io.Dir.path.join(arena, &.{ dir_path, "evil.tar" });
    try writePayloadTar(std.testing.allocator, tar_path, &.{
        .{ .name = "zig-out/bin/tool", .data = "ok\n" },
        .{ .name = ".zshrc", .data = "pwned\n" },
    });
    const zio = io_mod.getIo();
    var f = try std.Io.Dir.openFileAbsolute(zio, tar_path, .{});
    defer f.close(zio);
    const tar_bytes = try io_mod.readFileToEnd(arena, &f, 1024 * 1024);
    const gz = try gzipForTest(std.testing.allocator, tar_bytes);
    defer std.testing.allocator.free(gz);

    const out_dir = try std.Io.Dir.path.join(arena, &.{ dir_path, "dest" });
    try std.testing.expectError(
        error.UnsafePath,
        extractGzipTarSafe(std.testing.allocator, gz, out_dir, &.{"zig-out/bin"}, true),
    );
    // Neither the extra entry nor the allowed entry should have been written.
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(zio, try std.Io.Dir.path.join(arena, &.{ out_dir, ".zshrc" }), .{}),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(zio, try std.Io.Dir.path.join(arena, &.{ out_dir, "zig-out", "bin", "tool" }), .{}),
    );
}

fn fuzzSandboxPullArchive(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    const data = buf[0..len];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Exercise both raw tar parsing and gzip+tar decoding on arbitrary bytes.
    if (parseTarEntries(arena, data, 128, 64 * 1024)) |entries| {
        for (entries) |entry| {
            try std.testing.expect(entry.path.len > 0 and entry.path.len <= max_entry_path_bytes);
            try std.testing.expect(entry.path[0] != '/');
        }
    } else |_| {}

    if (gunzipBounded(arena, data, 64 * 1024)) |tar_bytes| {
        if (parseTarEntries(arena, tar_bytes, 128, 64 * 1024)) |entries| {
            for (entries) |entry| {
                try std.testing.expect(entry.path.len > 0 and entry.path.len <= max_entry_path_bytes);
                try std.testing.expect(entry.path[0] != '/');
            }
        } else |_| {}
    } else |_| {}
}

test "sandbox_pull_archive decodes or rejects pull tarballs safely on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSandboxPullArchive, .{ .corpus = &@import("fuzz_corpus").sandbox_pull_archive.* });
}

test "writeRelativeFileSafe preserves private 0600 permissions and never broadens existing files (fx/226)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    // 1. Private 0600 tar entry stays 0600 (never broadened to 0644).
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), sanitizeTarFileMode(0o600));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), sanitizeTarFileMode(0));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), sanitizeTarFileMode(0o700));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), sanitizeTarFileMode(0o4777));

    try writeRelativeFileSafe(arena, zio, tmp.dir, "secret.env", "TOKEN=1\n", 0o600, false);
    const st1 = try tmp.dir.statFile(zio, "secret.env", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st1.permissions.toMode())) & 0o077);

    // 2. Re-pulling identical bytes without --force keeps 0600 untouched.
    try writeRelativeFileSafe(arena, zio, tmp.dir, "secret.env", "TOKEN=1\n", 0o644, false);
    const st2 = try tmp.dir.statFile(zio, "secret.env", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st2.permissions.toMode())) & 0o077);

    // 3. Even --force overwrite with a 0644 tar entry never broadens existing 0600.
    try writeRelativeFileSafe(arena, zio, tmp.dir, "secret.env", "TOKEN=2\n", 0o644, true);
    const st3 = try tmp.dir.statFile(zio, "secret.env", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st3.permissions.toMode())) & 0o077);
}

test "sanitizeEntryPath rejects HFS+ and NTFS .git aliases while keeping normal UTF-8 paths (fx/231)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const aliases = [_][]const u8{
        "sub/.\u{200C}git/hooks/post-checkout",
        "sub/.gi\u{FEFF}t/config",
        "sub/.\u{00AD}GIT/HEAD",
        "sub/.git./config",
        "sub/.git /config",
        "sub/GIT~1/config",
    };
    for (aliases) |bad| {
        try std.testing.expectError(error.UnsafePath, sanitizeEntryPath(arena, bad));
    }
    const ok = try sanitizeEntryPath(arena, "build/caf\u{00E9}/out.txt");
    try std.testing.expectEqualStrings("build/caf\u{00E9}/out.txt", ok);
}
