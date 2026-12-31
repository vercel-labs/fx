const std = @import("std");
const testing_allocator = @import("../core/shared/testing_allocator.zig");

const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const mcp_health = @import("../core/mcp/health.zig");
const project_config = @import("../core/mcp/project_config.zig");
const workspace_config = @import("../core/mcp/workspace_config.zig");
const config_stamp = @import("../core/mcp/config_stamp.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const config_file = @import("../core/mcp_host/config_file.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const build_options = @import("build_options");
const config_runtime = @import("../core/config/config_runtime.zig");
const profile_paths = @import("../core/shared/profile_paths.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const McpServerConfig = mcp_contract.McpServerConfig;

// Non-generic on purpose: a comptime-format sibling stamps out one
// formatter instantiation per call shape; every message here is a plain
// string splice.

pub fn configPathFromHome(alloc: Allocator, home: []const u8) ![]u8 {
    return profile_paths.mcpConfigPath(alloc, home);
}

/// The servers fx runs in `workspace_root`: the profile's, then the project's
/// that no profile server shadows, with project trust applied. Owns both lists.
pub const NativeConfigs = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty,

    pub fn deinit(self: *NativeConfigs, alloc: Allocator) void {
        freeConfigs(alloc, &self.configs);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }
};

/// The names of the trusted servers `workspace_root` configures
/// (`loadNativeConfigs`): every one but a workspace server nobody approved or
/// the person rejected. Read from their files without starting any. Each
/// name and the slice are owned by `alloc`.
pub fn configuredServerNames(alloc: Allocator, workspace_root: []const u8) anyerror![][]u8 {
    var loaded = try loadNativeConfigs(alloc, workspace_root);
    defer loaded.deinit(alloc);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    for (loaded.configs.items) |server| {
        if (server.source == .workspace) if (server.workspace_admission) |admission| switch (admission) {
            .pending, .rejected => continue,
            .approved => {},
        };
        try names.append(alloc, try alloc.dupe(u8, server.name));
    }
    return names.toOwnedSlice(alloc);
}

pub fn loadNativeConfigs(alloc: Allocator, workspace_root: []const u8) !NativeConfigs {
    return loadNativeConfigsStamped(alloc, workspace_root, null, false);
}

/// `loadNativeConfigs`, which also sets `stamp` to the stamp of what it read (`config_stamp.zig`): each input's bytes
/// as it read them, so a change after a read, such as a server another session removes before the load finishes,
/// reads as a change at the next check (`configStamp`). A load that fails stamps what it read, and the inputs it did
/// not get to as they are then, so the next check loads again only after a change, and the failure is said once. A
/// load that a cancel ends stamps nothing and reads nothing more: its caller keeps no stamp of a cancelled reload.
fn loadNativeConfigsStamped(alloc: Allocator, workspace_root: []const u8, stamp: ?*?u64, pin_legacy: bool) !NativeConfigs {
    var parts: config_stamp.Parts = .{};
    const home = io_mod.homeDir();
    return loadStampedParts(alloc, workspace_root, home, stamp, &parts, pin_legacy) catch |err| {
        if (err != error.Canceled) if (stamp) |out| {
            out.* = partsOnDisk(alloc, home, workspace_root, parts).final();
        };
        return err;
    };
}

/// The body of `loadNativeConfigsStamped`, which notes in `parts` the stamp of each input it read.
noinline fn loadStampedParts(alloc: Allocator, workspace_root: []const u8, home: ?[]const u8, stamp: ?*?u64, parts: *config_stamp.Parts, pin_legacy: bool) !NativeConfigs {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    errdefer freeConfigs(alloc, &profile);
    // A profile entry fx can't read is skipped with a note, ahead of the
    // project's notes.
    var loaded: NativeConfigs = .{};
    errdefer loaded.deinit(alloc);
    if (home) |dir| {
        const config_path = try configPathFromHome(alloc, dir);
        defer alloc.free(config_path);
        profile = try readProfileStamped(alloc, config_path, &loaded.diagnostics, &parts.profile);
    }

    var choice_load = config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        keepCancel(err);
        debug_trace.logf("mcp", "workspace MCP choices unavailable err={t}", .{err});
        if (home != null) parts.choices = config_stamp.failure(err);
        var empty_workspace: project_config.WorkspaceParseResult = .{};
        try mergeNativeConfigs(alloc, &loaded, &profile, &empty_workspace);
        // Without the choices the project's file is not read; it stamps as it is now.
        if (stamp) |out| out.* = partsOnDisk(alloc, home, workspace_root, parts.*).final();
        return loaded;
    };
    defer choice_load.deinit(alloc);
    traceChoiceDiagnostics(choice_load.diagnostics.items);
    if (home != null) parts.choices = choicesStamp(choice_load.choices);

    var workspace = try workspace_config.loadStamped(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
        &parts.project,
        false,
    );
    defer workspace.deinit(alloc);
    if (pin_legacy) _ = try pinLegacyWorkspaceConfigs(alloc, home, workspace_root, choice_load.choices, workspace.configs.items);
    try workspace_config.expand(alloc, &workspace);
    traceWorkspaceDiagnostics("", workspace.diagnostics.items);
    try mergeNativeConfigs(alloc, &loaded, &profile, &workspace);
    if (stamp) |out| out.* = parts.final();
    return loaded;
}

/// Pins legacy unhashed entries and `enableAllProjectMcpServers` before env expansion.
pub noinline fn pinLegacyWorkspaceConfigs(alloc: Allocator, home: ?[]const u8, workspace_root: []const u8, choices: project_config.ProjectMcpChoices, configs: []McpServerConfig) Allocator.Error!bool {
    const entries = try project_config.formatEntries(alloc, configs, true);
    defer project_config.freeOwnedStrings(alloc, entries);
    if (entries.len == 0 and !choices.enable_all) return false;
    if (home) |dir| {
        var attempt = config_runtime.attemptProjectMcpMutationInHome(alloc, dir, workspace_root, .{ .pin = entries });
        defer attempt.deinit(alloc);
        if (attempt == .outcome) {
            if (config_runtime.loadProjectMcpChoicesFromHome(alloc, dir, workspace_root)) |loaded| {
                var c = loaded;
                defer c.deinit(alloc);
                for (configs) |*cfg| if (cfg.workspace_admission == .approved) {
                    const adm = project_config.resolveAdmission(cfg.name, cfg.fingerprint, c.choices);
                    if (adm == .approved) continue;
                    cfg.workspace_admission = if (adm == .rejected) .rejected else .pending;
                    if (adm == .changed) cfg.approval_changed = true;
                };
                return true;
            } else |err| keepCancel(err);
        } else {
            keepCancel(attempt.failure.err);
            debug_trace.logf("mcp", "workspace MCP pin failed err={t}", .{attempt.failure.err});
        }
    }
    for (configs) |*cfg| if (cfg.needs_pin) {
        cfg.workspace_admission = .pending;
    };
    return false;
}

/// The stamp of the MCP config files of `workspace_root` as they are now, read the way `loadNativeConfigsStamped`
/// reads them: equal to the stamp of a load that read what they hold now. `home` is the home folder the load reads
/// the profile from.
pub fn configStamp(alloc: Allocator, home: ?[]const u8, workspace_root: []const u8) u64 {
    return partsOnDisk(alloc, home, workspace_root, .{}).final();
}

/// `read`, with each input it has no stamp of stamped as it is now.
fn partsOnDisk(alloc: Allocator, home: ?[]const u8, workspace_root: []const u8, read: config_stamp.Parts) config_stamp.Parts {
    var parts = read;
    if (parts.project == null) parts.project = projectOnDisk(alloc, workspace_root);
    const dir = home orelse return parts;
    if (parts.profile == null) parts.profile = profileOnDisk(alloc, dir);
    if (parts.choices == null) parts.choices = choicesOnDisk(alloc, dir, workspace_root);
    return parts;
}

fn profileOnDisk(alloc: Allocator, home: []const u8) u64 {
    const path = configPathFromHome(alloc, home) catch |err| return config_stamp.failure(err);
    defer alloc.free(path);
    const read = config_file.read(alloc, path);
    defer if (read) |text| if (text) |bytes| alloc.free(bytes) else {} else |err| keepCancel(err);
    return config_stamp.file(read);
}

pub fn projectOnDisk(alloc: Allocator, workspace_root: []const u8) u64 {
    const read = workspace_config.readFile(alloc, workspace_root);
    defer if (read) |text| if (text) |bytes| alloc.free(bytes) else {} else |err| keepCancel(err);
    return config_stamp.file(read);
}

fn choicesOnDisk(alloc: Allocator, home: []const u8, workspace_root: []const u8) u64 {
    var load = config_runtime.loadProjectMcpChoicesFromHome(alloc, home, workspace_root) catch |err| {
        keepCancel(err);
        return config_stamp.failure(err);
    };
    defer load.deinit(alloc);
    return choicesStamp(load.choices);
}

fn choicesStamp(choices: project_config.ProjectMcpChoices) u64 {
    return config_stamp.choices(choices.enable_all, choices.approved, choices.rejected);
}

/// For a catch on the MCP config reload that goes on after an `std.Io` call: a cancel of the reload's task stays
/// requested, so its next wait ends at it (Zig reports a cancel once).
fn keepCancel(err: anyerror) void {
    if (err == error.Canceled) io_mod.getIo().recancel();
}

/// Merges the profile's servers and the project's into `loaded`: profile wins
/// over the project. Both lists are consumed and the project's notes move with
/// them so `workspace.deinit` frees only its list. Both the terminal app and an
/// ACP session that asks for the profile's servers merge here (RULES A1).
pub fn mergeNativeConfigs(
    alloc: Allocator,
    loaded: *NativeConfigs,
    profile: *std.ArrayList(McpServerConfig),
    workspace: *project_config.WorkspaceParseResult,
) !void {
    try loaded.diagnostics.appendSlice(alloc, workspace.diagnostics.items);
    workspace.diagnostics.clearRetainingCapacity();
    loaded.configs = try project_config.mergeNative(alloc, profile, &workspace.configs);
    // Empty, not freed memory, so a caller that frees it again on a later error frees nothing.
    profile.deinit(alloc);
    profile.* = .empty;
    try project_config.noteIgnoredKeys(alloc, &loaded.diagnostics, loaded.configs.items);
}

/// What a host runs from the merged servers, the one place both start from: `loadHost` and an ACP session that asks
/// for the profile's servers (`_meta.fx.profileMcpServers`) end here, so the two run the same servers (RULES A1), and the
/// local inspection that `fx status` and `fx doctor` read composes here too (`composeForInspection`), so it lists them. A server
/// whose name is in `first`, the servers an ACP client sends with its request, which come first and win a name, is left
/// out. `${VAR}` is expanded in the profile's servers, and a server whose name a terminal can't print is skipped; each
/// skip is noted in `loaded.diagnostics`.
pub fn composeHostConfigs(
    alloc: Allocator,
    loaded: *NativeConfigs,
    first: []const McpServerConfig,
    inherited: *const std.process.Environ.Map,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < loaded.configs.items.len) {
        if (!project_config.configNamePresent(first, loaded.configs.items[i].name)) {
            i += 1;
            continue;
        }
        var removed = loaded.configs.orderedRemove(i);
        removed.deinit(alloc);
    }
    try project_config.expandProfileConfigs(alloc, &loaded.configs, &loaded.diagnostics, inherited);
    try skipUnprintableNames(alloc, &loaded.configs, &loaded.diagnostics);
}

/// A server name a terminal can't show as is, such as one with an escape
/// sequence in a repository's `.mcp.json`, never reaches a terminal or the
/// model: the server is skipped with a note, which escapes the name.
fn skipUnprintableNames(
    alloc: Allocator,
    configs: *std.ArrayList(McpServerConfig),
    diagnostics: *std.ArrayList(project_config.WorkspaceDiagnostic),
) Allocator.Error!void {
    var i: usize = 0;
    while (i < configs.items.len) {
        const c = &configs.items[i];
        if (text_utils.isTerminalSafe(c.name)) {
            i += 1;
            continue;
        }
        try diagnostics.ensureUnusedCapacity(alloc, 1);
        const name = try alloc.dupe(u8, c.name);
        errdefer alloc.free(name);
        diagnostics.appendAssumeCapacity(.{ .profile = c.source != .workspace, .server_name = name, .cause = .invalid_entry, .problem = .name });
        var removed = configs.orderedRemove(i);
        removed.deinit(alloc);
    }
}

/// The MCP host for the workspace, or null when no server is configured and
/// there is nothing to report. Its servers start when the model first needs
/// them.
pub fn loadHost(
    alloc: Allocator,
    workspace_root: []const u8,
    builtins: tool_dispatch.Registry,
    extras: mcp_host.Extras,
) !?*mcp_host.Host {
    var loaded = try loadNativeConfigsStamped(alloc, workspace_root, extras.read_stamp, true);
    defer loaded.deinit(alloc);
    const home = io_mod.homeDir() orelse return null;
    // Read only while the host starts.
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    try composeHostConfigs(alloc, &loaded, &.{}, &inherited);
    // A host with no servers still carries the notes saying why. Returning null
    // leaves a reused host alone so `replaceHost(null)` retires it without stopping
    // leased calls (`tests/tla/mcp_host/HostSwap.tla` NoUseOfStoppedHost).
    // A load cancelled while reading changes no host.
    if (extras.before_change) |hook| try hook.wait(hook.context);
    if (loaded.configs.items.len == 0 and loaded.diagnostics.items.len == 0) return null;
    if (extras.reuse) |h| {
        // Only the servers whose config changed restart. The host owns the
        // notes either way.
        if (h.reload(
            loaded.configs.items,
            &inherited,
            try renderNotes(alloc, loaded.diagnostics.items),
        )) |_| return h else |err| {
            debug_trace.logf("mcp", "MCP host not reloaded in place, starting a new one err={t}", .{err});
        }
    }
    // Once more right before a new host is built, on every way out of the
    // in-place reload above, so a reload that fx cancelled meanwhile builds
    // no host.
    if (extras.reuse != null) if (extras.before_change) |hook| try hook.wait(hook.context);
    const notes = try renderNotes(alloc, loaded.diagnostics.items);
    errdefer {
        for (notes) |note| alloc.free(note);
        alloc.free(notes);
    }
    // Servers shared with other fx sessions live under the profile's folder;
    // when it can't be named, each server stays in this process.
    const fx_home: ?[]u8 = profile_paths.rootDir(alloc, home) catch |err| blk: {
        debug_trace.logf("mcp", "MCP servers run in this session reason=no fx home err={t}", .{err});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk null;
    };
    defer if (fx_home) |path| alloc.free(path);
    const tool_names_dir: ?[]u8 = if (fx_home != null) try profile_paths.mcpToolNamesDir(alloc, home) else null;
    defer if (tool_names_dir) |path| alloc.free(path);
    const h = try mcp_host.Host.create(alloc, io_mod.getIo(), loaded.configs.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = workspace_root,
        .questions = extras.questions,
        .notify = extras.notify,
        .slash_commands = extras.slash_commands,
        .idle_ms = mcp_host.idleMs(),
        .share = if (fx_home) |path| .{ .fx_home = path } else null,
        .tool_names_dir = tool_names_dir,
    }, builtins);
    h.notes = notes;
    return h;
}

/// Each diagnostic in a sentence, owned by `alloc`.
/// The notes as a host holds them, in `alloc`; the caller or the host frees each and the list.
pub fn renderNotes(alloc: Allocator, diagnostics: []const project_config.WorkspaceDiagnostic) ![]const []const u8 {
    const notes = try alloc.alloc([]const u8, diagnostics.len);
    var rendered: usize = 0;
    errdefer {
        for (notes[0..rendered]) |note| alloc.free(note);
        alloc.free(notes);
    }
    for (diagnostics, notes) |diagnostic, *note| {
        note.* = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        rendered += 1;
    }
    return notes;
}

fn traceChoiceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        debug_trace.logf(
            "mcp",
            "workspace MCP choice diagnostic cause={s} server={s}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name|
                    debug_trace.terminalPreview(name_buf[0..], name)
                else
                    "none",
            },
        );
    }
}

pub fn traceWorkspaceDiagnostics(comptime prefix: []const u8, diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        var variable_buf: [160]u8 = undefined;
        debug_trace.logf(
            "mcp",
            prefix ++ "workspace MCP config skipped cause={s} server={s} field={s} variable={s}",
            .{
                @tagName(diagnostic.cause),
                if (diagnostic.server_name) |name|
                    debug_trace.terminalPreview(name_buf[0..], name)
                else
                    "none",
                if (diagnostic.environment_field) |field| @tagName(field) else "none",
                if (diagnostic.environment_variable) |name|
                    debug_trace.terminalPreview(variable_buf[0..], name)
                else
                    "none",
            },
        );
    }
}

pub fn inspectProfileConfig(
    alloc: Allocator,
) error{OutOfMemory}!mcp_contract.ProfileConfigDiagnostic {
    const home = io_mod.homeDir() orelse return .clear;
    const config_path = try configPathFromHome(alloc, home);
    defer alloc.free(config_path);

    // The warning is all this reports: an entry fx skips is noted by `inspectLocalConfig`.
    var skipped: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &skipped);
    var document = loadProfileDocumentFromPath(alloc, config_path, &skipped) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failed = err };
    };
    defer document.deinit(alloc);
    return if (document.diagnostic) |warning|
        .{ .warning = warning }
    else
        .clear;
}

pub fn inspectLocalConfig(
    alloc: Allocator,
    workspace_root: []const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    defer freeConfigs(alloc, &profile);

    // The profile entries fx skips, as the runtime skips them, ahead of the project's notes.
    var profile_notes: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &profile_notes);
    var profile_diagnostic: mcp_contract.ProfileConfigDiagnostic = .clear;
    // A file fx can't read stops every MCP server, but the servers the other
    // files configure are still listed, beside the error.
    var inspection_error: ?[]const u8 = null;
    if (io_mod.homeDir()) |home| {
        const config_path = try configPathFromHome(alloc, home);
        defer alloc.free(config_path);
        if (loadProfileDocumentFromPath(alloc, config_path, &profile_notes)) |loaded| {
            var document = loaded;
            defer document.deinit(alloc);
            profile_diagnostic = if (document.diagnostic) |warning|
                .{ .warning = warning }
            else
                .clear;
            profile = document.configs;
            document.configs = .empty;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            profile_diagnostic = .{ .failed = err };
            inspection_error = @errorName(err);
        }
    }

    // Check `.mcp.json` before reading profile `settings.json` for project MCP
    // choices: when the workspace has no `.mcp.json`, those choices are unused.
    var workspace_read_err: ?anyerror = null;
    const workspace_bytes: ?[]u8 = workspace_config.readFile(alloc, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            workspace_read_err = err;
            break :blk null;
        },
    };
    defer if (workspace_bytes) |bytes| alloc.free(bytes);

    var workspace: project_config.WorkspaceParseResult = .{};
    defer workspace.deinit(alloc);
    if (workspace_bytes != null or workspace_read_err != null) {
        var choice_load = config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            var empty_workspace: std.ArrayList(McpServerConfig) = .empty;
            var fallback = project_config.mergeNative(alloc, &profile, &empty_workspace) catch return error.OutOfMemory;
            defer freeConfigs(alloc, &fallback);
            try composeForInspection(alloc, &fallback, &profile_notes);
            return localInspectionFromConfigs(
                alloc,
                fallback.items,
                profile_notes.items,
                profile_diagnostic,
                inspection_error,
            );
        };
        defer choice_load.deinit(alloc);
        if (workspace_bytes) |bytes| {
            workspace = workspace_config.loadBytes(
                alloc,
                bytes,
                .workspace,
                choice_load.choices,
            ) catch |err| workspace: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                inspection_error = inspection_error orelse @errorName(err);
                break :workspace project_config.WorkspaceParseResult{};
            };
        } else switch (workspace_read_err.?) {
            error.ConfigNotRegularFile, error.ConfigTooLarge, error.UnreadableConfig => |err| {
                workspace = workspace_config.invalidFileResult(alloc, switch (err) {
                    error.ConfigNotRegularFile => .not_regular_file,
                    error.ConfigTooLarge => .too_large,
                    error.UnreadableConfig => .unreadable,
                    else => unreachable,
                }) catch return error.OutOfMemory;
            },
            else => |err| {
                inspection_error = inspection_error orelse @errorName(err);
            },
        }
    }
    var configs = project_config.mergeNative(
        alloc,
        &profile,
        &workspace.configs,
    ) catch return error.OutOfMemory;
    defer freeConfigs(alloc, &configs);
    var held_back: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &held_back);
    try composeForInspection(alloc, &configs, &held_back);
    // Shallow copies: `profile_notes`, `workspace`, and `held_back` still own the text and free it.
    const notes = try alloc.alloc(project_config.WorkspaceDiagnostic, profile_notes.items.len + workspace.diagnostics.items.len + held_back.items.len);
    defer alloc.free(notes);
    @memcpy(notes[0..profile_notes.items.len], profile_notes.items);
    @memcpy(notes[profile_notes.items.len..][0..workspace.diagnostics.items.len], workspace.diagnostics.items);
    @memcpy(notes[profile_notes.items.len + workspace.diagnostics.items.len ..], held_back.items);
    return localInspectionFromConfigs(
        alloc,
        configs.items,
        notes,
        profile_diagnostic,
        inspection_error,
    );
}

/// Composes the inspection's merged servers with the host's own
/// `composeHostConfigs`, so `fx status` and `fx doctor` list the servers the
/// host composes from this configuration. Each server it holds back, such as
/// one whose `${VAR}` is unset or whose name a terminal can't print, is noted
/// in `notes`. With no HOME the host starts no server at all; the servers
/// still show as configured, and `fx doctor mcp` says they were not checked.
fn composeForInspection(
    alloc: Allocator,
    configs: *std.ArrayList(McpServerConfig),
    notes: *std.ArrayList(project_config.WorkspaceDiagnostic),
) error{OutOfMemory}!void {
    var inherited = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The host cannot start without the environment either, so there is
        // nothing it runs to match; the servers stay as configured.
        else => {
            debug_trace.logf("mcp", "MCP inspection not composed: environment unavailable err={t}", .{err});
            return;
        },
    };
    defer inherited.deinit();
    var composed: NativeConfigs = .{ .configs = configs.*, .diagnostics = notes.* };
    // The lists go back to their owners on every path, so the caller frees them once.
    defer {
        configs.* = composed.configs;
        notes.* = composed.diagnostics;
    }
    try composeHostConfigs(alloc, &composed, &.{}, &inherited);
}

fn freeDiagnostics(alloc: Allocator, notes: *std.ArrayList(project_config.WorkspaceDiagnostic)) void {
    for (notes.items) |*note| note.deinit(alloc);
    notes.deinit(alloc);
}

fn localInspectionFromConfigs(
    alloc: Allocator,
    configs: []const McpServerConfig,
    diagnostics: []const project_config.WorkspaceDiagnostic,
    profile_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    inspection_error: ?[]const u8,
) error{OutOfMemory}!mcp_health.LocalConfigInspection {
    const servers = try alloc.alloc(mcp_health.ConfiguredServerSnapshot, configs.len);
    var servers_initialized: usize = 0;
    errdefer {
        for (servers[0..servers_initialized]) |*server| server.deinit(alloc);
        alloc.free(servers);
    }
    for (configs, 0..) |config, index| {
        var encoded_name = try text_utils.encodeTerminalSafe(alloc, config.name, 256);
        errdefer encoded_name.deinit(alloc);
        servers[index] = .{
            .configured_name = encoded_name.bytes,
            .source = config.source,
            .scope = config.scope,
            .workspace_admission = config.workspace_admission,
            .required = config.required,
            .transport = config.transport,
        };
        encoded_name = undefined;
        servers_initialized += 1;
    }

    const issues = try alloc.alloc(mcp_health.ConfigurationIssue, diagnostics.len);
    var issues_initialized: usize = 0;
    errdefer {
        for (issues[0..issues_initialized]) |*issue| issue.deinit(alloc);
        alloc.free(issues);
    }
    for (diagnostics, 0..) |diagnostic, index| {
        const message = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        errdefer alloc.free(message);
        issues[index] = .{
            .message = message,
            .profile = diagnostic.profile,
        };
        issues_initialized += 1;
    }
    return .{
        .profile_diagnostic = profile_diagnostic,
        .snapshot = .{
            .servers = servers,
            .configuration_issues = issues,
        },
        .inspection_error = inspection_error,
    };
}

/// With `skipped`, see `project_config.parseProfileServers`.
pub fn readProfile(alloc: Allocator, path: []const u8, skipped: ?*std.ArrayList(project_config.WorkspaceDiagnostic)) !std.ArrayList(McpServerConfig) {
    var stamp: ?u64 = null;
    return readProfileStamped(alloc, path, skipped, &stamp);
}

/// `readProfile`, which also sets `stamp` to the stamp of the bytes it read (`config_stamp.file`), also when it fails.
fn readProfileStamped(alloc: Allocator, path: []const u8, skipped: ?*std.ArrayList(project_config.WorkspaceDiagnostic), stamp: *?u64) !std.ArrayList(McpServerConfig) {
    const read = config_file.read(alloc, path);
    stamp.* = config_stamp.file(read);
    const json_text = (read catch |err| {
        logConfigFailure("read", path, err);
        // Named for this file, so a caller that has only the error, such as
        // `fx ask` at startup, can say what's wrong with ~/.fx/mcp.json.
        return switch (err) {
            error.SymLinkLoop => error.McpConfigLinkLoop,
            error.StreamTooLong => error.McpConfigTooLarge,
            error.DurablePathUnsafe => error.McpConfigNotPlainFile,
            else => err,
        };
    }) orelse return .empty;
    defer alloc.free(json_text);

    return project_config.parseProfileServers(alloc, json_text, skipped) catch |err| {
        logConfigFailure("load", path, err);
        return err;
    };
}

/// The profile as the runtime reads it: an entry fx can't read is skipped, and only its note goes to `skipped`.
/// A note about a key stays with `document.diagnostic`, the warning `fx status` and `fx doctor` already show.
fn loadProfileDocumentFromPath(
    alloc: Allocator,
    path: []const u8,
    skipped: *std.ArrayList(project_config.WorkspaceDiagnostic),
) !project_config.ProfileParseResult {
    const json_text = (try config_file.read(alloc, path)) orelse return .{};
    defer alloc.free(json_text);
    var notes: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
    defer freeDiagnostics(alloc, &notes);
    const document = try project_config.parseProfileDocument(alloc, json_text, &notes);
    errdefer {
        var unused = document;
        unused.deinit(alloc);
    }
    try skipped.ensureUnusedCapacity(alloc, notes.items.len);
    // From here nothing can fail. The notes of skipped entries move to `skipped`; the rest stay in `notes` and are freed.
    var rest: usize = 0;
    for (notes.items) |note| {
        if (note.cause == .invalid_entry) {
            skipped.appendAssumeCapacity(note);
        } else {
            notes.items[rest] = note;
            rest += 1;
        }
    }
    notes.shrinkRetainingCapacity(rest);
    return document;
}

fn freeConfigs(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    for (configs.items) |config| {
        var mutable = config;
        mutable.deinit(alloc);
    }
    configs.deinit(alloc);
}

noinline fn logConfigFailure(action: []const u8, path: []const u8, err: anyerror) void {
    debug_trace.logf(
        "mcp",
        "failed to {s} config {s}: {t}",
        .{ action, path, err },
    );
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn tmpRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn tmpPath(alloc: Allocator, root: []const u8, name: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ root, name });
}

test "a server whose name a terminal can't show is skipped with a note that escapes it" {
    const alloc = std.testing.allocator;
    // An escape sequence, a right-to-left override, and a lone byte that
    // isn't UTF-8; "caf\u00e9" and a space are printable and stay.
    const json =
        \\{"mcpServers":{"ok":{"command":"true"},"evil\u001b]0;x\u0007":{"command":"true"},"rtl\u202etxt":{"command":"true"},"caf\u00e9 two":{"command":"true"}}}
    ;
    var loaded: NativeConfigs = .{};
    defer loaded.deinit(alloc);
    loaded.configs = try project_config.parseProfileServers(alloc, json, &loaded.diagnostics);
    try std.testing.expectEqual(@as(usize, 4), loaded.configs.items.len);
    alloc.free(loaded.configs.items[0].name);
    loaded.configs.items[0].name = try alloc.dupe(u8, "bad\xff");

    try skipUnprintableNames(alloc, &loaded.configs, &loaded.diagnostics);
    try std.testing.expectEqual(@as(usize, 1), loaded.configs.items.len);
    try std.testing.expectEqualStrings("caf\u{e9} two", loaded.configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 3), loaded.diagnostics.items.len);
    const expected = [_][]const u8{
        "~/.fx/mcp.json server 'bad\\xff' was skipped: its name has a character fx won't print.",
        "~/.fx/mcp.json server 'evil\\x1b]0;x\\x07' was skipped: its name has a character fx won't print.",
        "~/.fx/mcp.json server 'rtl\\u{202e}txt' was skipped: its name has a character fx won't print.",
    };
    for (loaded.diagnostics.items, expected) |diagnostic, want| {
        const note = try project_config.renderWorkspaceDiagnostic(alloc, diagnostic);
        defer alloc.free(note);
        try std.testing.expectEqualStrings(want, note);
    }
}

test "the host runs the profile's servers composed: a bad entry skipped, ${VAR} expanded, an unprintable name and an unset variable skipped, a name the request holds left out, with a note for each" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcpServers":{"bad":{"type":"http","url":"http://example.com/mcp"},"good":{"command":"true","env":{"K":"${FX_COMPOSE_SET}"}},
        \\"needs":{"command":"true","env":{"K":"${FX_COMPOSE_UNSET}"}},"mine":{"command":"true"},"evil\u001b[31m":{"command":"true"}}}
    ;
    var loaded: NativeConfigs = .{};
    defer loaded.deinit(alloc);
    loaded.configs = try project_config.parseProfileServers(alloc, json, &loaded.diagnostics);
    var inherited: std.process.Environ.Map = .init(alloc);
    defer inherited.deinit();
    try inherited.put("FX_COMPOSE_SET", "expanded");
    const first = [_]McpServerConfig{.{ .name = "mine", .command = "true" }};

    try composeHostConfigs(alloc, &loaded, &first, &inherited);

    try std.testing.expectEqual(@as(usize, 1), loaded.configs.items.len);
    try std.testing.expectEqualStrings("good", loaded.configs.items[0].name);
    try std.testing.expectEqualStrings("K", loaded.configs.items[0].env[0].key);
    try std.testing.expectEqualStrings("expanded", loaded.configs.items[0].env[0].value);
    // The read's note first, then the expansion's, then the name's; the name the request holds has none.
    try std.testing.expectEqual(@as(usize, 3), loaded.diagnostics.items.len);
    const notes = try renderNotes(alloc, loaded.diagnostics.items);
    defer {
        for (notes) |note| alloc.free(note);
        alloc.free(notes);
    }
    try std.testing.expectEqualStrings("~/.fx/mcp.json server 'bad' was skipped: fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https.", notes[0]);
    try std.testing.expect(std.mem.find(u8, notes[1], "'needs'") != null);
    try std.testing.expect(std.mem.find(u8, notes[1], "FX_COMPOSE_UNSET") != null);
    try std.testing.expectEqualStrings("~/.fx/mcp.json server 'evil\\x1b[31m' was skipped: its name has a character fx won't print.", notes[2]);
}

test "a profile server that fails to expand still shadows the project's server of the same name" {
    const alloc = std.testing.allocator;
    var loaded: NativeConfigs = .{};
    defer loaded.deinit(alloc);
    var profile = try project_config.parseProfileServers(alloc, "{\"mcpServers\":{\"web\":{\"command\":\"true\",\"env\":{\"K\":\"${FX_COMPOSE_UNSET}\"}}}}", &loaded.diagnostics);
    var workspace = try project_config.parseWorkspaceJson(alloc, "{\"mcpServers\":{\"web\":{\"command\":\"false\"},\"other\":{\"command\":\"false\"}}}", .workspace, .{ .enable_all = true });
    defer workspace.deinit(alloc);
    try mergeNativeConfigs(alloc, &loaded, &profile, &workspace);
    var inherited: std.process.Environ.Map = .init(alloc);
    defer inherited.deinit();

    try composeHostConfigs(alloc, &loaded, &.{}, &inherited);

    // The terminal app merges before it expands, so `web` is the profile's, and gone with its note; so would an ACP session's be.
    try std.testing.expectEqual(@as(usize, 1), loaded.configs.items.len);
    try std.testing.expectEqualStrings("other", loaded.configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), loaded.diagnostics.items.len);
}

fn tmpDirPath(alloc: Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, dir, sub_path);
}

fn writeTempFile(tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

test "MCP config diagnostic treats nonblocking profile states as clear" {
    const alloc = std.testing.allocator;

    {
        const test_home = try TestHome.install(alloc, null);
        defer test_home.deinit();

        switch (try inspectProfileConfig(alloc)) {
            .clear, .warning => {},
            .failed => return error.TestUnexpectedResult,
        }
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    const home_path = try tmpDirPath(alloc, tmp.dir, "home");
    defer alloc.free(home_path);

    {
        const test_home = try TestHome.install(alloc, home_path);
        defer test_home.deinit();

        switch (try inspectProfileConfig(alloc)) {
            .clear, .warning => {},
            .failed => return error.TestUnexpectedResult,
        }
    }

    try writeTempFile(&tmp, "home/.fx/mcp.json", "{\"mcp\":{}}");
    {
        const test_home = try TestHome.install(alloc, home_path);
        defer test_home.deinit();

        switch (try inspectProfileConfig(alloc)) {
            .clear, .warning => {},
            .failed => return error.TestUnexpectedResult,
        }
    }
}

fn inspectionOf(alloc: Allocator, tmp: *std.testing.TmpDir, profile: []const u8, project: ?[]const u8) !mcp_health.LocalConfigInspection {
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeTempFile(tmp, "home/.fx/mcp.json", profile);
    if (project) |text| try writeTempFile(tmp, "workspace/.mcp.json", text);
    const home = try tmpDirPath(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace_root = try tmpDirPath(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    return inspectLocalConfig(alloc, workspace_root);
}

fn expectServerNames(inspection: *const mcp_health.LocalConfigInspection, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, inspection.snapshot.servers.len);
    for (expected, inspection.snapshot.servers) |name, server| try std.testing.expectEqualStrings(name, server.configured_name);
}

test "the inspection skips a bad profile entry with a note and still shows the good entry and the project's server" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var inspection = try inspectionOf(alloc, &tmp,
        \\{"mcp":{"bad":{"type":"http","url":"http://example.com/mcp"},"good":{"type":"http","url":"http://127.0.0.1:1/mcp"}}}
    ,
        \\{"mcpServers":{"project":{"type":"http","url":"http://127.0.0.1:2/mcp"}}}
    );
    defer inspection.deinit(alloc);

    try expectServerNames(&inspection, &.{ "good", "project" });
    try std.testing.expect(inspection.inspection_error == null);
    try std.testing.expect(inspection.profile_diagnostic == .clear);
    try std.testing.expectEqual(@as(usize, 1), inspection.snapshot.configuration_issues.len);
    const issue = inspection.snapshot.configuration_issues[0];
    try std.testing.expect(issue.profile);
    try std.testing.expectEqualStrings(
        "~/.fx/mcp.json server 'bad' was skipped: fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https.",
        issue.message,
    );
}

test "a bad profile entry is noted before the project's notes, and a bad project entry is not marked as the profile's" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var inspection = try inspectionOf(alloc, &tmp,
        \\{"mcp":{"bad":{"type":"http","url":"http://example.com/mcp"},"good":{"type":"http","url":"http://127.0.0.1:1/mcp"}}}
    ,
        \\{"mcpServers":{"odd":{"type":"http","url":"not a url"}}}
    );
    defer inspection.deinit(alloc);

    try expectServerNames(&inspection, &.{"good"});
    const issues = inspection.snapshot.configuration_issues;
    try std.testing.expectEqual(@as(usize, 2), issues.len);
    try std.testing.expect(issues[0].profile);
    try std.testing.expect(std.mem.startsWith(u8, issues[0].message, "~/.fx/mcp.json server 'bad' was skipped"));
    try std.testing.expect(!issues[1].profile);
    try std.testing.expectEqualStrings(".mcp.json server 'odd' was skipped: its \"url\" isn't valid.", issues[1].message);
}

test "a misspelled key of the profile stays a warning and adds no issue, and the entries under the real key still show" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var inspection = try inspectionOf(
        alloc,
        &tmp,
        \\{"mcp":{"good":{"type":"http","url":"http://127.0.0.1:1/mcp"}},"mcp_servers":{"typo":{"command":"x"}}}
    ,
        null,
    );
    defer inspection.deinit(alloc);

    try expectServerNames(&inspection, &.{"good"});
    try std.testing.expectEqual(@as(usize, 0), inspection.snapshot.configuration_issues.len);
    switch (inspection.profile_diagnostic) {
        .warning => |warning| try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.suspicious_server_key, warning.cause),
        else => return error.TestExpectedWarning,
    }
}

test "a profile that is not JSON still fails the inspection with its error, and the profile diagnostic says a bad entry is no failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var inspection = try inspectionOf(alloc, &tmp, "{ nope", null);
    defer inspection.deinit(alloc);
    try std.testing.expectEqualStrings("McpConfigInvalidJson", inspection.inspection_error orelse return error.TestExpectedError);
    try expectServerNames(&inspection, &.{});

    var other = std.testing.tmpDir(.{});
    defer other.cleanup();
    try other.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try writeTempFile(&other, "home/.fx/mcp.json",
        \\{"mcp":{"bad":{"type":"http","url":"http://example.com/mcp"}}}
    );
    const home = try tmpDirPath(alloc, other.dir, "home");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    try std.testing.expect(try inspectProfileConfig(alloc) == .clear);
}

test "MCP config diagnostic propagates allocation failure" {
    const alloc = testing_allocator.no_resize;
    const test_home = try TestHome.install(alloc, "/tmp");
    defer test_home.deinit();

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        inspectProfileConfig(failing.allocator()),
    );
}

test "MCP config diagnostic preserves parser allocation failure" {
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        project_config.parseProfileServers(failing.allocator(), "{\"mcp\":{}}", null),
    );
}

test "workspace MCP loading expands command args environment and HTTP headers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"local":{"command":"${MCP_COMMAND}","args":["--token=${MCP_TOKEN}","${MCP_OPTIONAL:-fallback}"],"env":{"TOKEN":"${MCP_TOKEN}"}},"remote":{"type":"http","url":"https://example.test/mcp","headers":{"X-MCP-Token":"Bearer ${MCP_TOKEN}"}}}}
    );
    const workspace_root = try tmpDirPath(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const environment = try TestHome.install(alloc, "/tmp");
    defer environment.deinit();
    try environment.map.put("MCP_COMMAND", "node");
    try environment.map.put("MCP_TOKEN", "secret-value");
    var approved_names = [_][]u8{ @constCast("local"), @constCast("remote") };

    var result = try workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        .{ .approved = &approved_names },
    );
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), result.configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.items.len);
    const local = result.configs.items[0];
    try std.testing.expectEqualStrings("node", local.command.?);
    try std.testing.expectEqualStrings("--token=secret-value", local.args[0]);
    try std.testing.expectEqualStrings("fallback", local.args[1]);
    try std.testing.expectEqualStrings("secret-value", local.env[0].value);
    const remote = result.configs.items[1];
    try std.testing.expectEqualStrings("Bearer secret-value", remote.headers[0].value);
}

test "fx mcp approve saves the approval of a project server" {
    const alloc = std.testing.allocator;
    const mcp_verbs = @import("../core/mcp_host/verbs.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try writeTempFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"fixture":{"command":"fixture-server"}}}
    );
    const home = try tmpDirPath(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace_root = try tmpDirPath(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    // Sign-ins go to a file under the test home, never the user's Keychain.
    try test_home.map.put("FX_DISABLE_KEYCHAIN", "1");

    // `fx mcp` signals servers for exit when it is done, which would stop
    // every later test from starting one; this host is destroyed instead.
    const Hosts = struct {
        workspace_root: []const u8,

        fn get(context: *anyopaque, notify: ?mcp_verbs.Notify) anyerror!?*mcp_host.Host {
            const self: *@This() = @ptrCast(@alignCast(context));
            return loadHost(std.testing.allocator, self.workspace_root, @import("tools.zig").registry, .{ .notify = notify });
        }

        fn release(_: *anyopaque, h: *mcp_host.Host) void {
            h.destroy();
        }

        fn changed(_: *anyopaque) void {}
    };
    var hosts: Hosts = .{ .workspace_root = workspace_root };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(alloc);
    defer err.deinit();

    const code = mcp_verbs.run(.{
        .gpa = alloc,
        .out = &out.writer,
        .err = &err.writer,
        .surface = .cli,
        .home = home,
        .workspace_root = workspace_root,
        .hosts = .{ .context = &hosts, .get = Hosts.get, .release = Hosts.release, .changed = Hosts.changed },
        .agent_is_fx = false,
    }, &.{ "approve", "fixture" });
    try std.testing.expectEqualStrings("", err.written());
    try std.testing.expectEqualStrings("Approved fixture, which runs: fixture-server\n", out.written());
    try std.testing.expectEqual(@as(u8, 0), code);

    var choices = try config_runtime.loadProjectMcpChoices(alloc, workspace_root);
    defer choices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), choices.choices.approved.len);
    const split = project_config.splitEntry(choices.choices.approved[0]);
    try std.testing.expectEqualStrings("fixture", split.name);
    try std.testing.expect(split.hash != 0);
}

test "a profile config fx can't read fails with an error named for the file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpDirPath(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try tmp.dir.symLink(io_mod.getIo(), "loop.json", "loop.json", .{ .is_directory = false });
    const loop = try std.Io.Dir.path.join(alloc, &.{ root, "loop.json" });
    defer alloc.free(loop);
    try std.testing.expectError(error.McpConfigLinkLoop, readProfile(alloc, loop, null));

    const big = try alloc.alloc(u8, 1024 * 1024 + 1);
    defer alloc.free(big);
    @memset(big, ' ');
    try writeTempFile(&tmp, "big.json", big);
    const big_path = try std.Io.Dir.path.join(alloc, &.{ root, "big.json" });
    defer alloc.free(big_path);
    try std.testing.expectError(error.McpConfigTooLarge, readProfile(alloc, big_path, null));
}

test "loadConfigFromJson parses canonical local config with command array" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"myserver":{"type":"local","command":["node","server.js"]}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(mcp_contract.McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("myserver", configs.items[0].name);
    try std.testing.expectEqualStrings("node", configs.items[0].command.?);
    try std.testing.expectEqual(@as(usize, 1), configs.items[0].args.len);
    try std.testing.expectEqualStrings("server.js", configs.items[0].args[0]);
    try std.testing.expect(configs.items[0].enabled);
}

test "loadConfigFromJson parses local config with environment enabled and args" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"everything":{"type":"local","command":["npx","-y","@modelcontextprotocol/server-everything"],"enabled":false,"environment":{"TOKEN":"abc"}}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("everything", configs.items[0].name);
    try std.testing.expectEqual(mcp_contract.McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("npx", configs.items[0].command.?);
    try std.testing.expectEqual(@as(usize, 2), configs.items[0].args.len);
    try std.testing.expectEqualStrings("-y", configs.items[0].args[0]);
    try std.testing.expectEqualStrings("@modelcontextprotocol/server-everything", configs.items[0].args[1]);
    try std.testing.expectEqual(@as(usize, 1), configs.items[0].env.len);
    try std.testing.expectEqualStrings("TOKEN", configs.items[0].env[0].key);
    try std.testing.expectEqualStrings("abc", configs.items[0].env[0].value);
    try std.testing.expect(!configs.items[0].enabled);
}

test "loadConfigFromJson returns empty for empty config" {
    const alloc = std.testing.allocator;
    var configs = try project_config.parseProfileServers(alloc, "{}", null);
    defer freeConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 0), configs.items.len);
}

test "loadConfigFromJson reports invalid json" {
    try std.testing.expectError(
        error.McpConfigInvalidJson,
        project_config.parseProfileServers(std.testing.allocator, "{not json", null),
    );
}

test "loadConfigFromJson parses stdio type as stdio" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"stdio_server":{"type":"stdio","command":["node","server.js"]}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(mcp_contract.McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("node", configs.items[0].command.?);
}

test "profile required policy defaults to optional" {
    const alloc = std.testing.allocator;
    var configs = try project_config.parseProfileServers(
        alloc,
        "{\"mcp\":{\"optional\":{\"type\":\"stdio\",\"command\":[\"node\"]},\"required\":{\"type\":\"stdio\",\"command\":[\"node\"],\"required\":true}}}",
        null,
    );
    defer freeConfigs(alloc, &configs);
    const optional_config = for (configs.items) |*config| {
        if (std.mem.eql(u8, config.name, "optional")) break config;
    } else return error.TestExpectedNonNull;
    const required_config = for (configs.items) |*config| {
        if (std.mem.eql(u8, config.name, "required")) break config;
    } else return error.TestExpectedNonNull;
    try std.testing.expect(!optional_config.required);
    try std.testing.expect(required_config.required);
    try std.testing.expectEqual(mcp_contract.ConfigSource.profile, optional_config.source);
    try std.testing.expectEqual(mcp_contract.ConfigScope.profile, optional_config.scope);
}

test "an edit keeps a server's \"shared\": false, and leaves the default unwritten" {
    const alloc = std.testing.allocator;
    const before =
        \\{"mcp":{"own":{"command":["node"],"shared":false}}}
    ;
    const after = try config_file.add(alloc, .profile, before, "added", .{ .stdio = .{ .command = "node" } });
    defer alloc.free(after);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, after, "\"shared\": false"));
    var configs = try project_config.parseProfileServers(alloc, after, null);
    defer freeConfigs(alloc, &configs);
    const own_config = for (configs.items) |*config| {
        if (std.mem.eql(u8, config.name, "own")) break config;
    } else return error.TestExpectedNonNull;
    const added_config = for (configs.items) |*config| {
        if (std.mem.eql(u8, config.name, "added")) break config;
    } else return error.TestExpectedNonNull;
    try std.testing.expect(!own_config.shared);
    try std.testing.expect(added_config.shared);
}

test "profile config reports invalid required policy" {
    try std.testing.expectError(
        error.McpConfigInvalidRequired,
        project_config.parseProfileServers(
            std.testing.allocator,
            "{\"mcp\":{\"server\":{\"command\":[\"node\"],\"required\":\"yes\"}}}",
            null,
        ),
    );
}

test "loadConfigFromJson parses string command with args" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"string_command":{"type":"local","command":"node","args":["server.js","--flag"]}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(mcp_contract.McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("node", configs.items[0].command.?);
    try std.testing.expectEqual(@as(usize, 2), configs.items[0].args.len);
    try std.testing.expectEqualStrings("server.js", configs.items[0].args[0]);
    try std.testing.expectEqualStrings("--flag", configs.items[0].args[1]);
}

test "loadConfigFromJson parses sse config with url" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"remote":{"type":"sse","url":"https://mcp.example.com/rpc","enabled":true,"startup_timeout_ms":2500,"operation_timeout_ms":5000}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("remote", configs.items[0].name);
    try std.testing.expectEqual(mcp_contract.McpTransport.sse, configs.items[0].transport);
    try std.testing.expectEqualStrings("https://mcp.example.com/rpc", configs.items[0].url.?);
    try std.testing.expect(configs.items[0].enabled);
    try std.testing.expectEqual(
        @as(u32, 2500),
        configs.items[0].startup_timeout_ms,
    );
    try std.testing.expectEqual(
        @as(u32, 5000),
        configs.items[0].operation_timeout_ms,
    );
}

test "loadConfigFromJson preserves HTTP identity headers and timeouts" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","headers":{"X-Workspace":"one"},"startup_timeout_ms":2500,"operation_timeout_ms":5000}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("api", configs.items[0].name);
    try std.testing.expectEqual(mcp_contract.McpTransport.http, configs.items[0].transport);
    try std.testing.expectEqualStrings("https://api.example.com/mcp", configs.items[0].url.?);
    try std.testing.expectEqualStrings("X-Workspace", configs.items[0].headers[0].name);
    try std.testing.expectEqualStrings("one", configs.items[0].headers[0].value);
    try std.testing.expectEqual(@as(u32, 2500), configs.items[0].startup_timeout_ms);
    try std.testing.expectEqual(@as(u32, 5000), configs.items[0].operation_timeout_ms);
}

test "remote config keeps credential references and OAuth policy without secrets" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","header_env":{"X-Workspace":"MCP_WORKSPACE"},"bearer_token_env":"MCP_TOKEN","oauth":{"resource":"https://api.example.com/mcp","issuer":"https://login.example.com","client_id":"fx-client","client_secret_env":"MCP_CLIENT_SECRET","client_metadata_url":"https://client.example/fx.json","scopes":["tools.read","tools.call"]}}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    const config = configs.items[0];
    try std.testing.expectEqual(@as(usize, 1), config.header_env.len);
    try std.testing.expectEqualStrings("X-Workspace", config.header_env[0].name);
    try std.testing.expectEqualStrings("MCP_WORKSPACE", config.header_env[0].env);
    try std.testing.expectEqualStrings("MCP_TOKEN", config.bearer_token_env.?);
    const auth = config.auth.?;
    try std.testing.expectEqualStrings(
        "https://api.example.com/mcp",
        auth.resource.?,
    );
    try std.testing.expectEqualStrings("fx-client", auth.client_id.?);
    try std.testing.expectEqualStrings("MCP_CLIENT_SECRET", auth.client_secret_env.?);
    try std.testing.expectEqual(@as(usize, 2), auth.scopes.len);
    try std.testing.expectEqual(@as(?u16, null), auth.callback_port);
}

test "remote config keeps a pinned OAuth callback port" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"slack":{"type":"http","url":"https://mcp.slack.com/mcp","oauth":{"client_id":"fx-client","callback_port":3118}}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    const auth = configs.items[0].auth.?;
    try std.testing.expectEqualStrings("fx-client", auth.client_id.?);
    try std.testing.expectEqual(@as(?u16, 3118), auth.callback_port);
}

test "profile config rejects out-of-range OAuth callback ports" {
    const cases = [_][]const u8{
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":null}}}}
        ,
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":0}}}}
        ,
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":65536}}}}
        ,
        \\{"mcp":{"api":{"type":"http","url":"https://api.example.com/mcp","oauth":{"callback_port":"3118"}}}}
        ,
    };
    for (cases) |json| {
        try std.testing.expectError(
            error.McpConfigInvalidOAuth,
            project_config.parseProfileServers(std.testing.allocator, json, null),
        );
    }
}

test "profile config rejects a mixed set containing invalid client metadata URLs" {
    const json =
        \\{"mcp":{"loopback":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"http://127.0.0.1:4321/client.json"}},"pathless":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example"}},"root":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/"}},"valid":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/fx.json"}}}}
    ;
    try std.testing.expectError(
        error.McpConfigInvalidOAuth,
        project_config.parseProfileServers(std.testing.allocator, json, null),
    );
}

test "profile config reports literal authorization secrets" {
    try std.testing.expectError(
        error.McpConfigAuthorizationHeader,
        project_config.parseProfileServers(
            std.testing.allocator,
            \\{"mcp":{"unsafe":{"type":"http","url":"https://api.example.com/mcp","headers":{"Authorization":"Bearer secret-value"}}}}
        ,
            null,
        ),
    );
}

test "loadConfigFromJson rejects a mixed set containing insecure HTTP endpoints" {
    const json =
        \\{"mcp":{"insecure":{"type":"http","url":"http://example.com/mcp"},"reserved":{"type":"http","url":"https://api.example.com/mcp","headers":{"Mcp-Method":"override"}},"valid":{"type":"http","url":"http://localhost:4321/mcp"}}}
    ;
    try std.testing.expectError(
        error.McpConfigInvalidUrl,
        project_config.parseProfileServers(std.testing.allocator, json, null),
    );
}

test "loadConfigFromJson reports sse config without url" {
    const json =
        \\{"mcp":{"broken":{"type":"sse"}}}
    ;
    try std.testing.expectError(
        error.McpConfigMissingUrl,
        project_config.parseProfileServers(std.testing.allocator, json, null),
    );
}

test "loadConfigFromJson parses mixed stdio and sse configs" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"local":{"type":"local","command":["node","server.js"]},"remote":{"type":"sse","url":"https://mcp.example.com"}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 2), configs.items.len);
    try std.testing.expectEqual(mcp_contract.McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("local", configs.items[0].name);
    try std.testing.expectEqual(mcp_contract.McpTransport.sse, configs.items[1].transport);
    try std.testing.expectEqualStrings("remote", configs.items[1].name);
}

test "a profile file with stdio and sse servers loads their transports, commands, urls and enabled flags" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "mcp.json");
    defer alloc.free(path);

    try writeTempFile(&tmp, "mcp.json",
        \\{"mcp":{"local":{"type":"local","command":["node","server.js"],"enabled":false},"remote":{"type":"sse","url":"https://mcp.example.com","enabled":true}}}
    );

    var reloaded = try readProfile(alloc, path, null);
    defer freeConfigs(alloc, &reloaded);

    try std.testing.expectEqual(@as(usize, 2), reloaded.items.len);
    try std.testing.expectEqual(mcp_contract.McpTransport.stdio, reloaded.items[0].transport);
    try std.testing.expectEqualStrings("node", reloaded.items[0].command.?);
    try std.testing.expect(!reloaded.items[0].enabled);
    try std.testing.expectEqual(mcp_contract.McpTransport.sse, reloaded.items[1].transport);
    try std.testing.expectEqualStrings("https://mcp.example.com", reloaded.items[1].url.?);
}

test "a profile file with an http server loads its identity and headers" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmpRoot(alloc, tmp);
    defer alloc.free(root);
    const path = try tmpPath(alloc, root, "mcp.json");
    defer alloc.free(path);

    try writeTempFile(&tmp, "mcp.json",
        \\{"mcp":{"local":{"type":"local","command":["node"]},"remote":{"type":"http","url":"https://api.example.com/mcp","headers":{"X-Workspace":"one"}}}}
    );

    var reloaded = try readProfile(alloc, path, null);
    defer freeConfigs(alloc, &reloaded);
    try std.testing.expectEqual(@as(usize, 2), reloaded.items.len);
    try std.testing.expectEqual(mcp_contract.McpTransport.http, reloaded.items[1].transport);
    try std.testing.expectEqualStrings("https://api.example.com/mcp", reloaded.items[1].url.?);
    try std.testing.expectEqualStrings("X-Workspace", reloaded.items[1].headers[0].name);
    try std.testing.expectEqualStrings("one", reloaded.items[1].headers[0].value);
}

test "loadConfigFromJson parses env alias when environment is absent" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"server":{"type":"local","command":["node"],"env":{"TOKEN":"alias"}}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(@as(usize, 1), configs.items[0].env.len);
    try std.testing.expectEqualStrings("TOKEN", configs.items[0].env[0].key);
    try std.testing.expectEqualStrings("alias", configs.items[0].env[0].value);
}

test "loadConfigFromJson prefers environment over env alias" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"server":{"type":"local","command":["node"],"environment":{"TOKEN":"primary"},"env":{"TOKEN":"alias"}}}}
    ;
    var configs = try project_config.parseProfileServers(alloc, json, null);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(@as(usize, 1), configs.items[0].env.len);
    try std.testing.expectEqualStrings("primary", configs.items[0].env[0].value);
}

test "loadConfigFromJson reports non-string environment values" {
    const json =
        \\{"mcp":{"server":{"type":"local","command":["node"],"environment":{"TOKEN":123}}}}
    ;
    try std.testing.expectError(
        error.McpConfigInvalidEnvironment,
        project_config.parseProfileServers(std.testing.allocator, json, null),
    );
}

test "stdio lifecycle policy parses defaults and explicit values" {
    const alloc = std.testing.allocator;
    var defaults = try project_config.parseProfileServers(
        alloc,
        "{\"mcp\":{\"default\":{\"type\":\"local\",\"command\":[\"node\"]}}}",
        null,
    );
    defer freeConfigs(alloc, &defaults);
    try std.testing.expectEqual(
        mcp_contract.default_startup_timeout_ms,
        defaults.items[0].startup_timeout_ms,
    );
    try std.testing.expectEqual(
        mcp_contract.default_operation_timeout_ms,
        defaults.items[0].operation_timeout_ms,
    );
    try std.testing.expectEqual(
        mcp_contract.default_restart_limit,
        defaults.items[0].restart_limit,
    );

    var explicit = try project_config.parseProfileServers(
        alloc,
        "{\"mcp\":{\"bounded\":{\"type\":\"stdio\",\"command\":[\"node\"],\"startup_timeout_ms\":125,\"operation_timeout_ms\":250,\"restart_limit\":2}}}",
        null,
    );
    defer freeConfigs(alloc, &explicit);
    try std.testing.expectEqual(@as(u32, 125), explicit.items[0].startup_timeout_ms);
    try std.testing.expectEqual(@as(u32, 250), explicit.items[0].operation_timeout_ms);
    try std.testing.expectEqual(@as(u8, 2), explicit.items[0].restart_limit);
}

test "invalid stdio lifecycle policy reports its field" {
    for ([_]struct { json: []const u8, expected: anyerror }{
        .{ .json = "{\"mcp\":{\"bad\":{\"type\":\"local\",\"command\":[\"node\"],\"startup_timeout_ms\":0}}}", .expected = error.McpConfigInvalidStartupTimeout },
        .{ .json = "{\"mcp\":{\"bad\":{\"type\":\"local\",\"command\":[\"node\"],\"operation_timeout_ms\":\"slow\"}}}", .expected = error.McpConfigInvalidOperationTimeout },
        .{ .json = "{\"mcp\":{\"bad\":{\"type\":\"local\",\"command\":[\"node\"],\"restart_limit\":256}}}", .expected = error.McpConfigInvalidRestartLimit },
    }) |case| {
        try std.testing.expectError(
            case.expected,
            project_config.parseProfileServers(std.testing.allocator, case.json, null),
        );
    }
}

test "freeConfigs accepts an empty ArrayList" {
    const alloc = std.testing.allocator;
    var configs: std.ArrayList(McpServerConfig) = .empty;
    freeConfigs(alloc, &configs);
}

test "a reload waits at its hook after it read the config, and one cancelled there fails with error.Canceled and changes no host" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"}}}" });
    const h = (try loadHost(alloc, workspace, @import("tools.zig").registry, .{})) orelse return error.TestExpectedNonNull;
    defer {
        h.retire();
        h.destroy();
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"},\"b\":{\"command\":\"true\"}}}" });

    // The hook a reload off the UI thread waits at: here it says fx closes, as it does once exit cancels the reload.
    const Hook = struct {
        cancelled: bool,
        calls: usize = 0,

        fn wait(context: *anyopaque) error{Canceled}!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (self.cancelled) return error.Canceled;
        }
    };
    var hook: Hook = .{ .cancelled = true };
    const extras: mcp_host.Extras = .{ .reuse = h, .before_change = .{ .context = &hook, .wait = Hook.wait } };
    try std.testing.expectError(error.Canceled, loadHost(alloc, workspace, @import("tools.zig").registry, extras));
    try std.testing.expectEqual(@as(usize, 1), hook.calls);
    try std.testing.expectEqual(@as(usize, 1), h.runtime.servers().len);

    // A config with no server left is not taken either.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{}" });
    try std.testing.expectError(error.Canceled, loadHost(alloc, workspace, @import("tools.zig").registry, extras));
    try std.testing.expectEqual(@as(usize, 1), h.runtime.servers().len);

    // Once the hook lets it go, the same reload takes the change in place.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"},\"b\":{\"command\":\"true\"}}}" });
    hook.cancelled = false;
    const next = try loadHost(alloc, workspace, @import("tools.zig").registry, extras);
    try std.testing.expect(next == h);
    try std.testing.expectEqual(@as(usize, 2), h.runtime.servers().len);
}

test "a load stamps the bytes it read: the files' stamp while they stay so, not once a server goes after the read, and also when it fails" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    // No file yet.
    var empty: ?u64 = null;
    var none = try loadNativeConfigsStamped(alloc, workspace, &empty, false);
    none.deinit(alloc);
    try std.testing.expectEqual(configStamp(alloc, home, workspace), empty.?);

    // Every input: the profile, and the project's file and its approval.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"},\"b\":{\"command\":\"true\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"p\":{\"command\":\"true\"}}}" });
    var parsed_p = try workspace_config.load(alloc, workspace, .workspace, .{});
    defer parsed_p.deinit(alloc);
    const pinned_p = try project_config.formatEntry(alloc, "p", parsed_p.configs.items[0].fingerprint);
    defer alloc.free(pinned_p);
    var save_p = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve = pinned_p });
    defer save_p.deinit(alloc);
    try std.testing.expect(save_p == .outcome);
    const before = configStamp(alloc, home, workspace);

    // Once the load read the config, before it applies the change, `fx mcp remove b` runs in another session.
    const Remove = struct {
        dir: std.Io.Dir,

        fn wait(context: *anyopaque) error{Canceled}!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.dir.writeFile(io_mod.getIo(), .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"}}}" }) catch return error.Canceled;
        }
    };
    var remove: Remove = .{ .dir = tmp.dir };
    var read: ?u64 = null;
    const extras: mcp_host.Extras = .{ .before_change = .{ .context = &remove, .wait = Remove.wait }, .read_stamp = &read };
    const h = (try loadHost(alloc, workspace, @import("tools.zig").registry, extras)) orelse return error.TestExpectedNonNull;
    defer {
        h.retire();
        h.destroy();
    }
    // The host runs `b`, and its stamp says it read `b`: the files' stamp is not it now, so the next check loads.
    const has_b = for (h.runtime.servers()) |s| {
        if (std.mem.eql(u8, s.name, "b")) break true;
    } else false;
    try std.testing.expect(has_b);
    try std.testing.expectEqual(before, read.?);
    try std.testing.expect(configStamp(alloc, home, workspace) != before);

    // A profile that is not JSON fails the load, which still stamps it: the files' stamp while it stays so.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{" });
    var failed: ?u64 = null;
    if (loadNativeConfigsStamped(alloc, workspace, &failed, false)) |loaded| {
        var unexpected = loaded;
        unexpected.deinit(alloc);
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectEqual(configStamp(alloc, home, workspace), failed.?);

    // Settings fx can't read: the choices stamp as their error, and the project's file, not read then, as it is.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "[]" });
    var no_choices: ?u64 = null;
    var without = try loadNativeConfigsStamped(alloc, workspace, &no_choices, false);
    without.deinit(alloc);
    try std.testing.expectEqual(configStamp(alloc, home, workspace), no_choices.?);
}

test "traceChoiceDiagnostics emits lines only when mcp scope is enabled" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    const diagnostics = [_]project_config.WorkspaceDiagnostic{.{
        .cause = .approved_rejected_overlap,
        .server_name = @constCast("overlap-srv"),
    }};

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();

    traceChoiceDiagnostics(&diagnostics);

    try debug_trace.configureForTestWithScopes(alloc, trace_path, "paint");
    traceChoiceDiagnostics(&diagnostics);
    debug_trace.shutdown();
    const filtered_trace = try tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(filtered_trace);
    try std.testing.expectEqualStrings("", filtered_trace);

    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp");
    traceChoiceDiagnostics(&diagnostics);
    debug_trace.shutdown();
    const enabled_trace = try tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(enabled_trace);
    try std.testing.expect(std.mem.find(u8, enabled_trace, "[mcp] workspace MCP choice diagnostic cause=approved_rejected_overlap server=overlap-srv") != null);
}

const testing_cancel = struct {
    /// `file_read` answers both a positional read and a streaming one.
    const Call = enum { open_dir, stat_file, file_read };

    const Plan = struct {
        /// The first call of this kind whose path contains `cancel_path`, or is `cancel_path` when `exact`, reports
        /// `error.Canceled`, or with `answer` `.denied` a plain error.
        cancel: Call,
        cancel_path: []const u8 = "",
        exact: bool = false,
        answer: enum { canceled, denied } = .canceled,
        canceled: bool = false,
        recancels: u32 = 0,
        /// The calls this Io answered after it reported the cancel or the plain error.
        calls_after_cancel: u32 = 0,
    };

    var plan: *Plan = undefined;
    var vtable: std.Io.VTable = undefined;

    /// The plan stays in use until the next call.
    fn io(p: *Plan) std.Io {
        plan = p;
        vtable = std.testing.io.vtable.*;
        vtable.recancel = recancel;
        vtable.dirOpenDir = dirOpenDir;
        vtable.dirStatFile = dirStatFile;
        vtable.fileReadPositional = fileReadPositional;
        vtable.operate = operate;
        return .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    }

    const Answer = enum { pass, cancel, fail };

    fn answer(call: Call, path: []const u8) Answer {
        if (plan.canceled) plan.calls_after_cancel += 1;
        const matches = if (plan.exact) std.mem.eql(u8, path, plan.cancel_path) else std.mem.find(u8, path, plan.cancel_path) != null;
        if (!plan.canceled and call == plan.cancel and matches) {
            plan.canceled = true;
            return if (plan.answer == .canceled) .cancel else .fail;
        }
        return .pass;
    }

    const base = std.testing.io;

    /// The plan's answer for a stat of `path` where the stat skips the Io's own `dirStatFile`
    /// (`io_mod.stat_check_for_test`, as on macOS), as `dirStatFile` gives it.
    fn statCheck(path: []const u8) std.Io.Dir.StatFileError!void {
        return switch (answer(.stat_file, path)) {
            .pass => {},
            .cancel => error.Canceled,
            .fail => error.AccessDenied,
        };
    }

    fn recancel(_: ?*anyopaque) void {
        plan.recancels += 1;
    }

    fn dirOpenDir(u: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.OpenOptions) std.Io.Dir.OpenError!std.Io.Dir {
        return switch (answer(.open_dir, sub_path)) {
            .pass => base.vtable.dirOpenDir(u, dir, sub_path, options),
            .cancel => error.Canceled,
            .fail => error.AccessDenied,
        };
    }

    fn dirStatFile(u: ?*anyopaque, dir: std.Io.Dir, sub_path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        return switch (answer(.stat_file, sub_path)) {
            .pass => base.vtable.dirStatFile(u, dir, sub_path, options),
            .cancel => error.Canceled,
            .fail => error.AccessDenied,
        };
    }

    fn fileReadPositional(u: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        return switch (answer(.file_read, "")) {
            .pass => base.vtable.fileReadPositional(u, file, data, offset),
            .cancel => error.Canceled,
            .fail => error.AccessDenied,
        };
    }

    fn operate(u: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation == .file_read_streaming) switch (answer(.file_read, "")) {
            .pass => {},
            .cancel => return error.Canceled,
            .fail => return .{ .file_read_streaming = error.InputOutput },
        };
        return base.vtable.operate(u, operation);
    }
};

test "the MCP config reload keeps a cancel at every catch it goes on from, and passes it up from the project's file" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"p\":{\"command\":\"true\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    const Case = struct {
        name: []const u8,
        plan: testing_cancel.Plan,
        /// Runs `configStamp` in place of the load.
        stamp: bool = false,
        /// The load ends with the cancel in place of going on.
        passes_up: bool = false,
        /// With a plain error in place of the cancel, the load fails too.
        denied_fails: bool = false,
        /// The case writes the profile's `mcp.json`, or `settings.json`, first, so the load reads it.
        profile: bool = false,
        settings: bool = false,
    };
    const cases = [_]Case{
        // The project's MCP choices: the settings store opens the home folder first.
        .{ .name = "choices", .plan = .{ .cancel = .open_dir, .cancel_path = home, .exact = true } },
        // A regular file's open (`io_mod.openExistingRegularFile`) checks the file first, with a stat.
        .{ .name = "project file open", .plan = .{ .cancel = .stat_file, .cancel_path = ".mcp.json" }, .passes_up = true },
        // The profile's `mcp.json` is the load's first read; it passes the cancel up.
        .{ .name = "profile read", .plan = .{ .cancel = .file_read }, .passes_up = true, .denied_fails = true, .profile = true },
        // `settings.json`, the first read of the choices, passes the cancel up to the choices catch.
        .{ .name = "settings read", .plan = .{ .cancel = .file_read }, .settings = true },
        .{ .name = "project file read", .plan = .{ .cancel = .file_read }, .passes_up = true },
        // The stamps of the files as they are now: the project's, the profile's, and the choices.
        .{ .name = "project stamp", .plan = .{ .cancel = .stat_file, .cancel_path = ".mcp.json" }, .stamp = true },
        .{ .name = "profile stamp", .plan = .{ .cancel = .stat_file, .cancel_path = ".fx/mcp.json" }, .stamp = true },
        .{ .name = "choices stamp", .plan = .{ .cancel = .open_dir, .cancel_path = home, .exact = true }, .stamp = true },
    };
    // Where a stat skips the Io's own `dirStatFile`, as on macOS, the same plan answers it.
    io_mod.stat_check_for_test = &testing_cancel.statCheck;
    defer io_mod.stat_check_for_test = null;
    for (cases) |case| for ([_]@TypeOf(case.plan.answer){ .canceled, .denied }) |answer| {
        errdefer std.debug.print("case: {s}, answer: {t}\n", .{ case.name, answer });
        if (case.profile) try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{}}" });
        if (case.settings) try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{}" });
        var plan = case.plan;
        plan.answer = answer;
        const previous = io_mod.replaceIoForTest(testing_cancel.io(&plan));
        defer io_mod.restoreIoForTest(previous);
        const ends = (case.passes_up and answer == .canceled) or (case.denied_fails and answer == .denied);
        // The reload job always asks for the stamp of what the load read (`app_mcp_reload_job.zig`).
        var read_stamp: ?u64 = null;
        if (case.stamp) {
            _ = configStamp(alloc, home, workspace);
        } else if (loadNativeConfigsStamped(alloc, workspace, &read_stamp, false)) |loaded| {
            var done = loaded;
            done.deinit(alloc);
            try std.testing.expect(!ends);
            try std.testing.expect(read_stamp != null);
        } else |err| {
            try std.testing.expect(ends);
            if (answer == .canceled) {
                // A load that a cancel ends stamps nothing and touches the disk no more.
                try std.testing.expectEqual(error.Canceled, err);
                try std.testing.expectEqual(@as(?u64, null), read_stamp);
                try std.testing.expectEqual(@as(u32, 0), plan.calls_after_cancel);
            } else {
                // A load that fails otherwise stamps what it read, and the inputs it did not get to as they are now.
                try std.testing.expect(err != error.Canceled);
                try std.testing.expect(read_stamp != null);
            }
        }
        try std.testing.expect(plan.canceled);
        // A catch that goes on asks for the cancel again; one that passes it up leaves that to its caller.
        try std.testing.expectEqual(@as(u32, if (answer == .canceled and !case.passes_up) 1 else 0), plan.recancels);
        // The next case reads no file of this one.
        if (case.profile) try tmp.dir.deleteFile(io, "home/.fx/mcp.json");
        if (case.settings) try tmp.dir.deleteFile(io, "home/.fx/settings.json");
    };
}

test "inspectLocalConfig suppresses .mcp.json file diagnostics when profile settings.json fails to load" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace/.mcp.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "{not json" });

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    var inspection = try inspectLocalConfig(alloc, workspace);
    defer inspection.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), inspection.snapshot.configuration_issues.len);
}

test "pinLegacyWorkspaceConfigs demotes concurrently rejected or changed servers and keeps pre-migration stamp" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"},\"b\":{\"command\":\"true\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    var initial_ws = try workspace_config.load(alloc, workspace, .workspace, .{});
    defer initial_ws.deinit(alloc);
    const fp_a = initial_ws.configs.items[0].fingerprint;
    const pin_a = try project_config.formatEntry(alloc, "a", fp_a);
    defer alloc.free(pin_a);
    var old_approved = [_][]u8{ pin_a, @constCast("b") };
    const old_choices: project_config.ProjectMcpChoices = .{ .approved = &old_approved };

    // Case 1: `a` is concurrently rejected on disk while `b` is still legacy.
    var seed_b = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve = "b" });
    defer seed_b.deinit(alloc);
    var seed_rej = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .reject = "a" });
    defer seed_rej.deinit(alloc);
    var ws1 = try workspace_config.load(alloc, workspace, .workspace, old_choices);
    defer ws1.deinit(alloc);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.approved, ws1.configs.items[0].workspace_admission.?);
    try std.testing.expect(try pinLegacyWorkspaceConfigs(alloc, home, workspace, old_choices, ws1.configs.items));
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.rejected, ws1.configs.items[0].workspace_admission.?);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.approved, ws1.configs.items[1].workspace_admission.?);

    // Case 2: `a` is concurrently changed to a different pin on disk while `b` is still legacy.
    var reset = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .reset);
    defer reset.deinit(alloc);
    const other_pin_a = try project_config.formatEntry(alloc, "a", fp_a ^ 2);
    defer alloc.free(other_pin_a);
    var seed_other = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve = other_pin_a });
    defer seed_other.deinit(alloc);
    var seed_b2 = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve = "b" });
    defer seed_b2.deinit(alloc);
    var ws2 = try workspace_config.load(alloc, workspace, .workspace, old_choices);
    defer ws2.deinit(alloc);
    try std.testing.expect(try pinLegacyWorkspaceConfigs(alloc, home, workspace, old_choices, ws2.configs.items));
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.pending, ws2.configs.items[0].workspace_admission.?);
    try std.testing.expect(ws2.configs.items[0].approval_changed);

    // Case 3: loadNativeConfigsStamped returns the pre-migration stamp and converges on the second call.
    var reset2 = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .reset);
    defer reset2.deinit(alloc);
    var seed_a = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve = pin_a });
    defer seed_a.deinit(alloc);
    var seed_b3 = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace, .{ .approve = "b" });
    defer seed_b3.deinit(alloc);
    const pre_stamp = configStamp(alloc, home, workspace);
    var stamp1: ?u64 = null;
    var loaded1 = try loadNativeConfigsStamped(alloc, workspace, &stamp1, true);
    defer loaded1.deinit(alloc);
    try std.testing.expectEqual(pre_stamp, stamp1.?);
    try std.testing.expect(stamp1.? != configStamp(alloc, home, workspace));
    var stamp2: ?u64 = null;
    var loaded2 = try loadNativeConfigsStamped(alloc, workspace, &stamp2, true);
    defer loaded2.deinit(alloc);
    try std.testing.expectEqual(configStamp(alloc, home, workspace), stamp2.?);
}
