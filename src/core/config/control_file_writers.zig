//! The owners' writers the control-file guard uses to put a file back: the trust file's writer lock
//! (`hooks_host/trust.zig` `lockWriters`) and the settings store's put-back. Each surface that runs agents passes
//! them to `control_files.start`, so the guard itself imports neither (`RULES.md` R1.7, R1.8).

const std = @import("std");
const control_files = @import("../control_files/control_files.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const io_mod = @import("../shared/io.zig");
const settings_store = @import("settings_store.zig");

pub fn writers() control_files.Writers {
    return .{ .lock_fn = lockWriter, .put_back_settings_fn = putBackSettings };
}

/// The lock lives past this call until the guard releases it, so it is kept on the page allocator, not the caller's.
const lock_allocator = std.heap.page_allocator;

fn lockWriter(_: ?*anyopaque, alloc: std.mem.Allocator, item: control_files.Item, path: []const u8) anyerror!?control_files.Lock {
    if (item != .hooks_trust) return null;
    const held = try lock_allocator.create(hooks_host.trust.WriteLock);
    errdefer lock_allocator.destroy(held);
    held.* = try hooks_host.trust.lockWriters(alloc, path, hooks_host.folder_trust.trust_lock_wait_ms);
    return .{ .context = held, .release_fn = releaseWriter };
}

fn releaseWriter(context: ?*anyopaque) void {
    const held: *hooks_host.trust.WriteLock = @ptrCast(@alignCast(context.?));
    held.release();
    lock_allocator.destroy(held);
}

fn putBackSettings(_: ?*anyopaque, alloc: std.mem.Allocator, text: []const u8) anyerror!void {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    try store.putBackGuardedKeys(alloc, text);
}

/// A home folder with `~/.fx/settings.json` holding `settings`, set as `HOME` for the test, with a guard started on it
/// through these writers, as `fx ask` starts one. The caller calls `finish`.
const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    env: std.process.Environ.Map,

    fn start(alloc: std.mem.Allocator, settings: []const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const io = io_mod.getIo();
        try self.tmp.dir.createDirPath(io, "home/.fx");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = settings });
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
