//! The owners' writer locks the control-file guard takes to put a file back: the trust file's
//! (`hooks_host/trust.zig` `lockWriters`) and the settings store's, the latter only when its lock file is already there
//! (`settings_store.lockIfPresent`). Each surface that runs agents passes them to `control_files.start`, so the guard
//! itself imports neither (`RULES.md` R1.7, R1.8).

const std = @import("std");
const control_files = @import("../control_files/control_files.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const io_mod = @import("../shared/io.zig");
const settings_store = @import("settings_store.zig");

pub fn writers() control_files.Writers {
    return .{ .lock_fn = lockWriter };
}

/// The lock lives past this call until the guard releases it, so it is kept on the page allocator, not the caller's.
const lock_allocator = std.heap.page_allocator;

fn lockWriter(_: ?*anyopaque, alloc: std.mem.Allocator, item: control_files.Item, path: []const u8) anyerror!?control_files.Lock {
    switch (item) {
        .hooks_trust => {
            const held = try lock_allocator.create(hooks_host.trust.WriteLock);
            errdefer lock_allocator.destroy(held);
            held.* = try hooks_host.trust.lockWriters(alloc, path, hooks_host.folder_trust.trust_lock_wait_ms);
            return .{ .context = held, .release_fn = releaseTrustWriter };
        },
        .settings => {
            const folder = std.Io.Dir.path.dirname(path) orelse return null;
            const lock = try settings_store.lockIfPresent(folder) orelse return null;
            const held = lock_allocator.create(io_mod.TimedAdvisoryLock) catch |err| {
                var unheld = lock;
                unheld.release();
                return err;
            };
            held.* = lock;
            return .{ .context = held, .release_fn = releaseSettingsWriter };
        },
        else => return null,
    }
}

fn releaseTrustWriter(context: ?*anyopaque) void {
    const held: *hooks_host.trust.WriteLock = @ptrCast(@alignCast(context.?));
    held.release();
    lock_allocator.destroy(held);
}

fn releaseSettingsWriter(context: ?*anyopaque) void {
    const held: *io_mod.TimedAdvisoryLock = @ptrCast(@alignCast(context.?));
    held.release();
    lock_allocator.destroy(held);
}

/// A home folder with `~/.fx/settings.json` holding `settings`, set as `HOME` for the test, with a guard started on it
/// through these writers, as `fx ask` starts one. The caller calls `finish`.
const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    env: std.process.Environ.Map,

    fn start(alloc: std.mem.Allocator, settings: []const u8) !*TestHome {
        return startWith(alloc, settings, null);
    }

    /// `start`, with `~/.fx/agents/x/profile.json` holding `profile` when it is given; then both files have mode 0640,
    /// a mode fx never writes itself, before the guard starts.
    fn startWith(alloc: std.mem.Allocator, settings: []const u8, profile: ?[]const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const io = io_mod.getIo();
        try self.tmp.dir.createDirPath(io, "home/.fx");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = settings });
        if (profile) |text| {
            try self.tmp.dir.createDirPath(io, "home/.fx/agents/x");
            try self.tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/agents/x/profile.json", .data = text });
            try self.tmp.dir.setFilePermissions(io, "home/.fx/agents/x/profile.json", .fromMode(0o640), .{});
            try self.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o640), .{});
        }
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "home");
        errdefer alloc.free(self.home);
        self.env = std.process.Environ.Map.init(alloc);
        errdefer self.env.deinit();
        try self.env.put("HOME", self.home);
        io_mod.setEnvironMap(&self.env);
        control_files.start(alloc, .ask, writers(), self.home);
        return self;
    }

    fn finish(self: *TestHome, alloc: std.mem.Allocator) void {
        control_files.stop();
        io_mod.resetEnvironForTest();
        self.env.deinit();
        alloc.free(self.home);
        self.tmp.cleanup();
        alloc.destroy(self);
    }

    /// The agent writes `bytes` over settings.json in one step, and the check after the step runs.
    fn agentWrites(self: *TestHome, arena: std.mem.Allocator, bytes: []const u8) !control_files.Outcome {
        control_files.noteAgentStep();
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/settings.json", .data = bytes });
        control_files.noteAgentStepEnd();
        return control_files.check(arena, .after_step);
    }

    fn readSettings(self: *TestHome, buffer: []u8) ![]u8 {
        return self.tmp.dir.readFile(io_mod.getIo(), "home/.fx/settings.json", buffer);
    }
};

test "a settings put-back keeps the person's text: their bytes when only guarded keys changed, else only those keys patched" {
    const alloc = std.testing.allocator;
    const accepted = "{\n    \"theme\": \"dark\",\n    \"experimental\": { \"hooks\": false }\n}\n";
    const home = try TestHome.start(alloc, accepted);
    defer home.finish(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = control_files.check(arena, .turn_start);
    var buffer: [256]u8 = undefined;

    // The agent's `fx config set experimental.hooks true` writes the whole file again in the store's own format.
    const put = try home.agentWrites(arena, "{\n  \"theme\": \"dark\",\n  \"experimental\": {\n    \"hooks\": true\n  }\n}\n");
    try std.testing.expectEqual(@as(usize, 1), put.notices.len);
    try std.testing.expectEqual(control_files.NoticeAction.put_back, put.notices[0].action);
    try std.testing.expectEqualStrings(accepted, try home.readSettings(&buffer));

    // The agent changed an unguarded key too: that change and the agent's spacing stay, and only the guarded value goes
    // back, with the person's own text for it.
    _ = try home.agentWrites(arena, "{\"experimental\":{\"hooks\":true},\"theme\":\"light\"}");
    try std.testing.expectEqualStrings("{\"experimental\":{ \"hooks\": false },\"theme\":\"light\"}", try home.readSettings(&buffer));
}

test "the agent's chmod of settings.json is put back: the person's mode and bytes, with the put-back notice" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    // 000 leaves fx no read and no write bit (tests run without the capability that overrides them); 666 lets others
    // write. The person's mode is one fx never writes itself.
    for ([_]std.Io.File.Permissions{ .fromMode(0o000), .fromMode(0o666) }) |agent_mode| {
        const accepted = "{\"theme\":\"dark\",\"permission_mode\":\"auto\"}";
        const home = try TestHome.start(alloc, accepted);
        defer home.finish(alloc);
        try home.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", .fromMode(0o640), .{});
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        _ = control_files.check(arena, .turn_start);

        control_files.noteAgentStep();
        try home.tmp.dir.setFilePermissions(io, "home/.fx/settings.json", agent_mode, .{});
        control_files.noteAgentStepEnd();
        const put = control_files.check(arena, .after_step);

        const mode_after = (try home.tmp.dir.statFile(io, "home/.fx/settings.json", .{})).permissions.toMode() & 0o777;
        try std.testing.expectEqual(@as(usize, 1), put.notices.len);
        try std.testing.expectEqual(control_files.NoticeAction.put_back, put.notices[0].action);
        try std.testing.expectEqual(@as(@TypeOf(mode_after), 0o640), mode_after);
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(accepted, try home.readSettings(&buffer));
        // Back as the person had it: the next check finds nothing to do.
        try std.testing.expectEqual(@as(usize, 0), control_files.check(arena, .after_step).notices.len);
    }
}

test "the agent's exec bit on settings.json and its chmod 666 of an agent profile are put back, with the put-back notice" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const accepted = "{\"theme\":\"dark\"}";
    const profile = "{\"description\":\"x\",\"tools\":[\"shell\"]}";
    const Case = struct { path: []const u8, mode: std.Io.File.Permissions };
    for ([_]Case{
        .{ .path = "home/.fx/settings.json", .mode = .fromMode(0o751) },
        .{ .path = "home/.fx/agents/x/profile.json", .mode = .fromMode(0o666) },
    }) |case| {
        const home = try TestHome.startWith(alloc, accepted, profile);
        defer home.finish(alloc);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try std.testing.expectEqual(@as(usize, 0), control_files.check(arena, .turn_start).notices.len);

        control_files.noteAgentStep();
        try home.tmp.dir.setFilePermissions(io, case.path, case.mode, .{});
        control_files.noteAgentStepEnd();
        const put = control_files.check(arena, .after_step);

        try std.testing.expectEqual(@as(usize, 1), put.notices.len);
        try std.testing.expectEqual(control_files.NoticeAction.put_back, put.notices[0].action);
        const mode_after = (try home.tmp.dir.statFile(io, case.path, .{})).permissions.toMode() & 0o777;
        try std.testing.expectEqual(@as(@TypeOf(mode_after), 0o640), mode_after);
        try std.testing.expectEqual(@as(usize, 0), control_files.check(arena, .after_step).notices.len);
    }
}

test "a directory the agent puts where settings.json belongs is moved into the held folder, and the person's file comes back" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    const accepted = "{\"theme\":\"dark\"}";
    const home = try TestHome.start(alloc, accepted);
    defer home.finish(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = control_files.check(arena, .turn_start);

    control_files.noteAgentStep();
    try home.tmp.dir.deleteFile(io, "home/.fx/settings.json");
    try home.tmp.dir.createDirPath(io, "home/.fx/settings.json");
    try home.tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json/inside", .data = "agent" });
    control_files.noteAgentStepEnd();
    const put = control_files.check(arena, .after_step);

    try std.testing.expectEqual(@as(usize, 1), put.notices.len);
    try std.testing.expectEqual(control_files.NoticeAction.put_back, put.notices[0].action);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(accepted, try home.readSettings(&buffer));
    // The held copy is the agent's directory, with what it held.
    var held = try std.Io.Dir.cwd().openDir(io, put.notices[0].held_copy.?, .{});
    defer held.close(io);
    try std.testing.expectEqualStrings("agent", try held.readFile(io, "inside", &buffer));
}

test "a settings put-back makes no file of the settings store's: no settings.lock and no backup" {
    const alloc = std.testing.allocator;
    const accepted = "{\"theme\":\"dark\"}";
    const home = try TestHome.start(alloc, accepted);
    defer home.finish(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = control_files.check(arena, .turn_start);
    const put = try home.agentWrites(arena, "{\"permission_mode\":\"full-access\",\"theme\":\"dark\"}");
    try std.testing.expectEqual(control_files.NoticeAction.put_back, put.notices[0].action);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings(accepted, try home.readSettings(&buffer));
    const io = io_mod.getIo();
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(io, "home/.fx/settings.lock", .{}));
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(io, "home/.fx/backups", .{}));
}

test "a settings put-back waits on the store's writer lock only when settings.lock already exists" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const settings = try std.Io.Dir.path.join(alloc, &.{ root, "settings.json" });
    defer alloc.free(settings);
    const lock_fn = writers().lock_fn.?;

    try std.testing.expect(try lock_fn(null, alloc, .settings, settings) == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "settings.lock", .{}));

    const made = try tmp.dir.createFile(io, "settings.lock", .{ .permissions = .fromMode(0o600) });
    made.close(io);
    const held = (try lock_fn(null, alloc, .settings, settings)) orelse return error.TestExpectedLock;
    var other = try tmp.dir.openFile(io, "settings.lock", .{ .mode = .read_write });
    defer other.close(io);
    try std.testing.expect(!try other.tryLock(io, .exclusive));
    held.release();
    try std.testing.expect(try other.tryLock(io, .exclusive));
    other.unlock(io);
}
