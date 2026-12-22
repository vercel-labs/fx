//! Test-only probe for whether this process can bypass POSIX file mode bits,
//! as root or a container holding CAP_DAC_OVERRIDE or CAP_DAC_READ_SEARCH does.
//! Cached once per test process so tests skip cleanly when the OS does not
//! enforce mode bits instead of checking `getuid() == 0` or failing falsely.

const std = @import("std");
const builtin = @import("builtin");

const bit_ready: u8 = 1 << 0;
const bit_write_bypass: u8 = 1 << 1;
const bit_read_bypass: u8 = 1 << 2;

var cached_flags: std.atomic.Value(u8) = .init(0);

fn flags() u8 {
    if (comptime !builtin.is_test) @compileError("testing_permissions is test-only");
    const loaded = cached_flags.load(.acquire);
    if (loaded & bit_ready != 0) return loaded;
    const probed = probeFresh();
    cached_flags.store(probed, .release);
    return probed;
}

fn probeFresh() u8 {
    if (comptime !builtin.is_test) @compileError("testing_permissions is test-only");
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return bit_ready | bit_write_bypass | bit_read_bypass;
    }

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var write_bypass = false;
    var read_bypass = false;

    // Probe 1: creating a file inside a 0500 directory (tests CAP_DAC_OVERRIDE on directories).
    if (tmp.dir.createDir(io, "ro_dir", .fromMode(0o700))) |_| {
        if (tmp.dir.setFilePermissions(io, "ro_dir", .fromMode(0o500), .{})) |_| {
            defer tmp.dir.setFilePermissions(io, "ro_dir", .fromMode(0o700), .{}) catch {};
            if (tmp.dir.createFile(io, "ro_dir/probe", .{ .exclusive = true })) |file| {
                file.close(io);
                tmp.dir.deleteFile(io, "ro_dir/probe") catch {};
                write_bypass = true;
            } else |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => {},
                else => write_bypass = true,
            }
        } else |_| {
            write_bypass = true;
        }
    } else |_| {
        write_bypass = true;
    }

    // Probe 2: opening a 0400 regular file for writing (tests CAP_DAC_OVERRIDE on files).
    if (!write_bypass) {
        if (tmp.dir.createFile(io, "ro_file", .{ .exclusive = true, .permissions = .fromMode(0o600) })) |created| {
            created.close(io);
            if (tmp.dir.setFilePermissions(io, "ro_file", .fromMode(0o400), .{})) |_| {
                defer tmp.dir.setFilePermissions(io, "ro_file", .fromMode(0o600), .{}) catch {};
                if (tmp.dir.openFile(io, "ro_file", .{ .mode = .read_write })) |opened| {
                    opened.close(io);
                    write_bypass = true;
                } else |err| switch (err) {
                    error.AccessDenied, error.PermissionDenied => {},
                    else => write_bypass = true,
                }
            } else |_| {
                write_bypass = true;
            }
        } else |_| {
            write_bypass = true;
        }
    }

    // Probe 3: opening a 0000 regular file for reading (tests CAP_DAC_OVERRIDE / CAP_DAC_READ_SEARCH on files).
    if (tmp.dir.createFile(io, "no_read_file", .{ .exclusive = true, .permissions = .fromMode(0o600) })) |created| {
        created.close(io);
        if (tmp.dir.setFilePermissions(io, "no_read_file", .fromMode(0o000), .{})) |_| {
            defer tmp.dir.setFilePermissions(io, "no_read_file", .fromMode(0o600), .{}) catch {};
            if (tmp.dir.openFile(io, "no_read_file", .{})) |opened| {
                opened.close(io);
                read_bypass = true;
            } else |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => {},
                else => read_bypass = true,
            }
        } else |_| {
            read_bypass = true;
        }
    } else |_| {
        read_bypass = true;
    }

    // Probe 4: opening a 0000 directory for listing/search (tests CAP_DAC_OVERRIDE / CAP_DAC_READ_SEARCH on directories).
    if (!read_bypass) {
        if (tmp.dir.createDir(io, "no_read_dir", .fromMode(0o700))) |_| {
            if (tmp.dir.setFilePermissions(io, "no_read_dir", .fromMode(0o000), .{})) |_| {
                defer tmp.dir.setFilePermissions(io, "no_read_dir", .fromMode(0o700), .{}) catch {};
                if (tmp.dir.openDir(io, "no_read_dir", .{ .iterate = true })) |opened| {
                    var dir = opened;
                    dir.close(io);
                    read_bypass = true;
                } else |err| switch (err) {
                    error.AccessDenied, error.PermissionDenied => {},
                    else => read_bypass = true,
                }
            } else |_| {
                read_bypass = true;
            }
        } else |_| {
            read_bypass = true;
        }
    }

    return bit_ready |
        (if (write_bypass) bit_write_bypass else 0) |
        (if (read_bypass) bit_read_bypass else 0);
}

/// True when this process can write into a 0500 folder or open a 0400 file for writing.
pub fn canBypassWritePermissions() bool {
    return (flags() & bit_write_bypass) != 0;
}

/// True when this process can open a 0000 file for reading or a 0000 folder for listing.
pub fn canBypassReadPermissions() bool {
    return (flags() & bit_read_bypass) != 0;
}

/// True when this process can bypass either write or read POSIX mode bits.
pub fn canBypassFilePermissions() bool {
    return (flags() & (bit_write_bypass | bit_read_bypass)) != 0;
}

/// Skips the current test when POSIX write mode bits are not enforced for this process.
pub fn skipIfWritePermissionsBypassed() error{SkipZigTest}!void {
    if (canBypassWritePermissions()) return error.SkipZigTest;
}

/// Skips the current test when POSIX read/search mode bits are not enforced for this process.
pub fn skipIfReadPermissionsBypassed() error{SkipZigTest}!void {
    if (canBypassReadPermissions()) return error.SkipZigTest;
}

/// Skips the current test when POSIX file mode bits are not enforced for this process.
pub fn skipIfFilePermissionsBypassed() error{SkipZigTest}!void {
    if (canBypassFilePermissions()) return error.SkipZigTest;
}

test "permission bypass probe caches its result and matches a fresh probe" {
    const fresh = probeFresh();
    try std.testing.expect((fresh & bit_ready) != 0);
    const first_write = canBypassWritePermissions();
    const first_read = canBypassReadPermissions();
    const first_any = canBypassFilePermissions();

    try std.testing.expectEqual((fresh & bit_write_bypass) != 0, first_write);
    try std.testing.expectEqual((fresh & bit_read_bypass) != 0, first_read);
    try std.testing.expectEqual(first_write or first_read, first_any);

    // Second call uses the cache and returns identical results.
    try std.testing.expectEqual(first_write, canBypassWritePermissions());
    try std.testing.expectEqual(first_read, canBypassReadPermissions());
    try std.testing.expectEqual(first_any, canBypassFilePermissions());
}

test "skip helpers return SkipZigTest if and only if bypass is active" {
    if (canBypassWritePermissions()) {
        try std.testing.expectError(error.SkipZigTest, skipIfWritePermissionsBypassed());
    } else {
        try skipIfWritePermissionsBypassed();
    }
    if (canBypassReadPermissions()) {
        try std.testing.expectError(error.SkipZigTest, skipIfReadPermissionsBypassed());
    } else {
        try skipIfReadPermissionsBypassed();
    }
    if (canBypassFilePermissions()) {
        try std.testing.expectError(error.SkipZigTest, skipIfFilePermissionsBypassed());
    } else {
        try skipIfFilePermissionsBypassed();
    }
}
