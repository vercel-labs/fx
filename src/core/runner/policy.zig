//! The sandbox policy for one fx home: the parsed `~/.fx/sandbox/config.json`
//! and the placement of each shell command. An app loads one `Policy` and calls
//! `place` for each shell command. This build has no sandbox yet, so a remote
//! placement is refused. This file does I/O, so it is native only: a WASM build
//! must not reference it.
const std = @import("std");
const command_environment = @import("../execution/command_environment.zig");
const config = @import("config.zig");
const decide = @import("decide.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const io_mod = @import("../shared/io.zig");
const no_follow = @import("no_follow.zig");
const profile_paths = @import("../shared/profile_paths.zig");

const Allocator = std.mem.Allocator;

/// The largest config file fx reads.
const max_config_bytes: usize = config.max_bytes;

/// Why `place` refuses.
pub const PlaceError = error{
    SandboxConfigInvalid,
    /// A remote run needs the sandbox, which this build does not have yet.
    RemoteRunnerUnavailable,
    OutOfMemory,
};

/// Where one shell command runs.
pub const Placed = struct {
    placement: command_environment.Placement,
    reason: ?decide.Reason = null,
};

const Loaded = union(enum) {
    /// No config file: every command runs on this machine.
    missing,
    valid: config.Config,
    /// The file could not be read or parsed. The text says why. Every shell
    /// command is refused.
    invalid: []const u8,
};

pub const Policy = struct {
    gpa: Allocator,
    /// Owns every string in this policy.
    arena: std.heap.ArenaAllocator,
    loaded: Loaded = .missing,

    pub fn destroy(self: *Policy) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Where a shell command runs in `workspace_root`. A local command runs here.
    /// A remote command is refused, because this build has no sandbox. The reason
    /// lives in `arena`.
    pub fn place(
        self: *const Policy,
        arena: Allocator,
        workspace_root: []const u8,
        command: []const u8,
        runner: ?decide.Request,
    ) PlaceError!Placed {
        const cfg: config.Config = switch (self.loaded) {
            .missing => .{},
            .valid => |value| value,
            .invalid => return error.SandboxConfigInvalid,
        };
        const decision = decide.decide(&cfg, workspace_root, command, runner);
        if (decision.target.placement == .remote) return error.RemoteRunnerUnavailable;
        return .{ .placement = .local, .reason = try dupeReason(arena, decision.reason) };
    }

    /// The config problem to show when `place` refuses. Empty when there is none.
    pub fn message(self: *const Policy) []const u8 {
        return switch (self.loaded) {
            .invalid => |text| text,
            .missing, .valid => "",
        };
    }
};

fn dupeReason(arena: Allocator, reason: ?decide.Reason) Allocator.Error!?decide.Reason {
    const value = reason orelse return null;
    return switch (value) {
        .rule => |pattern| .{ .rule = try arena.dupe(u8, pattern) },
    };
}

/// Loads the policy for `fx_home`. A missing config is a valid policy that places
/// every command locally. The load starts no process.
pub fn load(alloc: Allocator, fx_home: []const u8, home: []const u8) Allocator.Error!*Policy {
    const self = try alloc.create(Policy);
    errdefer alloc.destroy(self);
    self.* = .{ .gpa = alloc, .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer self.arena.deinit();
    const owned = self.arena.allocator();
    try read(self, owned, fx_home, home);
    return self;
}

/// Loads the policy for this process's fx home, for an app that runs tools. A
/// missing config is a valid policy that places nothing. When the load runs out
/// of memory, this logs it and returns null, so the sandbox switch has no effect.
pub fn loadForProcess(alloc: Allocator) ?*Policy {
    const home = io_mod.homeDir() orelse "";
    const fx_home = (profile_paths.activeRoot(alloc, io_mod.homeDir()) catch |err| return loadFailed(err)) orelse {
        debug_trace.logf("sandbox", "event=policy_skipped reason=no_fx_home effect=sandbox_execution_ignored", .{});
        return null;
    };
    defer alloc.free(fx_home);
    const real_home = realFxHome(alloc, fx_home) catch |err| return loadFailed(err);
    defer alloc.free(real_home);
    return load(alloc, real_home, home) catch |err| return loadFailed(err);
}

/// The fx home with its links resolved. The no-follow opens below refuse a link in any
/// part of the path, and a home can reach fx through one: macOS reaches $TMPDIR through
/// /var, a link to /private/var. A home that does not exist stays as given, so its
/// "not found" answer does not change.
fn realFxHome(alloc: Allocator, fx_home: []const u8) Allocator.Error![]u8 {
    return io_mod.realpathAlloc(alloc, fx_home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.dupe(u8, fx_home),
    };
}

fn loadFailed(err: anyerror) ?*Policy {
    debug_trace.logf("sandbox", "event=policy_load_failed err={s} effect=sandbox_execution_ignored", .{@errorName(err)});
    return null;
}

/// Reads the config. A missing folder or file is a valid policy with no rules.
fn read(self: *Policy, arena: Allocator, fx_home: []const u8, home: []const u8) Allocator.Error!void {
    const zio = io_mod.getIo();
    var home_dir = io_mod.openDirAbsoluteNoFollow(fx_home, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return;
        return invalid(self, arena, "could not open {s}: {f}", .{ fx_home, no_follow.words(fx_home, fx_home, err) });
    };
    defer home_dir.close(zio);
    var home_root: io_mod.VerifiedDir = .{ .dir = home_dir };
    var sandbox = (io_mod.openRealDirIfPresent(&home_root, "sandbox") catch |err| {
        return invalid(self, arena, "could not open {s}/sandbox: {f}", .{ fx_home, error_words.of(err) });
    }) orelse return;
    defer sandbox.close();

    const config_path = try std.Io.Dir.path.join(arena, &.{ fx_home, "sandbox", "config.json" });
    var file = io_mod.openExistingReadOnlyRegularFile(sandbox.dir, "config.json", .follow) catch |err| {
        if (err == error.FileNotFound) return;
        return invalid(self, arena, "could not open {s}: {f}", .{ config_path, error_words.of(err) });
    };
    defer file.close(zio);
    const text = io_mod.readFileToEnd(arena, &file, max_config_bytes + 1) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return invalid(self, arena, "could not read {s} (at most 256 KiB): {f}", .{ config_path, error_words.of(err) });
    };

    var diagnostic: config.Diagnostic = .{};
    const parsed = config.parse(arena, text, home, &diagnostic) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return invalid(self, arena, "{s}: {s}", .{ config_path, diagnostic.message });
    };
    self.loaded = .{ .valid = parsed };
}

fn invalid(self: *Policy, arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!void {
    self.loaded = .{ .invalid = try arena.print(format, args) };
}

const testing = std.testing;

/// Creates `fxhome` under `dir` and returns its absolute path.
fn makeFxHome(alloc: Allocator, dir: std.Io.Dir) ![]u8 {
    try dir.createDirPath(testing.io, "fxhome");
    return io_mod.dirRealpathAlloc(alloc, dir, "fxhome");
}

fn writeConfigFile(dir: std.Io.Dir, text: []const u8) !void {
    try dir.createDirPath(testing.io, "fxhome/sandbox");
    try dir.writeFile(testing.io, .{ .sub_path = "fxhome/sandbox/config.json", .data = text });
}

test "a missing config makes every command local" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const placed = try policy.place(arena.allocator(), "/Users/example/repo", "npm test", null);
    try testing.expectEqual(command_environment.Placement.local, placed.placement);
}

test "a remote run is refused with no placement, and a local rule still runs here" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeConfigFile(tmp.dir, "{\"rules\":[{\"command\":\"zig build*\",\"runner\":\"remote\"},{\"command\":\"ls*\",\"runner\":\"local\"}]}");
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.RemoteRunnerUnavailable, policy.place(arena.allocator(), "/Users/example/repo", "zig build test", null));
    const local = try policy.place(arena.allocator(), "/Users/example/repo", "ls -la", null);
    try testing.expectEqual(command_environment.Placement.local, local.placement);
}

test "an invalid config refuses every command with its diagnostic" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeConfigFile(tmp.dir, "{\"provider\":[\"~/bin/sandbox\"]}");
    const fx_home = try makeFxHome(testing.allocator, tmp.dir);
    defer testing.allocator.free(fx_home);
    const policy = try load(testing.allocator, fx_home, "/Users/example");
    defer policy.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.SandboxConfigInvalid, policy.place(arena.allocator(), "/Users/example/repo", "ls", null));
    try testing.expect(std.mem.find(u8, policy.message(), "provider: unknown key") != null);
}

test "a sandbox config fx can't read says why in words, not by its error's name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const fx_home = try makeFxHome(alloc, tmp.dir);
    defer alloc.free(fx_home);

    // Past the 256 KiB a config may hold.
    const large = try alloc.alloc(u8, max_config_bytes + 1);
    defer alloc.free(large);
    @memset(large, ' ');
    try writeConfigFile(tmp.dir, large);
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not read {s}/sandbox/config.json (at most 256 KiB): the file is too large", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }

    // A folder where the config file goes.
    try tmp.dir.deleteFile(testing.io, "fxhome/sandbox/config.json");
    try tmp.dir.createDirPath(testing.io, "fxhome/sandbox/config.json");
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not open {s}/sandbox/config.json: it is a link, or not the kind of file or folder fx expects", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }
}

test "an fx home that is not a folder or is a link says why in words when the config loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fx_home = try std.Io.Dir.path.join(alloc, &.{ root, "fxhome" });
    defer alloc.free(fx_home);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fxhome", .data = "not a folder" });
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not open {s}: a part of the path is not a folder", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }

    try tmp.dir.deleteFile(testing.io, "fxhome");
    try tmp.dir.createDirPath(testing.io, "elsewhere");
    try tmp.dir.symLink(testing.io, "elsewhere", "fxhome", .{ .is_directory = true });
    {
        const policy = try load(alloc, fx_home, "/Users/example");
        defer policy.destroy();
        const expected = try alloc.print("could not open {s}: it is a link, which fx does not follow", .{fx_home});
        defer alloc.free(expected);
        try testing.expectEqualStrings(expected, policy.message());
    }
}

test "a sandbox config of exactly the 256 KiB a config may hold loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = testing.allocator;
    const fx_home = try makeFxHome(alloc, tmp.dir);
    defer alloc.free(fx_home);
    const head = "{\"grace_ms\":2000}";
    const text = try alloc.alloc(u8, max_config_bytes);
    defer alloc.free(text);
    @memcpy(text[0..head.len], head);
    @memset(text[head.len..], ' ');
    try writeConfigFile(tmp.dir, text);

    const policy = try load(alloc, fx_home, "/Users/example");
    defer policy.destroy();
    try testing.expectEqualStrings("", policy.message());
}
