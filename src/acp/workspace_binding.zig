//! Binds an ACP session to the workspace its client names in `cwd`.
//!
//! Each session of `fx acp` keeps its own workspace (ACP v1: a session's cwd
//! MUST be used for that session). `session/new`, `session/load`, and
//! `session/resume` name it in `cwd`, or take the directory `fx acp` was
//! launched in; the session then uses it for file access, shell commands,
//! project instructions, project skills, project MCP servers, and its session
//! record, and it reads every setting the TUI and `fx ask` read from the folder
//! they run in from that folder's settings (`startup_state.FolderSettings`, its
//! permission rules, and the model the folder saves for the connection's
//! provider). The provider and the credentials stay as resolved at
//! `initialize`. The libfx kernel's one session uses the launch workspace.

const std = @import("std");
const server = @import("server.zig");
const skill_loading = @import("../libfx/skills/skills.zig").skill_loading;
const builtin_skills = @import("../builtins/skills.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const skill_runtime = @import("../libfx/skills/skills.zig").skill_runtime;
const startup_state = @import("../core/config/startup_state.zig");
const types = @import("../core/shared/types.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");

const Allocator = std.mem.Allocator;

pub const PrepareError = Allocator.Error || error{
    InvalidParams,
    InvalidCwd,
    CwdNotAbsolute,
    CwdUnavailable,
    WorkspaceSettingsUnavailable,
};

/// A staged workspace for one session. Nothing on the server changes until
/// `install`, so a rejected request leaves every open session untouched.
pub const Binding = struct {
    root: []u8,
    access: workspace_access.WorkspaceAccess,
    skills: skill_loading.LoadedSkills,
    /// From the folder's settings, read when the session opens.
    folder: startup_state.FolderSettings,
    /// The folder's permission rules; `install` gives them to the session.
    permission_rules: types.PermissionRuleSet,
    /// The model the folder saves for the connection's provider, owned, or null
    /// when it saves none and that provider has no default.
    model: ?FolderModel,

    pub const FolderModel = struct {
        model: []u8,
        source: @import("../core/config/config_runtime.zig").ModelSource,
        fast_mode: bool,
        fast_mode_source: @import("../core/config/config_runtime.zig").ConfigSource,
        configured_ultrafast_mode: bool,
    };

    pub fn deinit(self: *Binding, alloc: Allocator) void {
        alloc.free(self.root);
        self.access.deinit(alloc);
        self.skills.deinit(alloc);
        self.permission_rules.deinit(alloc);
        if (self.model) |model| alloc.free(model.model);
        self.* = undefined;
    }
};

pub fn prepareErrorMessage(err: PrepareError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.InvalidParams => "Invalid params",
        error.InvalidCwd => "cwd must be a string",
        error.CwdNotAbsolute => "cwd must be an absolute path",
        error.CwdUnavailable => "cwd must name an existing directory",
        error.WorkspaceSettingsUnavailable => "Workspace settings for cwd could not be loaded",
    };
}

/// Stages the workspace a session opens in: the one `cwd` names, or the
/// launch workspace when `cwd` is absent or the host pins the workspace root.
/// Returns null for the libfx kernel, whose one session uses the launch
/// workspace.
pub fn prepare(state: *const server.ServerState, alloc: Allocator, params_raw: ?[]const u8) PrepareError!?Binding {
    const root = (try resolveRoot(state, alloc, params_raw)) orelse return null;
    var root_owned = true;
    defer if (root_owned) alloc.free(root);
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), root, .{}) catch return error.CwdUnavailable;
    dir.close(io_mod.getIo());

    var detailed = try loadSettings(state, alloc, root);
    defer detailed.deinit(alloc);
    var access = try loadAccess(state, alloc, root, &detailed);
    errdefer access.deinit(alloc);
    const folder = startup_state.resolveFolderSettings(state.host.cfg.default_agent_step_limit, &detailed.settings);
    var permission_rules = try types.dupePermissionRuleSet(alloc, detailed.settings.permission_rules);
    errdefer permission_rules.deinit(alloc);
    const model = try folderModel(state, alloc, &detailed);
    errdefer if (model) |chosen| alloc.free(chosen.model);
    var skills = try skill_loading.loadSkills(alloc, root, builtin_skills.root_policy);
    errdefer skills.deinit(alloc);
    skill_runtime.traceDiagnostics("acp_session_workspace", skills.diagnostics);

    root_owned = false;
    return .{ .root = root, .access = access, .skills = skills, .folder = folder, .permission_rules = permission_rules, .model = model };
}

/// The model `detailed` saves for the connection's provider, as startup chooses
/// it, owned by the caller; null when it saves none and the provider has no
/// default, which leaves the session on the connection's model.
fn folderModel(state: *const server.ServerState, alloc: Allocator, detailed: *const config_runtime.DetailedSettings) Allocator.Error!?Binding.FolderModel {
    const run_model = state.host.cfg.model_override orelse config_runtime.modelEnvOverride();
    const chosen = startup_state.resolveFolderModel(state.host.cfg.default_model, detailed, state.provider, run_model) catch |err| {
        debug_trace.logf("acp", "session folder saves no model for the provider err={s}", .{@errorName(err)});
        return null;
    };
    return .{
        .model = try alloc.dupe(u8, chosen.model),
        .source = chosen.source,
        .fast_mode = chosen.fast_mode,
        .fast_mode_source = chosen.fast_mode_source,
        .configured_ultrafast_mode = chosen.configured_ultrafast_mode,
    };
}

/// The workspace root a session request names, as `prepare` stages it,
/// owned by the caller; null for the libfx kernel.
pub fn resolveRoot(state: *const server.ServerState, alloc: Allocator, params_raw: ?[]const u8) PrepareError!?[]u8 {
    if (state.host.cfg.minimalKernel()) return null;
    const cwd = try requestedCwd(alloc, params_raw);
    defer if (cwd) |path| alloc.free(path);
    if (state.host.cfg.workspace_root_override != null or cwd == null) return try alloc.dupe(u8, state.launch.root);
    return io_mod.realpathAlloc(alloc, cwd.?) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.CwdUnavailable,
    };
}

/// The absolute `cwd` a request names, owned by the caller; null when it
/// names none.
fn requestedCwd(alloc: Allocator, params_raw: ?[]const u8) PrepareError!?[]u8 {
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
    return try alloc.dupe(u8, cwd.string);
}

/// The merged settings for the new root: the profile, its entry for the root,
/// and the root's `.fx.json`. A profile entry that does not parse fails the
/// session, as `fx acp`, `fx ask`, and the TUI started in that root fail; a
/// `.fx.json` that does not parse is left out, as on those surfaces.
fn loadSettings(state: *const server.ServerState, alloc: Allocator, root: []const u8) PrepareError!config_runtime.DetailedSettings {
    var detailed = (if (state.host.cfg.home_override) |home|
        config_runtime.loadMergedSettingsDetailedFromHome(alloc, home, root)
    else
        config_runtime.loadMergedSettingsDetailed(alloc, root)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "session workspace settings unavailable err={s}", .{@errorName(err)});
            return error.WorkspaceSettingsUnavailable;
        },
    };
    if (state.host.cfg.auth_mode == .local and startup_state.profileUnreadable(detailed.diagnostics)) {
        detailed.deinit(alloc);
        debug_trace.logf("acp", "session workspace settings unavailable: the profile entry for the folder does not parse", .{});
        return error.WorkspaceSettingsUnavailable;
    }
    return detailed;
}

/// Saved directories come from the profile entry for the new root; command
/// line directories and suppression apply to every session.
fn loadAccess(
    state: *const server.ServerState,
    alloc: Allocator,
    root: []const u8,
    detailed: *const config_runtime.DetailedSettings,
) PrepareError!workspace_access.WorkspaceAccess {
    const saved: []const []const u8 = if (detailed.additional_directory_sources) |paths| paths else &.{};
    return workspace_access.WorkspaceAccess.init(
        alloc,
        root,
        saved,
        state.host.cfg.additional_directories,
        state.host.cfg.saved_directories_suppressed,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("acp", "session workspace access unavailable err={s}", .{@errorName(err)});
            return error.CwdUnavailable;
        },
    };
}

/// Moves a staged workspace into a session's empty `workspace` and leaves
/// `binding` empty, so its owner may still call `deinit`.
pub fn install(alloc: Allocator, workspace: *server.Workspace, binding: *Binding) Allocator.Error!void {
    std.debug.assert(workspace.root.len == 0);
    try workspace.skills.replaceLoadedWithMods(alloc, binding.skills.dir, binding.skills.skills, binding.skills.diagnostics, binding.skills.mod_pins);
    binding.skills = .{};
    debug_trace.logf("acp", "session workspace bound bytes={d}", .{binding.root.len});
    workspace.root = binding.root;
    binding.root = &.{};
    workspace.access = binding.access;
    binding.access = .{};
    workspace.permission_rules = binding.permission_rules;
    binding.permission_rules = .{};
}
