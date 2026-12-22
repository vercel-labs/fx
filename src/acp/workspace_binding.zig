//! Binds an ACP session to the workspace its client names in `cwd`.
//!
//! The server's workspace starts as the directory `fx acp` was launched in.
//! `session/new`, `session/load`, and `session/resume` may name a different
//! absolute directory; that session then uses it for file access, shell
//! commands, project instructions, project skills, project MCP servers, and
//! its session record. The provider, credentials, and permission policy stay
//! as resolved at `initialize`; the session's model follows that
//! directory's settings (`session_pair.zig`).

const std = @import("std");
const experiment_build = @import("../core/config/experiment_build.zig");
const server = @import("server.zig");
const host_target = @import("../core/hosts/target.zig");
const has_user_hooks = experiment_build.native and !host_target.is_wasm;
const config_runtime = @import("../core/config/config_runtime.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");

const Allocator = std.mem.Allocator;

pub const PrepareError = Allocator.Error || error{
    InvalidParams,
    InvalidCwd,
    CwdNotAbsolute,
    /// `cwd` names nothing, or a file: it names no folder, so a restore of a
    /// saved session opens in the folder `fx acp` started in instead (D112).
    CwdMissing,
    CwdUnavailable,
    WorkspaceSettingsUnavailable,
    UnsupportedIsolationSetting,
};

/// A staged workspace for one session. Nothing on the server changes until
/// `commit`, so a rejected request leaves the active session untouched.
pub const Binding = struct {
    root: []u8,
    access: workspace_access.WorkspaceAccess,
    hooks_enabled: bool = false,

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
        error.UnsupportedIsolationSetting => "Stable fx cannot apply hooks, sandbox_execution, or remove_env_secrets for cwd. Use the dev build to keep these settings active.",
    };
}

/// Stages the workspace named by `cwd`. Returns null when `cwd` is absent,
/// names the current workspace, or the host pins the workspace root.
pub fn prepare(state: *const server.ServerState, alloc: Allocator, params_raw: ?[]const u8) PrepareError!?Binding {
    if (state.cfg.minimalKernel() or state.cfg.workspace_root_override != null) return null;
    const raw = params_raw orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidParams;
    const cwd = parsed.value.object.get("cwd") orelse return null;
    if (cwd == .null) return null;
    if (cwd != .string) return error.InvalidCwd;
    if (!std.Io.Dir.path.isAbsolute(cwd.string)) return error.CwdNotAbsolute;

    const root = io_mod.realpathAlloc(alloc, cwd.string) catch |err| return cwdFailure(err);
    var root_owned = true;
    defer if (root_owned) alloc.free(root);
    if (std.mem.eql(u8, root, state.workspace_root)) return null;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root, .{}) catch |err| return cwdFailure(err);
    dir.close(io_mod.getIo());

    const loaded = try loadAccess(state, alloc, root);
    root_owned = false;
    return .{ .root = root, .access = loaded.access, .hooks_enabled = loaded.hooks_enabled };
}

/// Stages the folder `fx acp` started in, for a restore whose `cwd` names no
/// folder, whatever folder an earlier session bound (D112). Returns null when
/// the server works there already. A launch folder that is gone, or that fx
/// cannot open, is no place to open the session, so the restore is refused
/// for its `cwd`, as before D112.
pub fn prepareLaunchFolder(state: *const server.ServerState, alloc: Allocator) PrepareError!?Binding {
    const launch_root = state.launch_workspace_root;
    if (launch_root.len == 0) return error.CwdMissing;
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), launch_root, .{}) catch |err| return cwdFailure(err);
    dir.close(io_mod.getIo());
    if (std.mem.eql(u8, launch_root, state.workspace_root)) return null;
    const root = try alloc.dupe(u8, launch_root);
    errdefer alloc.free(root);
    const loaded = try loadAccess(state, alloc, root);
    return .{ .root = root, .access = loaded.access, .hooks_enabled = loaded.hooks_enabled };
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

const LoadedAccess = struct {
    access: workspace_access.WorkspaceAccess,
    hooks_enabled: bool,
};

/// Saved directories come from the profile entry for the new root; command
/// line directories and suppression apply to every session.
fn loadAccess(state: *const server.ServerState, alloc: Allocator, root: []const u8) PrepareError!LoadedAccess {
    // Only the saved directories are read here, so the default provider is
    // not picked, and a stale one does not refuse the workspace.
    var detailed = config_runtime.loadMergedSettingsDetailedFor(alloc, state.cfg.home_override orelse io_mod.homeDir(), root, .chosen_by_caller) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "session workspace settings unavailable err={s}", .{@errorName(err)});
            return error.WorkspaceSettingsUnavailable;
        },
    };
    defer detailed.deinit(alloc);
    if (comptime !experiment_build.included) {
        if (detailed.unsupported_isolation.any()) {
            debug_trace.logf("acp", "session workspace rejected reason=unsupported_isolation_setting", .{});
            return error.UnsupportedIsolationSetting;
        }
    }
    const hooks_enabled = if (comptime has_user_hooks)
        (detailed.settings.experimental_hooks orelse false) and !state.cfg.minimalKernel()
    else
        false;
    const saved: []const []const u8 = if (detailed.additional_directory_sources) |paths| paths else &.{};
    const access = workspace_access.WorkspaceAccess.init(
        alloc,
        root,
        saved,
        state.cfg.additional_directories,
        state.cfg.saved_directories_suppressed,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "session workspace access unavailable err={s}", .{@errorName(err)});
            return error.CwdUnavailable;
        },
    };
    return .{ .access = access, .hooks_enabled = hooks_enabled };
}

/// Installs a staged workspace and leaves `binding` empty, so its owner may
/// still call `deinit`. The previous session must already be released
/// because it borrows the server's workspace root. The new root's skills
/// load beside the request loop, and the session's first prompt waits for
/// them; a failure to start that load or update user hooks leaves the server
/// unchanged.
pub fn commit(state: *server.ServerState, binding: *Binding) !void {
    std.debug.assert(state.active_session == null);
    if (comptime has_user_hooks) {
        if (state.user_hooks) |rt| {
            const was_enabled = rt.isEnabled();
            try rt.setWorkspace(binding.root);
            rt.setEnabled(binding.hooks_enabled);
            server.startSkillsLoad(state, binding.root) catch |err| {
                rt.setEnabled(was_enabled);
                rt.setWorkspace(state.workspace_root) catch |restore_err| {
                    debug_trace.logf("acp", "failed to restore hooks workspace after skills load error err={s}", .{@errorName(restore_err)});
                };
                return err;
            };
        } else {
            try server.startSkillsLoad(state, binding.root);
        }
    } else if (comptime !host_target.is_wasm) {
        try server.startSkillsLoad(state, binding.root);
    }
    debug_trace.logf("acp", "session workspace rebound bytes={d}", .{binding.root.len});
    if (state.workspace_root.len > 0) state.alloc.free(state.workspace_root);
    state.workspace_root = binding.root;
    binding.root = &.{};
    state.workspace_access.deinit(state.alloc);
    state.workspace_access = binding.access;
    binding.access = .{};
    state.context_snapshot.deinit(state.alloc);
    state.context_snapshot = .{};
}

test "workspace_binding commit toggles user hooks enabled state and leaves state intact on setWorkspace OOM" {
    try std.testing.expect(prepareErrorMessage(error.UnsupportedIsolationSetting).len > 0);
    if (comptime !has_user_hooks) return;
    const hooks_host = @import("../core/hooks_host/hooks_host.zig");
    const jsonrpc = @import("jsonrpc.zig");
    const alloc = std.testing.allocator;

    var state = server.ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
        .workspace_root = try alloc.dupe(u8, "/tmp/fx-ws-a"),
    };
    state.cfg.minimal_kernel = true;
    defer {
        if (state.user_hooks) |rt| {
            rt.deinit();
            alloc.destroy(rt);
        }
        if (state.workspace_root.len > 0) alloc.free(state.workspace_root);
        state.workspace_access.deinit(alloc);
        state.context_snapshot.deinit(alloc);
    }
    const rt1 = try alloc.create(hooks_host.Runtime);
    rt1.* = hooks_host.Runtime.init(alloc, .{
        .enabled = false,
        .home = null,
        .workspace_root = state.workspace_root,
    }) catch |err| {
        alloc.destroy(rt1);
        return err;
    };
    state.user_hooks = rt1;

    var enable_binding: Binding = .{
        .root = try alloc.dupe(u8, "/tmp/fx-ws-b"),
        .access = .{},
        .hooks_enabled = true,
    };
    defer enable_binding.deinit(alloc);
    try commit(&state, &enable_binding);
    try std.testing.expectEqualStrings("/tmp/fx-ws-b", state.workspace_root);
    try std.testing.expect(state.user_hooks.?.isEnabled());
    try std.testing.expectEqual(@as(usize, 0), enable_binding.root.len);

    var disable_binding: Binding = .{
        .root = try alloc.dupe(u8, "/tmp/fx-ws-c"),
        .access = .{},
        .hooks_enabled = false,
    };
    defer disable_binding.deinit(alloc);
    try commit(&state, &disable_binding);
    try std.testing.expectEqualStrings("/tmp/fx-ws-c", state.workspace_root);
    try std.testing.expect(!state.user_hooks.?.isEnabled());

    // OOM during rt.setWorkspace leaves state.workspace_root, rt.isEnabled(), and binding unchanged.
    state.user_hooks.?.deinit();
    alloc.destroy(state.user_hooks.?);
    state.user_hooks = null;
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const rt2 = try alloc.create(hooks_host.Runtime);
    rt2.* = hooks_host.Runtime.init(failing.allocator(), .{
        .enabled = true,
        .home = null,
        .workspace_root = state.workspace_root,
    }) catch |err| {
        alloc.destroy(rt2);
        return err;
    };
    state.user_hooks = rt2;
    var oom_binding: Binding = .{
        .root = try alloc.dupe(u8, "/tmp/fx-ws-d"),
        .access = .{},
        .hooks_enabled = false,
    };
    defer oom_binding.deinit(alloc);
    try std.testing.expectError(error.OutOfMemory, commit(&state, &oom_binding));
    try std.testing.expectEqualStrings("/tmp/fx-ws-c", state.workspace_root);
    try std.testing.expect(state.user_hooks.?.isEnabled());
    try std.testing.expectEqualStrings("/tmp/fx-ws-d", oom_binding.root);
}
