//! Binds an ACP session to the workspace its client names in `cwd`.
//!
//! The server's workspace starts as the directory `fx acp` was launched in.
//! `session/new`, `session/load`, and `session/resume` may name a different
//! absolute directory; that session then uses it for file access, shell
//! commands, project instructions, project skills, project MCP servers, and
//! its session record. The provider, credentials, and permission policy stay
//! as resolved at `initialize`; the session's model follows that
//! directory's settings (`session_pair.zig`).
//!
//! In dev builds the same requests may name `additionalDirectories`. They
//! join the session's additional workspace directories, after the saved and
//! launch ones, for that request's session only: a later request without
//! them drops them.

const std = @import("std");
const experiment_build = @import("../core/config/experiment_build.zig");
const server = @import("server.zig");
const host_target = @import("../core/hosts/target.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");

const Allocator = std.mem.Allocator;

const PrepareError = Allocator.Error || error{
    InvalidParams,
    InvalidCwd,
    CwdNotAbsolute,
    /// `cwd` names nothing, or a file: it names no folder, so a restore of a
    /// saved session opens in the folder `fx acp` started in instead (D112).
    CwdMissing,
    CwdUnavailable,
    WorkspaceSettingsUnavailable,
    InvalidAdditionalDirectories,
    AdditionalDirectoryUnavailable,
    TooManyAdditionalDirectories,
};

/// Whether fx reads ACP's `additionalDirectories`. Dev builds only (RULES H4).
const additional_directories_included = experiment_build.native and !host_target.is_wasm;

/// Whether this server takes `additionalDirectories` from its client.
pub fn acceptsAdditionalDirectories(state: *const server.ServerState) bool {
    if (comptime !additional_directories_included) return false;
    return !state.cfg.minimalKernel() and state.cfg.workspace_root_override == null;
}

/// A staged workspace for one session. Nothing on the server changes until
/// `commit`, so a rejected request leaves the active session untouched.
pub const Binding = struct {
    root: []u8,
    access: workspace_access.WorkspaceAccess,
    /// Whether `access` holds directories the request named.
    requested: bool = false,

    pub fn deinit(self: *Binding, alloc: Allocator) void {
        alloc.free(self.root);
        self.access.deinit(alloc);
        self.* = undefined;
    }
};

pub fn prepareErrorMessage(err: PrepareError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.InvalidParams => "Invalid params",
        error.InvalidCwd => "cwd must be a string",
        error.CwdNotAbsolute => "cwd must be an absolute path",
        error.CwdMissing, error.CwdUnavailable => "cwd must name an existing directory",
        error.WorkspaceSettingsUnavailable => "Workspace settings for cwd could not be loaded",
        error.InvalidAdditionalDirectories => if (comptime additional_directories_included) "additionalDirectories must be an array of absolute paths" else "Invalid params",
        error.AdditionalDirectoryUnavailable => if (comptime additional_directories_included) "each additionalDirectories entry must name an existing directory" else "Invalid params",
        error.TooManyAdditionalDirectories => if (comptime additional_directories_included) std.fmt.comptimePrint("a session takes at most {d} additional directories", .{workspace_access.max_additional_directories}) else "Invalid params",
    };
}

/// The `additionalDirectories` of a request's params: none when absent.
/// The paths borrow from `params`; the caller frees the slice.
fn parseAdditionalDirectories(alloc: Allocator, params: std.json.Value) PrepareError![]const []const u8 {
    if (comptime !additional_directories_included) return &.{};
    if (params != .object) return &.{};
    const value = params.object.get("additionalDirectories") orelse return &.{};
    if (value != .array) return error.InvalidAdditionalDirectories;
    for (value.array.items) |item| {
        if (item != .string or !std.Io.Dir.path.isAbsolute(item.string)) return error.InvalidAdditionalDirectories;
    }
    if (value.array.items.len == 0) return &.{};
    const paths = try alloc.alloc([]const u8, value.array.items.len);
    for (value.array.items, paths) |item, *path| path.* = item.string;
    return paths;
}

/// Stages the workspace named by `cwd` and `additionalDirectories`. Returns
/// null when that is the current workspace, or the host pins the workspace
/// root.
pub fn prepare(state: *const server.ServerState, alloc: Allocator, params_raw: ?[]const u8) PrepareError!?Binding {
    if (state.cfg.minimalKernel() or state.cfg.workspace_root_override != null) return null;
    const raw = params_raw orelse return stage(state, alloc, state.workspace_root, &.{});
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidParams;
    // Before `cwd` resolves, so a restore whose `cwd` is gone refuses a bad list too.
    const requested = try parseAdditionalDirectories(alloc, parsed.value);
    defer alloc.free(requested);
    const cwd = parsed.value.object.get("cwd") orelse .null;
    if (cwd == .null) return stage(state, alloc, state.workspace_root, requested);
    if (cwd != .string) return error.InvalidCwd;
    if (!std.Io.Dir.path.isAbsolute(cwd.string)) return error.CwdNotAbsolute;

    const root = io_mod.realpathAlloc(alloc, cwd.string) catch |err| return cwdFailure(err);
    defer alloc.free(root);
    if (!std.mem.eql(u8, root, state.workspace_root)) {
        var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root, .{}) catch |err| return cwdFailure(err);
        dir.close(io_mod.getIo());
    }
    return stage(state, alloc, root, requested);
}

/// Stages `root` with the `requested` directories. Null when the server
/// already works in that workspace.
fn stage(state: *const server.ServerState, alloc: Allocator, root: []const u8, requested: []const []const u8) PrepareError!?Binding {
    const same_root = std.mem.eql(u8, root, state.workspace_root);
    if (same_root and requested.len == 0 and !state.requested_directories_bound) return null;
    var access = try loadAccess(state, alloc, root);
    errdefer access.deinit(alloc);
    if (comptime additional_directories_included) {
        access.addRequested(alloc, root, requested) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooManyDirectories => error.TooManyAdditionalDirectories,
            else => error.AdditionalDirectoryUnavailable,
        };
        if (same_root and access.eql(&state.workspace_access)) {
            access.deinit(alloc);
            return null;
        }
    }
    return .{ .root = try alloc.dupe(u8, root), .access = access, .requested = requested.len > 0 };
}

/// Stages the folder `fx acp` started in, for a restore whose `cwd` names no
/// folder, whatever folder an earlier session bound (D112), with the
/// `additionalDirectories` of `params`. Returns null when the server works
/// there already. A launch folder that is gone, or that fx cannot open, is
/// no place to open the session, so the restore is refused for its `cwd`,
/// as before D112.
pub fn prepareLaunchFolder(state: *const server.ServerState, alloc: Allocator, params: std.json.Value) PrepareError!?Binding {
    const launch_root = state.launch_workspace_root;
    if (launch_root.len == 0) return error.CwdMissing;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), launch_root, .{}) catch |err| return cwdFailure(err);
    dir.close(io_mod.getIo());
    const requested = try parseAdditionalDirectories(alloc, params);
    defer alloc.free(requested);
    return stage(state, alloc, launch_root, requested);
}

/// Why `cwd` cannot be the session's folder: it names nothing or a file, so
/// no folder, or it names one fx cannot read, which stays an error.
fn cwdFailure(err: anyerror) PrepareError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.NotDir => error.CwdMissing,
        else => error.CwdUnavailable,
    };
}

test "a cwd that names nothing or a file names no folder, and one fx cannot read stays unavailable (D112)" {
    try std.testing.expect(cwdFailure(error.FileNotFound) == error.CwdMissing);
    try std.testing.expect(cwdFailure(error.NotDir) == error.CwdMissing);
    try std.testing.expect(cwdFailure(error.AccessDenied) == error.CwdUnavailable);
    try std.testing.expect(cwdFailure(error.SymLinkLoop) == error.CwdUnavailable);
    try std.testing.expect(cwdFailure(error.OutOfMemory) == error.OutOfMemory);
    // session/new still refuses either with the message it always had.
    try std.testing.expectEqualStrings(prepareErrorMessage(error.CwdUnavailable), prepareErrorMessage(error.CwdMissing));
}

/// Saved directories come from the profile entry for the new root; command
/// line directories and suppression apply to every session.
fn loadAccess(state: *const server.ServerState, alloc: Allocator, root: []const u8) PrepareError!workspace_access.WorkspaceAccess {
    // Only the saved directories are read here, so the default provider is
    // not picked, and a stale one does not refuse the workspace.
    var detailed = config_runtime.loadMergedSettingsDetailedFor(alloc, state.cfg.home_override orelse io_mod.homeDir(), root, .chosen_by_caller) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "session workspace settings unavailable err={t}", .{err});
            return error.WorkspaceSettingsUnavailable;
        },
    };
    defer detailed.deinit(alloc);
    const saved: []const []const u8 = if (detailed.additional_directory_sources) |paths| paths else &.{};
    return workspace_access.WorkspaceAccess.init(
        alloc,
        root,
        saved,
        state.cfg.additional_directories,
        state.cfg.saved_directories_suppressed,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "session workspace access unavailable err={t}", .{err});
            return error.CwdUnavailable;
        },
    };
}

/// Installs a staged workspace and leaves `binding` empty, so its owner may
/// still call `deinit`. The previous session must already be released
/// because it borrows the server's workspace root. The new root's skills
/// load beside the request loop, and the session's first prompt waits for
/// them; a failure to start that load leaves the server unchanged.
pub fn commit(state: *server.ServerState, binding: *Binding) !void {
    std.debug.assert(state.active_session == null);
    if (comptime !host_target.is_wasm) try server.startSkillsLoadFor(state, binding.root, binding.access.entries);
    debug_trace.logf("acp", "session workspace rebound bytes={d}", .{binding.root.len});
    if (state.workspace_root.len > 0) state.alloc.free(state.workspace_root);
    state.workspace_root = binding.root;
    binding.root = &.{};
    if (comptime experiment_build.included and !host_target.is_wasm) {
        if (state.user_hooks) |*rt| rt.setWorkspace(state.workspace_root) catch |err| {
            debug_trace.logf("hooks", "could not move hooks to the new workspace: {t}", .{err});
        };
    }
    state.workspace_access.deinit(state.alloc);
    state.workspace_access = binding.access;
    binding.access = .{};
    state.requested_directories_bound = binding.requested;
    state.context_snapshot.deinit(state.alloc);
    state.context_snapshot = .{};
}

fn parseForTest(alloc: Allocator, text: []const u8) !usize {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const paths = try parseAdditionalDirectories(alloc, parsed.value);
    defer alloc.free(paths);
    return paths.len;
}

test "additionalDirectories parses a list of absolute paths and refuses anything else" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), try parseForTest(alloc, "{}"));
    try std.testing.expectEqual(@as(usize, 0), try parseForTest(alloc, "{\"additionalDirectories\":[]}"));
    try std.testing.expectEqual(@as(usize, 2), try parseForTest(alloc, "{\"additionalDirectories\":[\"/a\",\"/b c\"]}"));
    for ([_][]const u8{ "null", "\"/a\"", "{}", "1", "true", "[\"\"]", "[\"a/b\"]", "[\"~/a\"]", "[1]", "[null]", "[[\"/a\"]]", "[\"/a\",\"b\"]" }) |value| {
        var buffer: [64]u8 = undefined;
        const text = try std.mem.print(&buffer, "{{\"additionalDirectories\":{s}}}", .{value});
        try std.testing.expectError(error.InvalidAdditionalDirectories, parseForTest(alloc, text));
    }
}

test "additionalDirectories keeps every path in order, and one bad entry refuses the list, over random lists" {
    var prng = std.Random.DefaultPrng.init(0x5eed_add);
    const random = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad = [_]std.json.Value{ .null, .{ .integer = 3 }, .{ .bool = false }, .{ .string = "" }, .{ .string = "rel" }, .{ .string = "./rel" } };
    for (0..500) |_| {
        var list: std.json.Array = .init(arena);
        for (0..random.uintAtMost(usize, 20)) |index| try list.append(.{ .string = try arena.print("/dir{d}", .{index}) });
        var params: std.json.Value = .{ .object = .empty };
        try params.object.put(arena, "additionalDirectories", .{ .array = list });
        const paths = try parseAdditionalDirectories(arena, params);
        try std.testing.expectEqual(list.items.len, paths.len);
        for (list.items, paths) |item, path| try std.testing.expectEqualStrings(item.string, path);
        if (list.items.len == 0) continue;
        list.items[random.uintLessThan(usize, list.items.len)] = bad[random.uintLessThan(usize, bad.len)];
        try std.testing.expectError(error.InvalidAdditionalDirectories, parseAdditionalDirectories(arena, params));
    }
}

const additional_directories_buffer_bytes = 4096;

fn fuzzAdditionalDirectories(_: void, smith: *std.testing.Smith) !void {
    var buffer: [additional_directories_buffer_bytes]u8 = undefined;
    const alloc = std.testing.allocator;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, buffer[0..smith.slice(&buffer)], .{}) catch return;
    defer parsed.deinit();
    const paths = parseAdditionalDirectories(alloc, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    alloc.free(paths);
}

test "ACP additionalDirectories parse or are refused on fuzzed request bytes" {
    try std.testing.fuzz({}, fuzzAdditionalDirectories, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "[]",
            "{\"additionalDirectories\":[]}",
            "{\"cwd\":\"/w\",\"additionalDirectories\":[\"/a\",\"/b/c\"],\"mcpServers\":[]}",
            "{\"additionalDirectories\":null}",
            "{\"additionalDirectories\":\"/a\"}",
            "{\"additionalDirectories\":[\"\"]}",
            "{\"additionalDirectories\":[\"relative\"]}",
            "{\"additionalDirectories\":[\"/a\",7,null]}",
            "{\"additionalDirectories\":[\"/a\\u0000b\"]}",
        }) ++ @import("fuzz_corpus").acp_additional_directories.*),
    });
}

test "every saved input of the acp_additional_directories fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").acp_additional_directories, additional_directories_buffer_bytes);
}
