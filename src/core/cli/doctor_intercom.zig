//! Native-only `fx doctor sessions` check for Intercom state.
//!
//! Kept outside `doctor_runtime.zig` so `libfx` (which reaches `doctor_runtime`
//! via `output_contracts.zig`) never imports `src/core/intercom/`.

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const experiments = @import("../config/experiments.zig");
const intercom = @import("../intercom/intercom.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const doctor_areas = @import("doctor_areas.zig");
const doctor_runtime = @import("doctor_runtime.zig");

const Allocator = std.mem.Allocator;
const Area = doctor_areas.Area;
const Check = doctor_runtime.Check;
const CheckStatus = doctor_runtime.CheckStatus;

pub fn append(checks: *std.ArrayList(Check), alloc: Allocator, repair: bool) anyerror!void {
    if (comptime !experiment_build.native or !intercom.supported) return;
    if (!experiments.on(.walkie_talkie)) return;
    try appendIntercomCheck(checks, alloc, repair);
}

fn appendIntercomCheck(checks: *std.ArrayList(Check), alloc: Allocator, repair: bool) !void {
    const fx_home = (try profile_paths.activeRoot(alloc, io_mod.homeDir())) orelse return;
    defer alloc.free(fx_home);
    var scope_buf: [intercom.max_scope_bytes]u8 = undefined;
    const local_scope = intercom.scopeId(&scope_buf) orelse {
        try checks.append(alloc, .{
            .name = .intercom,
            .status = .warn,
            .detail = "could not determine local intercom scope",
            .fix = Area.again(.sessions),
        });
        return;
    };
    var host_buf: [intercom.max_host_bytes]u8 = undefined;
    const local_host = intercom.hostName(&host_buf);
    const io = io_mod.getIo();
    const report = intercom.auditOrRepair(io, fx_home, local_scope, local_host, repair);
    if (repair) {
        const remaining = intercom.auditOrRepair(io, fx_home, local_scope, local_host, false);
        try appendIntercomReport(checks, alloc, remaining, report.removed_contacts, report.removed_orphans, true);
    } else {
        try appendIntercomReport(checks, alloc, report, 0, 0, false);
    }
}

fn appendIntercomReport(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    report: intercom.DoctorReport,
    removed_contacts: usize,
    removed_orphans: usize,
    repaired: bool,
) Allocator.Error!void {
    const status: CheckStatus = if (report.bad_permissions > 0)
        .fail
    else if (report.oversized_socket_path or report.stale_contacts > 0 or report.orphan_spool_files > 0)
        .warn
    else
        .ok;

    if (status == .ok and (!repaired or (removed_contacts == 0 and removed_orphans == 0))) {
        try checks.append(alloc, .{ .name = .intercom, .status = .ok, .detail = "intercom ready" });
        return;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    const w = &out.writer;
    const sep = ", ";
    var wrote = false;
    var wrote_removed = false;

    if (repaired and (removed_contacts > 0 or removed_orphans > 0)) {
        if (removed_contacts > 0) {
            fmt_rt.print(w, "removed {d} stale contact(s)", .{removed_contacts}) catch return error.OutOfMemory;
            wrote = true;
        }
        if (removed_orphans > 0) {
            w.writeAll(if (wrote) sep else "removed ") catch return error.OutOfMemory;
            fmt_rt.print(w, "{d} orphan spool file(s)", .{removed_orphans}) catch return error.OutOfMemory;
            wrote = true;
        }
        wrote_removed = true;
    }
    if (wrote_removed and status != .ok) {
        w.writeAll("; remaining: ") catch return error.OutOfMemory;
        wrote = false;
    }
    if (report.bad_permissions > 0) {
        if (wrote) w.writeAll(sep) catch return error.OutOfMemory;
        fmt_rt.print(w, "{d} intercom director{s} accessible by group/other or symlinked", .{
            report.bad_permissions,
            if (report.bad_permissions == 1) "y is" else "ies are",
        }) catch return error.OutOfMemory;
        wrote = true;
    }
    if (report.stale_contacts > 0) {
        if (wrote) w.writeAll(sep) catch return error.OutOfMemory;
        fmt_rt.print(w, "{d} stale contact(s)", .{report.stale_contacts}) catch return error.OutOfMemory;
        wrote = true;
    }
    if (report.orphan_spool_files > 0) {
        if (wrote) w.writeAll(sep) catch return error.OutOfMemory;
        fmt_rt.print(w, "{d} orphan spool file(s)", .{report.orphan_spool_files}) catch return error.OutOfMemory;
        wrote = true;
    }
    if (report.oversized_socket_path) {
        if (wrote) w.writeAll(sep) catch return error.OutOfMemory;
        fmt_rt.print(w, "doorbell socket path exceeds {d} bytes", .{intercom.max_doorbell_bytes}) catch return error.OutOfMemory;
    }

    const detail = try out.toOwnedSlice();
    if (report.bad_permissions > 0) {
        const fix = profile_paths.displayText(
            "remove symlinks and make ~/.fx and ~/.fx/intercom private with chmod go-rwx ~/.fx && chmod -R go-rwx ~/.fx/intercom, then " ++ Area.again(.sessions),
        );
        try doctor_runtime.appendCheckOwnedStaticFix(checks, alloc, .intercom, status, detail, fix);
    } else if (report.stale_contacts > 0 or report.orphan_spool_files > 0) {
        const fix = if (repaired)
            profile_paths.displayText("check permissions in ~/.fx/intercom and close active holders, then run " ++ Area.command(.sessions) ++ " --fix again")
        else
            Area.command(.sessions) ++ " --fix";
        try doctor_runtime.appendCheckOwnedStaticFix(checks, alloc, .intercom, status, detail, fix);
    } else if (report.oversized_socket_path) {
        const fix = "set a shorter FX_HOME path so doorbell sockets fit within the Unix socket limit, then " ++ Area.again(.sessions);
        try doctor_runtime.appendCheckOwnedStaticFix(checks, alloc, .intercom, status, detail, fix);
    } else {
        try doctor_runtime.appendCheckOwnedFix(checks, alloc, .intercom, status, detail, null);
    }
}

const checks_oom_allocator = @import("../shared/testing_allocator.zig").no_resize;

fn releaseChecks(alloc: Allocator, checks: *std.ArrayList(Check)) void {
    for (checks.items) |*entry| entry.deinit(alloc);
    checks.deinit(alloc);
}

fn checkIntercomReports(alloc: Allocator) !void {
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);

    try appendIntercomReport(&checks, alloc, .{}, 0, 0, false);
    try appendIntercomReport(&checks, alloc, .{ .stale_contacts = 1, .orphan_spool_files = 2 }, 0, 0, false);
    try appendIntercomReport(&checks, alloc, .{ .oversized_socket_path = true }, 0, 0, false);
    try appendIntercomReport(&checks, alloc, .{ .bad_permissions = 1, .stale_contacts = 1, .oversized_socket_path = true }, 0, 0, false);
    try appendIntercomReport(&checks, alloc, .{}, 1, 2, true);
    try appendIntercomReport(&checks, alloc, .{ .orphan_spool_files = 1 }, 1, 0, true);

    try std.testing.expectEqual(@as(usize, 6), checks.items.len);
    for (checks.items) |entry| {
        try std.testing.expect(entry.name == .intercom);
        try std.testing.expectEqual(Area.sessions, entry.name.area());
    }

    try std.testing.expectEqual(CheckStatus.ok, checks.items[0].status);
    try std.testing.expectEqualStrings("intercom ready", checks.items[0].detail);
    try std.testing.expectEqual(@as(?[]const u8, null), checks.items[0].fix);

    try std.testing.expectEqual(CheckStatus.warn, checks.items[1].status);
    try std.testing.expectEqualStrings("1 stale contact(s), 2 orphan spool file(s)", checks.items[1].detail);
    try std.testing.expectEqualStrings(Area.command(.sessions) ++ " --fix", checks.items[1].fix.?);

    try std.testing.expectEqual(CheckStatus.warn, checks.items[2].status);
    try std.testing.expect(std.mem.find(u8, checks.items[2].detail, "103 bytes") != null);
    try std.testing.expect(std.mem.find(u8, checks.items[2].fix.?, Area.again(.sessions)) != null);

    try std.testing.expectEqual(CheckStatus.fail, checks.items[3].status);
    try std.testing.expect(std.mem.find(u8, checks.items[3].detail, "1 intercom directory is accessible by group/other or symlinked") != null);
    try std.testing.expect(std.mem.find(u8, checks.items[3].fix.?, Area.again(.sessions)) != null);

    try std.testing.expectEqual(CheckStatus.ok, checks.items[4].status);
    try std.testing.expectEqualStrings("removed 1 stale contact(s), 2 orphan spool file(s)", checks.items[4].detail);
    try std.testing.expectEqual(@as(?[]const u8, null), checks.items[4].fix);

    try std.testing.expectEqual(CheckStatus.warn, checks.items[5].status);
    try std.testing.expectEqualStrings("removed 1 stale contact(s); remaining: 1 orphan spool file(s)", checks.items[5].detail);
    try std.testing.expect(std.mem.find(u8, checks.items[5].fix.?, Area.command(.sessions) ++ " --fix") != null);
}

test "doctor intercom report mapping preserves statuses, commands, and frees on OOM" {
    try std.testing.checkAllAllocationFailures(checks_oom_allocator, checkIntercomReports, .{});
}

test "doctor sessions omits intercom when walkie_talkie is off and reports ok/fail when on" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const previous = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.walkie_talkie, previous);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();

    experiments.forceForTest(.walkie_talkie, false);
    {
        var checks: std.ArrayList(Check) = .empty;
        defer releaseChecks(alloc, &checks);
        try doctor_runtime.appendStateChecks(&checks, alloc, .{ .intercom_check = append });
        for (checks.items) |entry| try std.testing.expect(entry.name != .intercom);
    }

    experiments.forceForTest(.walkie_talkie, true);
    {
        var checks: std.ArrayList(Check) = .empty;
        defer releaseChecks(alloc, &checks);
        try doctor_runtime.appendStateChecks(&checks, alloc, .{ .intercom_check = append });
        var found: ?Check = null;
        for (checks.items) |entry| if (entry.name == .intercom) {
            found = entry;
        };
        const check = found orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(Area.sessions, check.name.area());
        try std.testing.expectEqual(CheckStatus.ok, check.status);
        try std.testing.expectEqualStrings("intercom ready", check.detail);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".fx/intercom", .{ .follow_symlinks = false }));
    }

    try tmp.dir.createDirPath(io, ".fx/intercom");
    const fx_dir = try tmp.dir.openDir(io, ".fx", .{ .iterate = true });
    defer fx_dir.close(io);
    const ic_dir = try fx_dir.openDir(io, "intercom", .{ .iterate = true });
    defer {
        ic_dir.setPermissions(io, .fromMode(0o700)) catch {
            // Restore mode so tmpDir cleanup succeeds.
        };
        ic_dir.close(io);
    }
    try ic_dir.setPermissions(io, .fromMode(0o775));
    {
        var checks: std.ArrayList(Check) = .empty;
        defer releaseChecks(alloc, &checks);
        try doctor_runtime.appendStateChecks(&checks, alloc, .{ .orphans = .count, .intercom_check = append });
        var found: ?Check = null;
        for (checks.items) |entry| if (entry.name == .intercom) {
            found = entry;
        };
        const check = found orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(CheckStatus.fail, check.status);
        try std.testing.expect(std.mem.find(u8, check.fix.?, Area.command(.sessions)) != null);
    }
}

test "doctor sessions skips intercom repair and preserves stale contacts when halted" {
    if (comptime !experiment_build.native or !intercom.supported) return error.SkipZigTest;
    var scope_buf: [intercom.max_scope_bytes]u8 = undefined;
    const local_scope = intercom.scopeId(&scope_buf) orelse return error.SkipZigTest;
    var host_buf: [intercom.max_host_bytes]u8 = undefined;
    const local_host = intercom.hostName(&host_buf);

    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const previous = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.walkie_talkie, previous);
    experiments.forceForTest(.walkie_talkie, true);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, ".fx", .fromMode(0o700));
    const fx_dir = try tmp.dir.openDir(io, ".fx", .{ .iterate = true });
    defer fx_dir.close(io);
    const scope_dirs = try intercom.openScopeFolder(io, fx_dir, local_scope);
    defer scope_dirs.close(io);

    var stale = try intercom.Offer.take(io, scope_dirs.scope, "stale-halt");
    try stale.write(io, scope_dirs.scope, .{ .id = "stale-halt", .title = "Stale", .folder = "/Users/example/api", .mode = "auto", .state = .idle, .activity_ms = 1, .pid = 10, .started_ms = 1, .host = local_host });
    var stem_buf: [intercom.stem_buffer_bytes]u8 = undefined;
    const stem = stale.stem(&stem_buf);
    var json_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    var lock_buf: [intercom.stem_buffer_bytes + 5]u8 = undefined;
    const json_name = try std.mem.print(&json_buf, "{s}.json", .{stem});
    const lock_name = try std.mem.print(&lock_buf, "{s}.lock", .{stem});
    stale.lock.close(io);

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    try environ.put("HOME", home);
    io_mod.setEnvironMap(&environ);
    defer io_mod.resetEnvironForTest();
    profile_paths.resetFxHomeForTest();
    defer profile_paths.resetFxHomeForTest();

    const Halt = struct {
        fn requested(_: *anyopaque) bool {
            return true;
        }
    };
    var token: u8 = 0;
    var checks: std.ArrayList(Check) = .empty;
    defer releaseChecks(alloc, &checks);
    try doctor_runtime.appendStateChecks(&checks, alloc, .{
        .orphans = .remove,
        .halt = .{ .context = &token, .requested = Halt.requested },
        .intercom_check = append,
    });
    for (checks.items) |entry| try std.testing.expect(entry.name != .intercom);
    _ = try scope_dirs.scope.statFile(io, json_name, .{});
    _ = try scope_dirs.scope.statFile(io, lock_name, .{});
}
