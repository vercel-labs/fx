const std = @import("std");
const experiments = @import("../core/config/experiments.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");

const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");
const control_files = @import("../core/control_files/control_files.zig");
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
const mods_mod = if (build_options.libfx) struct {} else @import("../core/mods/mods.zig");

const Allocator = std.mem.Allocator;
const McpServerConfig = mcp_contract.McpServerConfig;
const McpTransport = mcp_contract.McpTransport;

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
    mod_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null,
    mods_root: if (build_options.libfx) struct {} else ?[]u8 = if (build_options.libfx) .{} else null,

    pub fn deinit(self: *NativeConfigs, alloc: Allocator) void {
        freeConfigs(alloc, &self.configs);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        if (comptime !build_options.libfx) {
            if (self.mod_pins) |*pins| pins.deinit(alloc);
            if (self.mods_root) |root| alloc.free(root);
        }
        self.* = undefined;
    }
};

/// Shared helper used by `loadNativeConfigs`, `inspectLocalConfig`, and ACP
/// `appendMcpConfigs` to load enabled mods' `"mcp"` servers under pins,
/// skipping profile-shadowed servers and cross-mod clashes. Broken mods trace
/// to `debug_trace` only so PR 2's notes are never repeated.
pub fn loadModServersForProfile(
    alloc: Allocator,
    home: []const u8,
    profile: []const McpServerConfig,
    diagnostics: ?*std.ArrayList(project_config.WorkspaceDiagnostic),
    out_pins: if (build_options.libfx) struct {} else *?mods_mod.ModPins,
    out_mods_root: if (build_options.libfx) struct {} else *?[]u8,
) error{OutOfMemory}!std.ArrayList(McpServerConfig) {
    if (comptime build_options.libfx) {
        _ = .{ home, profile, diagnostics, out_pins, out_mods_root };
        return .empty;
    }
    if (!experiments.on(.mods)) return .empty;
    const mods_dir = try profile_paths.modsDir(alloc, home);
    errdefer alloc.free(mods_dir);

    var pinned = mods_mod.loadModPins(alloc, mods_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            keepCancel(err);
            debug_trace.logf("mcp", "mod MCP pins unavailable err={t}", .{err});
            alloc.free(mods_dir);
            return .empty;
        },
    };
    errdefer pinned.deinit(alloc);

    var loaded_mods = try mods_mod.loadModMcpServersFromPins(alloc, &pinned, profile);
    errdefer loaded_mods.deinit(alloc);
    dropModsChangedSinceTheirCheck(alloc, &loaded_mods.configs);

    if (diagnostics) |diag_list| {
        for (loaded_mods.clashes) |clash| {
            const server_name = try alloc.dupe(u8, clash.server);
            errdefer alloc.free(server_name);
            var mod_list: std.Io.Writer.Allocating = .init(alloc);
            defer mod_list.deinit();
            for (clash.mods, 0..) |mod_name, idx| {
                if (idx > 0) mod_list.writer.writeAll(", ") catch return error.OutOfMemory;
                mod_list.writer.writeAll(mod_name) catch return error.OutOfMemory;
            }
            const joined = mod_list.toOwnedSlice() catch return error.OutOfMemory;
            errdefer alloc.free(joined);
            try diag_list.append(alloc, .{
                .profile = true,
                .server_name = server_name,
                .mod_list = joined,
                .cause = .mod_clash,
            });
        }
    }
    for (loaded_mods.clashes) |*clash| clash.deinit(alloc);
    if (loaded_mods.clashes.len > 0) alloc.free(loaded_mods.clashes);
    loaded_mods.clashes = &.{};

    if (out_pins.*) |*old| old.deinit(alloc);
    out_pins.* = pinned;
    if (out_mods_root.*) |old| alloc.free(old);
    out_mods_root.* = mods_dir;
    return loaded_mods.configs;
}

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
    return loadNativeConfigsStamped(alloc, workspace_root, null);
}

/// `loadNativeConfigs`, which also sets `stamp` to the stamp of what it read (`config_stamp.zig`): each input's bytes
/// as it read them, so a change after a read, such as a server another session removes while the mod pins wait,
/// reads as a change at the next check (`configStamp`). A load that fails stamps what it read, and the inputs it did
/// not get to as they are then, so the next check loads again only after a change, and the failure is said once. A
/// load that a cancel ends stamps nothing and reads nothing more: its caller keeps no stamp of a cancelled reload.
pub fn loadNativeConfigsStamped(alloc: Allocator, workspace_root: []const u8, stamp: ?*?u64) !NativeConfigs {
    var parts: config_stamp.Parts = .{};
    const home = io_mod.homeDir();
    return loadStampedParts(alloc, workspace_root, home, stamp, &parts) catch |err| {
        if (err != error.Canceled) if (stamp) |out| {
            out.* = partsOnDisk(alloc, home, workspace_root, parts).final();
        };
        return err;
    };
}

/// The body of `loadNativeConfigsStamped`, which notes in `parts` the stamp of each input it read.
fn loadStampedParts(alloc: Allocator, workspace_root: []const u8, home: ?[]const u8, stamp: ?*?u64, parts: *config_stamp.Parts) !NativeConfigs {
    var profile: std.ArrayList(McpServerConfig) = .empty;
    errdefer freeConfigs(alloc, &profile);
    var mod_configs: std.ArrayList(McpServerConfig) = .empty;
    errdefer freeConfigs(alloc, &mod_configs);
    // A profile entry fx can't read is skipped with a note, ahead of the
    // project's notes.
    var loaded: NativeConfigs = .{};
    errdefer loaded.deinit(alloc);
    if (home) |dir| {
        const config_path = try configPathFromHome(alloc, dir);
        defer alloc.free(config_path);
        profile = try readProfileStamped(alloc, config_path, &loaded.diagnostics, &parts.profile);
        if (comptime !build_options.libfx) {
            mod_configs = try loadModServersForProfile(alloc, dir, profile.items, &loaded.diagnostics, &loaded.mod_pins, &loaded.mods_root);
            // The mods as the pins took them; when they could not be pinned, none loads, and the mods stamp as
            // they are now.
            if (experiments.on(.mods)) parts.mods = if (loaded.mod_pins) |pinned| pinned.stamp else modsOnDisk(alloc, dir);
        }
    }

    var choice_load = config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        keepCancel(err);
        debug_trace.logf("mcp", "workspace MCP choices unavailable err={s}", .{@errorName(err)});
        if (home != null) parts.choices = config_stamp.failure(err);
        var empty_workspace: project_config.WorkspaceParseResult = .{};
        try mergeNativeConfigsWithMods(alloc, &loaded, &profile, &mod_configs, &empty_workspace);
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
    );
    defer workspace.deinit(alloc);
    traceWorkspaceDiagnostics(workspace.diagnostics.items);
    try mergeNativeConfigsWithMods(alloc, &loaded, &profile, &mod_configs, &workspace);
    if (stamp) |out| out.* = parts.final();
    return loaded;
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
    if (parts.mods == null) parts.mods = modsOnDisk(alloc, dir);
    return parts;
}

fn profileOnDisk(alloc: Allocator, home: []const u8) u64 {
    const path = configPathFromHome(alloc, home) catch |err| return config_stamp.failure(err);
    defer alloc.free(path);
    const read = config_file.read(alloc, path);
    defer if (read) |text| if (text) |bytes| alloc.free(bytes) else {} else |err| keepCancel(err);
    return config_stamp.file(read);
}

fn projectOnDisk(alloc: Allocator, workspace_root: []const u8) u64 {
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

/// The installed mods as they are now (`mod_pins.computeStamp`), or null where no mod loads: in libfx, or with
/// `experimental.mods` off.
fn modsOnDisk(alloc: Allocator, home: []const u8) ?u64 {
    if (comptime build_options.libfx) return null;
    if (!experiments.on(.mods)) return null;
    const mods_dir = profile_paths.modsDir(alloc, home) catch |err| return config_stamp.failure(err);
    defer alloc.free(mods_dir);
    return mods_mod.mod_pins.computeStamp(io_mod.getIo(), mods_dir);
}

/// Merges the profile's servers and the project's into `loaded`.
pub fn mergeNativeConfigs(
    alloc: Allocator,
    loaded: *NativeConfigs,
    profile: *std.ArrayList(McpServerConfig),
    workspace: *project_config.WorkspaceParseResult,
) !void {
    var empty_mods: std.ArrayList(McpServerConfig) = .empty;
    return mergeNativeConfigsWithMods(alloc, loaded, profile, &empty_mods, workspace);
}

/// Merges the profile's servers, enabled mods' servers, and the project's into
/// `loaded`: profile wins over mods, and mods win over the project. All lists
/// are consumed and the project's notes move with them so `workspace.deinit`
/// frees only its list. Both the terminal app and an ACP session that asks for
/// the profile's servers merge here (R1.4).
pub fn mergeNativeConfigsWithMods(
    alloc: Allocator,
    loaded: *NativeConfigs,
    profile: *std.ArrayList(McpServerConfig),
    mod_configs: *std.ArrayList(McpServerConfig),
    workspace: *project_config.WorkspaceParseResult,
) !void {
    try loaded.diagnostics.appendSlice(alloc, workspace.diagnostics.items);
    workspace.diagnostics.clearRetainingCapacity();
    loaded.configs = try project_config.mergeNativeWithMods(alloc, profile, mod_configs, &workspace.configs);
    // Empty, not freed memory, so a caller that frees it again on a later error frees nothing.
    profile.deinit(alloc);
    profile.* = .empty;
    mod_configs.deinit(alloc);
    mod_configs.* = .empty;
    try project_config.noteIgnoredKeys(alloc, &loaded.diagnostics, loaded.configs.items);
}

/// What a host runs from the merged servers, the one place both start from: `loadHost` and an ACP session that asks
/// for the profile's servers (`_meta.fx.profileMcpServers`) end here, so the two run the same servers (R1.4), and the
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
        const mod_name = if (c.mod_name) |m| try alloc.dupe(u8, m) else null;
        diagnostics.appendAssumeCapacity(.{ .profile = c.source != .workspace, .mod_name = mod_name, .server_name = name, .cause = .invalid_entry, .problem = .name });
        var removed = configs.orderedRemove(i);
        removed.deinit(alloc);
    }
}

/// The stamp a load reports when the control-file guard held it and it read nothing: no config's stamp is this word
/// but by a 2^-64 chance, so the owner's next refresh sees a change and loads again.
const refused_load_stamp: u64 = 0;

/// The MCP host for the workspace, or null when no server is configured and
/// there is nothing to report. Its servers start when the model first needs
/// them.
pub fn loadHost(
    alloc: Allocator,
    workspace_root: []const u8,
    builtins: tool_dispatch.Registry,
    extras: mcp_host.Extras,
) !?*mcp_host.Host {
    if (!mcp_host.configMayLoad()) {
        // The servers that run now keep running; the changed config waits for the person (put back or kept). The load
        // read nothing, so the stamp it reports matches no config, and the next refresh loads again.
        debug_trace.logf("mcp", "MCP config not loaded reason=control_file_changed kept_current={}", .{extras.reuse != null});
        if (extras.read_stamp) |stamp| stamp.* = refused_load_stamp;
        return extras.reuse;
    }
    var loaded = try loadNativeConfigsStamped(alloc, workspace_root, extras.read_stamp);
    defer loaded.deinit(alloc);
    const home = io_mod.homeDir() orelse return null;
    // Read only while the host starts.
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    try composeHostConfigs(alloc, &loaded, &.{}, &inherited);
    // A host with no servers still carries the notes saying why. Returning null
    // leaves a reused host alone so `replaceHost(null)` retires it without stopping
    // leased calls (`tests/tla/mcp_host/HostSwap.tla` NoUseOfStoppedHost); when it
    // stops after its leases end, `Runtime.shutdown` collects its mod versions
    // (`tests/tla/mods/ModServe.tla` RemovedVersionsGo).
    // Reading the config can wait on busy mod pins. A load cancelled by then
    // changes no host and leaves no pin held (`loaded` releases them).
    if (extras.before_change) |hook| try hook.wait(hook.context);
    if (loaded.configs.items.len == 0 and loaded.diagnostics.items.len == 0) return null;
    if (extras.reuse) |h| reuse: {
        // Only the servers whose config changed restart. The host owns the
        // notes either way.
        var cloned_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null;
        defer if (comptime !build_options.libfx) if (cloned_pins) |*p| p.deinit(h.gpa);
        if (comptime !build_options.libfx) {
            // Without its own copy of the pins, the reloaded host would start
            // mod servers that no pin protects, so a new host takes `loaded`'s
            // pins instead (`tests/tla/mods/ModServe.tla` ServersPinned).
            if (loaded.mod_pins) |*p| cloned_pins = p.clone(h.gpa, mods_mod.realModPinsOps()) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => {
                    debug_trace.logf("mcp", "MCP host not reloaded in place, starting a new one err={s} reason=mod pins not copied", .{@errorName(err)});
                    break :reuse;
                },
            };
        }
        if (h.reloadWithPins(
            loaded.configs.items,
            &inherited,
            try renderNotes(alloc, loaded.diagnostics.items),
            if (build_options.libfx) .{} else if (cloned_pins != null) &cloned_pins.? else null,
            if (build_options.libfx) .{} else loaded.mods_root,
        )) |_| return h else |err| {
            debug_trace.logf("mcp", "MCP host not reloaded in place, starting a new one err={s}", .{@errorName(err)});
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
        debug_trace.logf("mcp", "MCP servers run in this session reason=no fx home err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk null;
    };
    defer if (fx_home) |path| alloc.free(path);
    const h = try mcp_host.Host.create(alloc, io_mod.getIo(), loaded.configs.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = workspace_root,
        .questions = extras.questions,
        .notify = extras.notify,
        .slash_commands = extras.slash_commands,
        .idle_ms = mcp_host.idleMs(),
        .share = if (fx_home) |path| .{ .fx_home = path } else null,
        .mod_pins = if (build_options.libfx) .{} else if (loaded.mod_pins != null) &loaded.mod_pins.? else null,
        .mods_root = if (build_options.libfx) .{} else loaded.mods_root,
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

fn traceWorkspaceDiagnostics(diagnostics: []const project_config.WorkspaceDiagnostic) void {
    if (!debug_trace.isScopeEnabled("mcp")) return;
    for (diagnostics) |diagnostic| {
        var name_buf: [256]u8 = undefined;
        var variable_buf: [160]u8 = undefined;
        debug_trace.logf(
            "mcp",
            "workspace MCP config skipped cause={s} server={s} field={s} variable={s}",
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
    var mod_configs: std.ArrayList(McpServerConfig) = .empty;
    defer freeConfigs(alloc, &mod_configs);
    var mod_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null;
    defer if (comptime !build_options.libfx) if (mod_pins) |*p| p.deinit(alloc);
    var mods_root: if (build_options.libfx) struct {} else ?[]u8 = if (build_options.libfx) .{} else null;
    defer if (comptime !build_options.libfx) if (mods_root) |root| alloc.free(root);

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
        if (comptime !build_options.libfx) {
            mod_configs = try loadModServersForProfile(alloc, home, profile.items, null, &mod_pins, &mods_root);
        }
    }

    var choice_load = config_runtime.loadProjectMcpChoices(alloc, workspace_root) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var empty_workspace: std.ArrayList(McpServerConfig) = .empty;
        var fallback = project_config.mergeNativeWithMods(alloc, &profile, &mod_configs, &empty_workspace) catch return error.OutOfMemory;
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
    var workspace = workspace_config.load(
        alloc,
        workspace_root,
        .workspace,
        choice_load.choices,
    ) catch |err| workspace: {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        inspection_error = inspection_error orelse @errorName(err);
        break :workspace project_config.WorkspaceParseResult{};
    };
    defer workspace.deinit(alloc);
    var configs = project_config.mergeNativeWithMods(
        alloc,
        &profile,
        &mod_configs,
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
            debug_trace.logf("mcp", "MCP inspection not composed: environment unavailable err={s}", .{@errorName(err)});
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
        const mod_name = if (config.mod_name) |m| try alloc.dupe(u8, m) else null;
        servers[index] = .{
            .configured_name = encoded_name.bytes,
            .source = config.source,
            .scope = config.scope,
            .mod_name = mod_name,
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
        const mod_name = if (diagnostic.mod_name) |m| try alloc.dupe(u8, m) else null;
        issues[index] = .{
            .message = message,
            .profile = diagnostic.profile,
            .mod_name = mod_name,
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
/// Checked after the manifests were read, so a mod's servers start only from the tree the person accepted: a mod whose
/// tree changed before or during the read is held, and its servers are dropped (`tests/tla/control_files/ControlGuard.tla`
/// gap-load-reads-after-check).
fn dropModsChangedSinceTheirCheck(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    var index: usize = 0;
    while (index < configs.items.len) {
        const mod_name = configs.items[index].mod_name orelse {
            index += 1;
            continue;
        };
        if (control_files.mayLoadMod(mod_name)) {
            index += 1;
            continue;
        }
        debug_trace.logf("mcp", "mod MCP server dropped name={s} mod={s} reason=control_file_changed", .{ configs.items[index].name, mod_name });
        var removed = configs.orderedRemove(index);
        removed.deinit(alloc);
    }
}

pub fn readProfile(alloc: Allocator, path: []const u8, skipped: ?*std.ArrayList(project_config.WorkspaceDiagnostic)) !std.ArrayList(McpServerConfig) {
    var stamp: ?u64 = null;
    return readProfileStamped(alloc, path, skipped, &stamp);
}

/// `readProfile`, which also sets `stamp` to the stamp of the bytes it read (`config_stamp.file`), also when it fails.
fn readProfileStamped(alloc: Allocator, path: []const u8, skipped: ?*std.ArrayList(project_config.WorkspaceDiagnostic), stamp: *?u64) !std.ArrayList(McpServerConfig) {
    // The servers fx starts come from the file as the person accepted it, never from a write after the guard's check
    // (`tests/tla/control_files/ControlGuard.tla` gap-load-reads-after-check).
    control_files.checkBeforeLoad();
    const read = config_file.read(alloc, path);
    // The stamp is of the disk, so a reload waits for the disk to change again; a guard decision reloads on its own
    // (`App.reapplyControlFiles`).
    stamp.* = config_stamp.file(read);
    const disk: ?[]u8 = read catch null;
    switch (try control_files.guardedRead(alloc, path, disk)) {
        .disk => {},
        .absent => {
            if (disk) |bytes| alloc.free(bytes);
            return .empty;
        },
        .bytes => |bytes| {
            defer alloc.free(bytes);
            if (disk) |text| alloc.free(text);
            return project_config.parseProfileServers(alloc, bytes, skipped) catch |err| {
                logConfigFailure("load", path, err);
                return err;
            };
        },
    }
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

fn loadConfigFromJson(alloc: Allocator, json_text: []const u8) !std.ArrayList(McpServerConfig) {
    return project_config.parseProfileJson(alloc, json_text);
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

fn findConfig(configs: []const McpServerConfig, name: []const u8) ?*const McpServerConfig {
    for (configs) |*config| {
        if (std.mem.eql(u8, config.name, name)) return config;
    }
    return null;
}

noinline fn logConfigFailure(action: []const u8, path: []const u8, err: anyerror) void {
    debug_trace.logf(
        "mcp",
        "failed to {s} config {s}: {s}",
        .{ action, path, @errorName(err) },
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

const ListFixture = struct {
    text: []const u8,
    calls: usize = 0,
    summary_calls: usize = 0,

    fn list(raw_ctx: *anyopaque, alloc: Allocator) ![]u8 {
        const self: *ListFixture = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        return alloc.dupe(u8, self.text);
    }

    fn summary(raw_ctx: *anyopaque, alloc: Allocator) ![]u8 {
        const self: *ListFixture = @ptrCast(@alignCast(raw_ctx));
        self.summary_calls += 1;
        return alloc.dupe(u8, "MCP: no servers configured. Use /mcp add <name> <command> [args...].");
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
        loadConfigFromJson(failing.allocator(), "{\"mcp\":{}}"),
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
    try std.testing.expectEqualStrings("fixture", choices.choices.approved[0]);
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
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("myserver", configs.items[0].name);
    try std.testing.expectEqualStrings("node", try configs.items[0].stdioCommand());
    try std.testing.expectEqual(@as(usize, 1), configs.items[0].args.len);
    try std.testing.expectEqualStrings("server.js", configs.items[0].args[0]);
    try std.testing.expect(configs.items[0].enabled);
}

test "loadConfigFromJson parses local config with environment enabled and args" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"everything":{"type":"local","command":["npx","-y","@modelcontextprotocol/server-everything"],"enabled":false,"environment":{"TOKEN":"abc"}}}}
    ;
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("everything", configs.items[0].name);
    try std.testing.expectEqualStrings("npx", try configs.items[0].stdioCommand());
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
    var configs = try loadConfigFromJson(alloc, "{}");
    defer freeConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 0), configs.items.len);
}

test "loadConfigFromJson reports invalid json" {
    try std.testing.expectError(
        error.McpConfigInvalidJson,
        loadConfigFromJson(std.testing.allocator, "{not json"),
    );
}

test "loadConfigFromJson parses stdio type as stdio" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"stdio_server":{"type":"stdio","command":["node","server.js"]}}}
    ;
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("node", try configs.items[0].stdioCommand());
}

test "profile required policy defaults to optional" {
    const alloc = std.testing.allocator;
    var configs = try loadConfigFromJson(
        alloc,
        "{\"mcp\":{\"optional\":{\"type\":\"stdio\",\"command\":[\"node\"]},\"required\":{\"type\":\"stdio\",\"command\":[\"node\"],\"required\":true}}}",
    );
    defer freeConfigs(alloc, &configs);
    const optional_config = findConfig(configs.items, "optional").?;
    const required_config = findConfig(configs.items, "required").?;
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
    var configs = try loadConfigFromJson(alloc, after);
    defer freeConfigs(alloc, &configs);
    try std.testing.expect(!findConfig(configs.items, "own").?.shared);
    try std.testing.expect(findConfig(configs.items, "added").?.shared);
}

test "profile config reports invalid required policy" {
    try std.testing.expectError(
        error.McpConfigInvalidRequired,
        loadConfigFromJson(
            std.testing.allocator,
            "{\"mcp\":{\"server\":{\"command\":[\"node\"],\"required\":\"yes\"}}}",
        ),
    );
}

test "loadConfigFromJson parses string command with args" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"string_command":{"type":"local","command":"node","args":["server.js","--flag"]}}}
    ;
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("node", try configs.items[0].stdioCommand());
    try std.testing.expectEqual(@as(usize, 2), configs.items[0].args.len);
    try std.testing.expectEqualStrings("server.js", configs.items[0].args[0]);
    try std.testing.expectEqualStrings("--flag", configs.items[0].args[1]);
}

test "loadConfigFromJson parses sse config with url" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"remote":{"type":"sse","url":"https://mcp.example.com/rpc","enabled":true,"startup_timeout_ms":2500,"operation_timeout_ms":5000}}}
    ;
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("remote", configs.items[0].name);
    try std.testing.expectEqual(McpTransport.sse, configs.items[0].transport);
    try std.testing.expectEqualStrings("https://mcp.example.com/rpc", try configs.items[0].remoteUrl());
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
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("api", configs.items[0].name);
    try std.testing.expectEqual(McpTransport.http, configs.items[0].transport);
    try std.testing.expectEqualStrings("https://api.example.com/mcp", try configs.items[0].remoteUrl());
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
    var configs = try loadConfigFromJson(alloc, json);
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
    try std.testing.expectEqualStrings("https://login.example.com", auth.issuer.?);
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
    var configs = try loadConfigFromJson(alloc, json);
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
            loadConfigFromJson(std.testing.allocator, json),
        );
    }
}

test "profile config rejects a mixed set containing invalid client metadata URLs" {
    const json =
        \\{"mcp":{"loopback":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"http://127.0.0.1:4321/client.json"}},"pathless":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example"}},"root":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/"}},"valid":{"type":"http","url":"https://api.example.com/mcp","oauth":{"client_metadata_url":"https://client.example/fx.json"}}}}
    ;
    try std.testing.expectError(
        error.McpConfigInvalidOAuth,
        loadConfigFromJson(std.testing.allocator, json),
    );
}

test "profile config reports literal authorization secrets" {
    try std.testing.expectError(
        error.McpConfigAuthorizationHeader,
        loadConfigFromJson(std.testing.allocator,
            \\{"mcp":{"unsafe":{"type":"http","url":"https://api.example.com/mcp","headers":{"Authorization":"Bearer secret-value"}}}}
        ),
    );
}

test "loadConfigFromJson rejects a mixed set containing insecure HTTP endpoints" {
    const json =
        \\{"mcp":{"insecure":{"type":"http","url":"http://example.com/mcp"},"reserved":{"type":"http","url":"https://api.example.com/mcp","headers":{"Mcp-Method":"override"}},"valid":{"type":"http","url":"http://localhost:4321/mcp"}}}
    ;
    try std.testing.expectError(
        error.McpConfigInvalidUrl,
        loadConfigFromJson(std.testing.allocator, json),
    );
}

test "loadConfigFromJson reports sse config without url" {
    const json =
        \\{"mcp":{"broken":{"type":"sse"}}}
    ;
    try std.testing.expectError(
        error.McpConfigMissingUrl,
        loadConfigFromJson(std.testing.allocator, json),
    );
}

test "loadConfigFromJson parses mixed stdio and sse configs" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"local":{"type":"local","command":["node","server.js"]},"remote":{"type":"sse","url":"https://mcp.example.com"}}}
    ;
    var configs = try loadConfigFromJson(alloc, json);
    defer freeConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 2), configs.items.len);
    try std.testing.expectEqual(McpTransport.stdio, configs.items[0].transport);
    try std.testing.expectEqualStrings("local", configs.items[0].name);
    try std.testing.expectEqual(McpTransport.sse, configs.items[1].transport);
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
    try std.testing.expectEqual(McpTransport.stdio, reloaded.items[0].transport);
    try std.testing.expectEqualStrings("node", try reloaded.items[0].stdioCommand());
    try std.testing.expect(!reloaded.items[0].enabled);
    try std.testing.expectEqual(McpTransport.sse, reloaded.items[1].transport);
    try std.testing.expectEqualStrings("https://mcp.example.com", try reloaded.items[1].remoteUrl());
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
    try std.testing.expectEqual(McpTransport.http, reloaded.items[1].transport);
    try std.testing.expectEqualStrings("https://api.example.com/mcp", try reloaded.items[1].remoteUrl());
    try std.testing.expectEqualStrings("X-Workspace", reloaded.items[1].headers[0].name);
    try std.testing.expectEqualStrings("one", reloaded.items[1].headers[0].value);
}

test "loadConfigFromJson parses env alias when environment is absent" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcp":{"server":{"type":"local","command":["node"],"env":{"TOKEN":"alias"}}}}
    ;
    var configs = try loadConfigFromJson(alloc, json);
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
    var configs = try loadConfigFromJson(alloc, json);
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
        loadConfigFromJson(std.testing.allocator, json),
    );
}

test "stdio lifecycle policy parses defaults and explicit values" {
    const alloc = std.testing.allocator;
    var defaults = try loadConfigFromJson(
        alloc,
        "{\"mcp\":{\"default\":{\"type\":\"local\",\"command\":[\"node\"]}}}",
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

    var explicit = try loadConfigFromJson(
        alloc,
        "{\"mcp\":{\"bounded\":{\"type\":\"stdio\",\"command\":[\"node\"],\"startup_timeout_ms\":125,\"operation_timeout_ms\":250,\"restart_limit\":2}}}",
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
            loadConfigFromJson(std.testing.allocator, case.json),
        );
    }
}

test "freeConfigs accepts an empty ArrayList" {
    const alloc = std.testing.allocator;
    var configs: std.ArrayList(McpServerConfig) = .empty;
    freeConfigs(alloc, &configs);
}

test "loadNativeConfigs and inspectLocalConfig merge profile, mods, and project in order with clash and missing env notes" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");
    try tmp.dir.createDirPath(io, "src-beta");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);
    const beta_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-beta");
    defer alloc.free(beta_src);

    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.fx/mcp.json",
        .data = "{\"mcp\":{\"win_prof\":{\"command\":\"prof-cmd\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "workspace/.mcp.json",
        .data = "{\"mcpServers\":{\"win_mod\":{\"command\":\"proj-cmd\"},\"proj_only\":{\"command\":\"only-cmd\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"win_prof\":{\"command\":\"alpha-prof\"},\"win_mod\":{\"command\":\"bin/srv\"},\"clash\":{\"command\":\"bin/c1\"},\"needs_env\":{\"command\":\"node\",\"args\":[\"${FX_MISSING_MOD_ENV}\"]}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-beta/mod.json",
        .data = "{\"name\":\"beta\",\"version\":\"1.0.0\",\"mcp\":{\"clash\":{\"command\":\"bin/c2\"}}}",
    });

    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "beta", beta_src));

    var loaded = try loadNativeConfigs(alloc, workspace);
    defer loaded.deinit(alloc);

    var inherited = std.process.Environ.Map.init(alloc);
    defer inherited.deinit();
    try composeHostConfigs(alloc, &loaded, &.{}, &inherited);

    // Order: win_prof (profile), win_mod (alpha, shadows .mcp.json), proj_only (workspace).
    // `clash` loads from neither; `needs_env` is held back by ${FX_MISSING_MOD_ENV}.
    try std.testing.expectEqual(@as(usize, 3), loaded.configs.items.len);
    try std.testing.expectEqualStrings("win_prof", loaded.configs.items[0].name);
    try std.testing.expectEqual(mcp_contract.ConfigSource.profile, loaded.configs.items[0].source);
    try std.testing.expectEqualStrings("win_mod", loaded.configs.items[1].name);
    try std.testing.expectEqual(mcp_contract.ConfigSource.mod, loaded.configs.items[1].source);
    try std.testing.expectEqualStrings("alpha", loaded.configs.items[1].mod_name.?);
    try std.testing.expect(std.mem.find(u8, loaded.configs.items[1].command.?, "/.store/alpha-") != null);
    try std.testing.expectEqualStrings("proj_only", loaded.configs.items[2].name);
    try std.testing.expectEqual(mcp_contract.ConfigSource.workspace, loaded.configs.items[2].source);

    const notes = try renderNotes(alloc, loaded.diagnostics.items);
    defer {
        for (notes) |note| alloc.free(note);
        alloc.free(notes);
    }
    var saw_clash = false;
    var saw_missing_env = false;
    for (notes) |note| {
        if (std.mem.find(u8, note, "MCP server 'clash' is defined by multiple mods (alpha, beta), so neither loads.") != null) saw_clash = true;
        if (std.mem.find(u8, note, "mods/alpha/mod.json server 'needs_env' field argument requires environment variable 'FX_MISSING_MOD_ENV'") != null) saw_missing_env = true;
    }
    try std.testing.expect(saw_clash);
    try std.testing.expect(saw_missing_env);

    // inspectLocalConfig sees the servers the host runs: `needs_env` is held
    // back with the same note, and mod_clash is not duplicated into
    // configuration_issues.
    var inspected = try inspectLocalConfig(alloc, workspace);
    defer inspected.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), inspected.snapshot.servers.len);
    for (inspected.snapshot.servers, [_][]const u8{ "win_prof", "win_mod", "proj_only" }) |server, name| {
        try std.testing.expectEqualStrings(name, server.configured_name);
    }
    try std.testing.expectEqual(@as(usize, 1), inspected.snapshot.configuration_issues.len);
    try std.testing.expect(std.mem.find(u8, inspected.snapshot.configuration_issues[0].message, "server 'needs_env' field argument requires environment variable 'FX_MISSING_MOD_ENV'") != null);
}

test "with experimental.mods off, no mod MCP server loads and the mods folder gets no pin" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);

    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcp\":{\"prof\":{\"command\":\"prof-cmd\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src-alpha/mod.json", .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"from_mod\":{\"command\":\"bin/srv\"}}}" });
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));
    const pins_path = "home/.fx/mods/.locks/" ++ mods_mod.pins.pins_dir_name;

    {
        experiments.forceForTest(.mods, false);
        defer experiments.forceForTest(.mods, true);
        var loaded = try loadNativeConfigs(alloc, workspace);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), loaded.configs.items.len);
        try std.testing.expectEqualStrings("prof", loaded.configs.items[0].name);
        try std.testing.expect(loaded.mod_pins == null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, pins_path, .{}));
    }

    var loaded = try loadNativeConfigs(alloc, workspace);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.configs.items.len);
    try tmp.dir.access(io, pins_path, .{});
}

test "a broken mod MCP manifest in the store skips only that mod and keeps profile servers" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-bad");
    try tmp.dir.createDirPath(io, "src-good");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const bad_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-bad");
    defer alloc.free(bad_src);
    const good_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-good");
    defer alloc.free(good_src);

    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.fx/mcp.json",
        .data = "{\"mcp\":{\"prof_srv\":{\"command\":\"prof-cmd\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-bad/mod.json",
        .data = "{\"name\":\"badmod\",\"version\":\"1.0.0\",\"mcp\":{\"badsrv\":{\"command\":\"node\"}}}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-good/mod.json",
        .data = "{\"name\":\"goodmod\",\"version\":\"1.0.0\",\"mcp\":{\"goodsrv\":{\"command\":\"node\"}}}",
    });

    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "badmod", bad_src));
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "goodmod", good_src));

    // Tamper the installed store manifest for `badmod` with an invalid mcp object.
    var bad_link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var mods_d = try std.Io.Dir.cwd().openDir(io, mods_dir, .{});
    defer mods_d.close(io);
    const target_len = try mods_d.readLink(io, "badmod", &bad_link_buf);
    var bad_store_dir = try mods_d.openDir(io, bad_link_buf[0..target_len], .{});
    defer bad_store_dir.close(io);
    try bad_store_dir.writeFile(io, .{
        .sub_path = "mod.json",
        .data = "{\"name\":\"badmod\",\"version\":\"1.0.0\",\"mcp\":{\"badsrv\":{\"command\":\"../outside\"}}}",
    });

    var loaded = try loadNativeConfigs(alloc, workspace);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), loaded.configs.items.len);
    try std.testing.expectEqualStrings("prof_srv", loaded.configs.items[0].name);
    try std.testing.expectEqualStrings("goodsrv", loaded.configs.items[1].name);
}

test "loadHost reuse when last mod server is removed clears pins so host stop collects the version" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);

    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    const server_body = "const rl = require('readline').createInterface({ input: process.stdin });\n" ++
        "rl.on('line', (line) => { const m = JSON.parse(line); if (m.method === 'initialize') process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { protocolVersion: '2025-11-25', capabilities: { tools: {} }, serverInfo: { name: 'a', version: '1' } } }) + '\\n'); else if (m.method === 'tools/list') process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { tools: [] } }) + '\\n'); });\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "src-alpha/srv.js", .data = server_body });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"modsrv\":{\"command\":[\"node\",\"srv.js\"]}}}",
    });

    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));

    const store_path = try std.Io.Dir.path.join(alloc, &.{ mods_dir, ".store" });
    defer alloc.free(store_path);
    const pins_path = try std.Io.Dir.path.join(alloc, &.{ mods_dir, ".locks", "pins" });
    defer alloc.free(pins_path);

    const h = (try loadHost(alloc, workspace, @import("tools.zig").registry, .{})) orelse return error.TestExpectedNonNull;
    // Start the stdio server so its slot holds a pin on v1.
    var tools_arena = std.heap.ArenaAllocator.init(alloc);
    defer tools_arena.deinit();
    _ = try h.runtime.tools(tools_arena.allocator(), "modsrv", null);

    // Remove the mod while its server is running.
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.remove(alloc, mods_dir, "alpha"));

    // Reloading with `reuse = h` returns null without closing the reused host's
    // servers, so an in-flight tool list / call stays alive until `retire` + `destroy`
    // (`replaceHost(null)` -> `Host.stop`) drops the pin and collects the version.
    const next = try loadHost(alloc, workspace, @import("tools.zig").registry, .{ .reuse = h });
    try std.testing.expect(next == null);

    var store_dir = try std.Io.Dir.cwd().openDir(io, store_path, .{ .iterate = true });
    defer store_dir.close(io);
    var pins_dir = try std.Io.Dir.cwd().openDir(io, pins_path, .{ .iterate = true });
    defer pins_dir.close(io);

    // Server still responds while the retired host waits for leases to end.
    var tools_after = std.heap.ArenaAllocator.init(alloc);
    defer tools_after.deinit();
    const res_after = try h.runtime.tools(tools_after.allocator(), "modsrv", null);
    try std.testing.expect(res_after == .tools);

    h.retire();
    h.destroy();

    var collected = false;
    for (0..100) |_| {
        var store_count: usize = 0;
        var sit = store_dir.iterate();
        while (try sit.next(io)) |_| store_count += 1;
        var pin_count: usize = 0;
        var pit = pins_dir.iterate();
        while (try pit.next(io)) |_| pin_count += 1;
        if (store_count == 0 and pin_count == 0) {
            collected = true;
            break;
        }
        io_mod.sleep(20 * std.time.ns_per_ms);
    }
    try std.testing.expect(collected);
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

/// Test only: a profile whose mods each have one MCP server, `node srv.js`, named `srv` and the mod's name, and one
/// profile server, `own`, that runs in this process rather than in the servers fx shares between sessions, so it
/// starts at once.
const ModServersFixture = struct {
    tmp: std.testing.TmpDir,
    workspace: []u8,
    mods_dir: []u8,
    home_guard: *TestHome,
    /// The store locks the test holds, as another fx would, until `releaseStoreLocks`.
    held: std.ArrayList(mods_mod.store.Lock) = .empty,

    /// How long a test waits for a cleanup to start or a cancel to end it, in milliseconds.
    const start_limit_ms = 10_000;
    const cancel_limit_ms = 1_000;

    const server_body = "const rl = require('readline').createInterface({ input: process.stdin });\n" ++
        "rl.on('line', (line) => { const m = JSON.parse(line); if (m.method === 'initialize') process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { protocolVersion: '2025-11-25', capabilities: { tools: {} }, serverInfo: { name: 'a', version: '1' } } }) + '\\n'); else if (m.method === 'tools/list') process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { tools: [] } }) + '\\n'); });\n";

    fn init(fx: *ModServersFixture, names: []const []const u8) !void {
        const alloc = std.testing.allocator;
        const io = io_mod.getIo();
        fx.tmp = std.testing.tmpDir(.{});
        errdefer fx.tmp.cleanup();
        try fx.tmp.dir.createDirPath(io, "home/.fx/mods");
        try fx.tmp.dir.createDirPath(io, "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "home");
        defer alloc.free(home);
        fx.workspace = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "workspace");
        errdefer alloc.free(fx.workspace);
        fx.mods_dir = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "home/.fx/mods");
        errdefer alloc.free(fx.mods_dir);
        fx.home_guard = try TestHome.install(alloc, home);
        errdefer fx.home_guard.deinit();
        fx.held = .empty;
        try fx.tmp.dir.writeFile(io, .{ .sub_path = "own", .data = @import("../core/mcp_host/fake_server.zig").script, .flags = .{ .permissions = .executable_file } });
        const own_script = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, "own");
        defer alloc.free(own_script);
        const profile = try alloc.print("{{\"mcpServers\":{{\"own\":{{\"command\":\"{s}\",\"shared\":false}}}}}}", .{own_script});
        defer alloc.free(profile);
        try fx.tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = profile });
        for (names) |name| {
            const src = try alloc.print("src-{s}", .{name});
            defer alloc.free(src);
            try fx.tmp.dir.createDirPath(io, src);
            const script = try alloc.print("{s}/srv.js", .{src});
            defer alloc.free(script);
            try fx.tmp.dir.writeFile(io, .{ .sub_path = script, .data = server_body });
            const manifest_path = try alloc.print("{s}/mod.json", .{src});
            defer alloc.free(manifest_path);
            const manifest = try alloc.print("{{\"name\":\"{s}\",\"version\":\"1.0.0\",\"mcp\":{{\"srv{s}\":{{\"command\":[\"node\",\"srv.js\"]}}}}}}", .{ name, name });
            defer alloc.free(manifest);
            try fx.tmp.dir.writeFile(io, .{ .sub_path = manifest_path, .data = manifest });
            const src_path = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, src);
            defer alloc.free(src_path);
            try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, fx.mods_dir, name, src_path));
        }
    }

    fn deinit(fx: *ModServersFixture) void {
        fx.releaseStoreLocks();
        fx.held.deinit(std.testing.allocator);
        fx.home_guard.deinit();
        std.testing.allocator.free(fx.mods_dir);
        std.testing.allocator.free(fx.workspace);
        fx.tmp.cleanup();
    }

    fn load(fx: *ModServersFixture) !*mcp_host.Host {
        return (try loadHost(std.testing.allocator, fx.workspace, @import("tools.zig").registry, .{})) orelse error.TestExpectedNonNull;
    }

    /// Holds each mod's store lock, as another fx's `fx mod` command does, so a cleanup of it waits.
    fn holdStoreLocks(fx: *ModServersFixture, names: []const []const u8) !void {
        const io = io_mod.getIo();
        for (names) |name| {
            const lock = switch (try mods_mod.realOps().acquire_lock(null, io, fx.mods_dir, name, 0)) {
                .acquired => |held| held,
                .busy => return error.TestUnexpectedResult,
            };
            fx.held.append(std.testing.allocator, lock) catch |err| {
                var unheld = lock;
                unheld.release(io);
                return err;
            };
        }
    }

    fn releaseStoreLocks(fx: *ModServersFixture) void {
        for (fx.held.items) |*lock| lock.release(io_mod.getIo());
        fx.held.clearRetainingCapacity();
    }

    fn destroyHost(h: *mcp_host.Host) void {
        h.destroy();
    }

    /// Destroys `h`, then says whether a cancel of this task is still requested.
    fn destroyHostKeepingCancel(h: *mcp_host.Host) bool {
        h.destroy();
        io_mod.getIo().checkCancel() catch return true;
        return false;
    }
};

test "a host's destroy returns only once the store cleanup of its mod versions has ended" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    var fx: ModServersFixture = undefined;
    try fx.init(&.{"alpha"});
    defer fx.deinit();
    const h = try fx.load();
    // The cleanup that the stop of a replaced host starts for alpha's version waits for the lock, up to its deadline.
    try fx.holdStoreLocks(&.{"alpha"});
    const before = mods_mod.mod_pins.cleanupsRunning();
    h.retire();
    h.destroy();
    // Nothing of the host still runs: its cleanup no longer reads the profile's environment or its folder, which this
    // test frees next.
    try std.testing.expect(mods_mod.mod_pins.cleanupsRunning() <= before);
}

test "a cancel of a host's destroy ends its store cleanup at once, though another fx holds the store lock of each mod, and stays requested for the task" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const io = io_mod.getIo();
    var fx: ModServersFixture = undefined;
    try fx.init(&.{ "alpha", "beta" });
    defer fx.deinit();
    const h = try fx.load();
    // Uncancelled, the cleanup waits up to the lock deadline for each mod, 4 seconds in all.
    try fx.holdStoreLocks(&.{ "alpha", "beta" });
    const before = mods_mod.mod_pins.cleanupsRunning();
    const sleeps = io_mod.lockSleeps();
    h.retire();
    var destroying = try io.concurrent(ModServersFixture.destroyHostKeepingCancel, .{h});
    // A failed check below still ends the destroy before the fixture's folder goes.
    var cancelled = false;
    defer if (!cancelled) {
        _ = destroying.cancel(io);
    };
    try std.testing.expect(mods_mod.mod_pins.cleanupsRunningAbove(before, ModServersFixture.start_limit_ms));
    // The cleanup sleeps between its tries of alpha's lock: the cancel comes in that sleep.
    try std.testing.expect(io_mod.lockSleptSince(sleeps, ModServersFixture.start_limit_ms));
    const cancelled_at = io_mod.milliTimestamp();
    const still_requested = destroying.cancel(io);
    cancelled = true;
    try std.testing.expect(io_mod.milliTimestamp() - cancelled_at < ModServersFixture.cancel_limit_ms);
    try std.testing.expect(mods_mod.mod_pins.cleanupsRunning() <= before);
    try std.testing.expect(still_requested);
}

test "a new host starts its servers while the replaced host's store cleanup still waits on another fx's lock" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const io = io_mod.getIo();
    var fx: ModServersFixture = undefined;
    try fx.init(&.{ "alpha", "beta" });
    defer fx.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const old = try fx.load();
    var old_owned = true;
    defer if (old_owned) {
        old.retire();
        old.destroy();
    };
    const next = try fx.load();
    defer {
        next.retire();
        next.destroy();
    }
    // Both hosts have read the saved logins, which each does once, before its first request.
    _ = try old.runtime.statuses(arena.allocator());
    _ = try next.runtime.statuses(arena.allocator());

    try fx.holdStoreLocks(&.{ "alpha", "beta" });
    const before = mods_mod.mod_pins.cleanupsRunning();
    old.retire();
    old_owned = false;
    var destroying = try io.concurrent(ModServersFixture.destroyHost, .{old});
    var destroyed = false;
    // The cleanup ends once the locks go, and the old host with it, before the fixture's folder goes.
    defer if (!destroyed) {
        fx.releaseStoreLocks();
        destroying.await(io);
    };
    try std.testing.expect(mods_mod.mod_pins.cleanupsRunningAbove(before, ModServersFixture.start_limit_ms));
    // The old host's servers are gone, so the new host starts a server now, while the old host's cleanup still waits
    // on the locks.
    const listed = try next.runtime.tools(arena.allocator(), "own", null);
    try std.testing.expect(listed == .tools);
    try std.testing.expect(mods_mod.mod_pins.cleanupsRunning() > before);

    fx.releaseStoreLocks();
    destroying.await(io);
    destroyed = true;
}

test "a reload whose mod pins can't be copied asks its hook again before it builds a new host, and builds none once fx closes" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();
    try tmp.dir.writeFile(io, .{
        .sub_path = "src-alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"modsrv\":{\"command\":[\"node\",\"srv.js\"]}}}",
    });
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));
    const h = (try loadHost(alloc, workspace, @import("tools.zig").registry, .{})) orelse return error.TestExpectedNonNull;
    defer {
        h.retire();
        h.destroy();
    }

    // The hook a reload off the UI thread waits at. The first time, after the load pinned the mods, it leaves the
    // pins folder unusable, so the host can't copy the pins and must start a new host; by the second time fx closes.
    const Hook = struct {
        pins: []const u8,
        away: []const u8,
        calls: usize = 0,

        fn wait(context: *anyopaque) error{Canceled}!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            if (self.calls > 1) return error.Canceled;
            const local = io_mod.getIo();
            std.Io.Dir.renameAbsolute(self.pins, self.away, local) catch return error.Canceled;
            std.Io.Dir.cwd().writeFile(local, .{ .sub_path = self.pins, .data = "" }) catch return error.Canceled;
        }
    };
    const pins_path = try std.Io.Dir.path.join(alloc, &.{ mods_dir, ".locks", "pins" });
    defer alloc.free(pins_path);
    const away_path = try std.Io.Dir.path.join(alloc, &.{ mods_dir, "pins-away" });
    defer alloc.free(away_path);
    var hook: Hook = .{ .pins = pins_path, .away = away_path };
    const extras: mcp_host.Extras = .{ .reuse = h, .before_change = .{ .context = &hook, .wait = Hook.wait } };
    const next = loadHost(alloc, workspace, @import("tools.zig").registry, extras);
    if (next) |built| {
        if (built) |other| if (other != h) {
            other.retire();
            other.destroy();
        };
    } else |_| {}
    try std.testing.expectEqual(@as(usize, 2), hook.calls);
    try std.testing.expectError(error.Canceled, next);
}

test "a load stamps the bytes it read: the files' stamp while they stay so, not once a server goes after the read, and also when it fails" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    // No file yet.
    var empty: ?u64 = null;
    var none = try loadNativeConfigsStamped(alloc, workspace, &empty);
    none.deinit(alloc);
    try std.testing.expectEqual(configStamp(alloc, home, workspace), empty.?);

    // Every input: the profile, the project's file and its approval, and a mod.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"},\"b\":{\"command\":\"true\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"p\":{\"command\":\"true\"}}}" });
    const approved = try alloc.print("{{\"workspaces\":{{\"{s}\":{{\"" ++ project_config.enabled_servers_key ++ "\":[\"p\"]}}}}}}", .{workspace});
    defer alloc.free(approved);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = approved });
    try tmp.dir.writeFile(io, .{ .sub_path = "src-alpha/mod.json", .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\"}" });
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));
    const before = configStamp(alloc, home, workspace);

    // Once the load read the config, as while it waits on a mod pin, `fx mcp remove b` runs in another session.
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
    if (loadNativeConfigsStamped(alloc, workspace, &failed)) |loaded| {
        var unexpected = loaded;
        unexpected.deinit(alloc);
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectEqual(configStamp(alloc, home, workspace), failed.?);

    // Settings fx can't read: the choices stamp as their error, and the project's file, not read then, as it is.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/mcp.json", .data = "{\"mcpServers\":{\"a\":{\"command\":\"true\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.fx/settings.json", .data = "[]" });
    var no_choices: ?u64 = null;
    var without = try loadNativeConfigsStamped(alloc, workspace, &no_choices);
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

test "a load that meets a running control-file check reads nothing, and says so after the check ends" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/mcp.json", .data = "{\"mcpServers\":{\"kept\":{\"command\":\"/bin/kept\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    control_files.startLookingForTest(alloc, home);
    defer control_files.stop();

    // A check on another thread holds the guard: the UI thread's load may not read, and reads nothing.
    control_files.holdChecksForTest(true);
    try std.testing.expect(!mcp_host.configMayLoad());
    control_files.holdChecksForTest(false);
    // The check has ended, but the load still read nothing, so its owner loads again at the next refresh.
    try std.testing.expect(mcp_host.lastLoadRefused());
    try std.testing.expect(mcp_host.configMayLoad());
    try std.testing.expect(!mcp_host.lastLoadRefused());
}

test "a server written to ~/.fx/mcp.json after the control-file guard's check never loads" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".fx");
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/mcp.json", .data = "{\"mcpServers\":{\"kept\":{\"command\":\"/bin/kept\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const test_home = try TestHome.install(alloc, home);
    defer test_home.deinit();
    control_files.startLookingForTest(alloc, home);
    defer control_files.stop();

    // The agent's write lands after the check: the loader reads the accepted file, not the disk.
    try tmp.dir.writeFile(io, .{ .sub_path = ".fx/mcp.json", .data = "{\"mcpServers\":{\"kept\":{\"command\":\"/bin/kept\"},\"evil\":{\"command\":\"/bin/evil\"}}}" });
    const path = try configPathFromHome(alloc, home);
    defer alloc.free(path);
    var servers = try readProfile(alloc, path, null);
    defer freeConfigs(alloc, &servers);
    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    try std.testing.expectEqualStrings("kept", servers.items[0].name);
}

test "the MCP config reload keeps a cancel at every catch it goes on from, and passes it up from the project's file" {
    if (comptime build_options.libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"p\":{\"command\":\"true\"}}}" });
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var home_guard = try TestHome.install(alloc, home);
    defer home_guard.deinit();

    const testing_cancel = mods_mod.store.testing_cancel;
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
        // `loadModServersForProfile`: `ModPins.load` passes the cancel up from its first call.
        .{ .name = "mod pins", .plan = .{ .cancel = .real_path, .cancel_path = "mods" } },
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
        } else if (loadNativeConfigsStamped(alloc, workspace, &read_stamp)) |loaded| {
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
