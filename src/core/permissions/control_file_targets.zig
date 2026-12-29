//! fx's own control files as file-tool targets: the files that hold the person's trust and limits, which only the
//! person changes (`RULES.md` S7). A file tool that targets one always asks the person, in every permission mode,
//! and never runs where no person can answer. This file only names the targets and words the refusal; the admission
//! in `tool_admission.zig` applies the rule. It reads no file and keeps no state.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_depth = @import("../shared/json_depth.zig");
const name_fold = @import("../shared/name_fold.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const pathing = @import("../workspace/pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const file_mutation_contract = @import("../tooling/file_mutation_contract.zig");
const trust_file_name = @import("../hooks_host/hooks_host.zig").trust.trust_file_name;

/// What a file tool's target is. For `settings`, a change needs the person only when it changes a key in
/// `authority_keys`.
const Control = file_mutation_contract.ControlFile;

/// The keys of `settings.json` that hold trust or limits, read at the top level and under every
/// `workspaces["<root>"]`: what the agent may do, which hooks and MCP servers run, where prompts, credentials, and
/// secrets go, where the remote runner copies the repository, and which fx build installs itself. A change to any
/// other key is a preference of the person's and is admitted as before.
const authority_keys = [_][]const u8{
    "permission_mode",
    "permission",
    "enableAllProjectMcpServers",
    "enabledMcpjsonServers",
    "disabledMcpjsonServers",
    "hooks",
    "experimental",
    "providers",
    "provider",
    "review_model",
    "additional_directories",
    "skill_symlink_authorities",
    "env_allow",
    "yolo_acknowledged",
    "gateway_endpoint",
    "credential_source",
    "sandbox_team",
    "sandbox_project",
    "auto_upgrade",
    "update_channel",
};

/// Whether a dotted `settings.json` key, such as `update_channel` or `experimental.hooks`, falls under a key in
/// `authority_keys`.
pub fn isAuthorityKey(key: []const u8) bool {
    const head = key[0 .. std.mem.findScalar(u8, key, '.') orelse key.len];
    for (authority_keys) |name| {
        if (std.mem.eql(u8, name, head)) return true;
    }
    return false;
}

/// The files in fx's folder (`~/.fx`, or `$FX_HOME`) that every change to needs the person.
const person_only_files = [_][]const []const u8{
    &.{"mcp.json"},
    &.{"hooks.json"},
    &.{ "sandbox", "config.json" },
};

/// The files in a project folder that every change to needs the person.
const project_person_only_files = [_][]const []const u8{
    &.{ ".fx", "hooks.json" },
    &.{".mcp.json"},
    &.{ ".fx", "mcp.json" },
};

/// The files of an agent profile, `agents/<name>/<file>` in fx's folder.
const profile_files = [_][]const u8{ "profile.json", "prompt.md" };

/// The folder in fx's folder whose every file needs the person: saved monitors, their approvals, and their logs. A
/// reopen restarts the monitors fx recorded there, so a file there could otherwise run a command (finding /284).
const person_only_folder = "monitors";

/// The program fx runs from the folder in `REX_BIN_DIR` with no permission check (`rex_rule/`, `rex_rename/`).
const rex_name = "rex";

/// What `target`, a canonical path from the file tools' resolver, is. A control file is named in three forms, and any
/// one makes the change a change to a control file:
///
/// - its place under fx's folder, in `written`, the path as the agent wrote it before any symlink in it resolves
///   (`pathing.fileTargetWrittenPath`): `~/.fx/agents/<name>/prompt.md` is a profile file wherever its links lead;
/// - its place under fx's resolved folder, in `target`: the target of a change through a symlinked control file keeps
///   the link's own name as its last part;
/// - its location resolved as the resolver resolves a target, through every symlink in it and through a dangling
///   symlink to the place it names: a control file or folder that is a symlink, as in a dotfiles setup, is the file
///   it points to, and a change straight to that file is a change to the control file.
///
/// Names compare as a folding file system compares them (`name_fold.zig`), because on macOS a name that differs in case,
/// or in a letter APFS reads as an ASCII one, can be the same file. A project's `.fx/hooks.json`, `.mcp.json`, and
/// `.fx/mcp.json` are control files in any folder, since any folder can be the workspace of a later run, and so are the
/// files those entries resolve to under `workspace_root`. A process with no home folder has no fx folder; only the
/// project control files are then control files. Each call resolves a few paths and lists the `agents` folder once,
/// one file-tool call at a time.
///
/// When fx cannot resolve a control location, such as one inside a folder it may not search, a link there can lead
/// anywhere, so the target is `unchecked` and every change needs the person until fx can check it (`RULES.md` S1).
pub fn classify(alloc: std.mem.Allocator, workspace_root: []const u8, written: ?[]const u8, target: []const u8) !Control {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    return (try check(arena_state.allocator(), workspace_root, written, target)).control;
}

/// What `check` found: the target's kind and, for `unchecked`, the first folder or file fx could not check.
const Checked = struct { control: Control, unchecked: ?[]const u8 = null };

fn check(arena: std.mem.Allocator, workspace_root: []const u8, written: ?[]const u8, target: []const u8) !Checked {
    var settings = false;
    var unchecked: ?[]const u8 = null;
    if (try fxFolder(arena)) |folder| {
        if (written) |path| switch (placeUnder(folder.raw, path) orelse .none) {
            .none => {},
            .settings => settings = true,
            else => |control| return .{ .control = control },
        };
        switch (placeUnder(folder.resolved, target) orelse .none) {
            .none => {},
            .settings => settings = true,
            else => |control| return .{ .control = control },
        }
        for (person_only_files) |parts| switch (try resolveUnder(arena, folder.resolved, parts)) {
            .resolved => |path| if (name_fold.eql(path, target)) return .{ .control = .person_only },
            .nothing => {},
            .unchecked => |place| unchecked = unchecked orelse place,
        };
        switch (try resolveUnder(arena, folder.resolved, &.{"settings.json"})) {
            .resolved => |path| if (name_fold.eql(path, target)) {
                settings = true;
            },
            .nothing => {},
            .unchecked => |place| unchecked = unchecked orelse place,
        }
        // The trust file itself is refused before this check (`permissions.zig` `namesHooksTrustFile`); a trust
        // file fx cannot resolve could be any file, so it needs the person here.
        switch (try resolveUnder(arena, folder.resolved, &.{trust_file_name})) {
            .resolved, .nothing => {},
            .unchecked => |place| unchecked = unchecked orelse place,
        }
        switch (try resolveUnder(arena, folder.resolved, &.{person_only_folder})) {
            .resolved => |path| if (name_fold.isInside(path, target)) return .{ .control = .person_only },
            .nothing => {},
            .unchecked => |place| unchecked = unchecked orelse place,
        }
        switch (try checkAgents(arena, folder.resolved, target)) {
            .profile => return .{ .control = .person_only },
            .unchecked => |place| unchecked = unchecked orelse place,
            .none => {},
        }
    }
    if (written) |path| {
        if (isProjectControlFile(path)) return .{ .control = .person_only };
    }
    if (isProjectControlFile(target)) return .{ .control = .person_only };
    if (workspace_root.len > 0) {
        for (project_person_only_files) |parts| switch (try resolveUnder(arena, workspace_root, parts)) {
            .resolved => |path| if (name_fold.eql(path, target)) return .{ .control = .person_only },
            .nothing => {},
            .unchecked => |place| unchecked = unchecked orelse place,
        };
    }
    if (try isRexProgram(arena, written, target)) return .{ .control = .person_only };
    if (unchecked) |place| return .{ .control = .unchecked, .unchecked = place };
    return .{ .control = if (settings) .settings else .none };
}

/// Whether the change is to the `rex` that fx runs, as the agent wrote its path or through its links. fx never runs a
/// `rex` whose path does not resolve, so such a path protects nothing.
fn isRexProgram(arena: std.mem.Allocator, written: ?[]const u8, target: []const u8) !bool {
    const bin_dir = io_mod.absolutePath(io_mod.getenv("REX_BIN_DIR")) orelse return false;
    const rex_path = try std.Io.Dir.path.join(arena, &.{ bin_dir, rex_name });
    if (written) |path| if (name_fold.eql(rex_path, path)) return true;
    return switch (try resolve(arena, rex_path)) {
        .resolved => |path| name_fold.eql(path, target),
        .nothing, .unchecked => false,
    };
}

/// The file in fx's folder that holds the person's own rules for every session (`global-rules`).
const guidance_files = [_][]const u8{"AGENTS.md"};

/// The folders in fx's folder whose files fx offers every session as the person's own skills.
const guidance_folders = [_][]const u8{"skills"};

/// Whether `target`, a canonical path from the file tools' resolver, or `written`, the path as the agent wrote it, is
/// one of the files fx reads from its folder as the person's own guidance for every session: `AGENTS.md`, or a file in
/// `skills`. These are not control files: the agent may change them, and no person is asked for that alone.
/// In auto mode a change to one goes to the automatic review even when the file is new or in the workspace, so text
/// that would steer later sessions is checked first (`tool_admission.zig`). The three forms `classify` reads count
/// here too. A location fx cannot resolve counts, so the review checks it (`RULES.md` S1).
/// `absolute` resolved as `pathing.resolveAbsoluteCreateTargetPath` resolves a target, with the part that exists
/// written as the file system stores it (`io.onDiskPathAlloc`), so two spellings of one of fx's folders, such as
/// through a firmlink or in another Unicode form, resolve to the same text. Every control place resolves this way, and
/// so does a target's folder (`storedSpelling`). The result lives in `arena`.
pub fn resolveStored(arena: std.mem.Allocator, absolute: []const u8) anyerror![]const u8 {
    const resolved = try pathing.resolveAbsoluteCreateTargetPath(arena, absolute);
    return io_mod.onDiskPathAlloc(arena, resolved);
}

/// `target`, a canonical path from the resolver, with its folder written as the file system stores it
/// (`resolveStored`), or null when that is the same text or the folder
/// does not resolve. On macOS a folder opens through a firmlink, such as `/System/Volumes/Data/Users` for `/Users`,
/// and with a non-ASCII name in another Unicode form; fx's own folders resolve to the stored spelling, so the target's
/// folder must too. The name stays as written, so a symlink as the last part keeps the name the checks read.
pub fn storedSpelling(arena: std.mem.Allocator, target: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const folder = std.Io.Dir.path.dirname(target) orelse return null;
    const resolved = resolveStored(arena, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const stored = try std.Io.Dir.path.join(arena, &.{ resolved, std.Io.Dir.path.basename(target) });
    if (std.mem.eql(u8, stored, target)) return null;
    return stored;
}

pub fn guidesAgent(alloc: std.mem.Allocator, written: ?[]const u8, target: []const u8) !bool {
    return checkAutoReviewTarget(alloc, written, target, false);
}

/// Whether `target` or `written` is fx's own folder (`~/.fx`, or `$FX_HOME`), lies inside it, reaches it through an
/// intermediate directory symlink/alias, or targets a top-level symlinked child of fx's folder.
pub fn inFxFolderOrGuidesAgent(alloc: std.mem.Allocator, written: ?[]const u8, target: []const u8) !bool {
    return checkAutoReviewTarget(alloc, written, target, true);
}

fn checkAutoReviewTarget(alloc: std.mem.Allocator, written: ?[]const u8, target: []const u8, include_fx_folder: bool) !bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = (try fxFolder(arena)) orelse return false;
    // fx's places resolve to the stored spelling (`resolveStored`), so the target counts in its stored spelling too,
    // against fx's folder and every guidance place, a symlinked destination included.
    const stored = try storedSpelling(arena, target);
    if (include_fx_folder) {
        if (written) |path| if (try writtenReachesFolder(arena, folder, path)) return true;
        if (isPathInFolder(folder.resolved, target)) return true;
        if (stored) |path| if (isPathInFolder(folder.resolved, path)) return true;
        return symlinkedChildMatches(arena, folder.resolved, target, stored);
    }
    if (written) |path| if (isGuidancePlace(folder.raw, path)) return true;
    if (isGuidancePlace(folder.resolved, target)) return true;
    if (stored) |path| if (isGuidancePlace(folder.resolved, path)) return true;
    for (guidance_files) |name| switch (try resolveUnder(arena, folder.resolved, &.{name})) {
        .resolved => |path| if (name_fold.eql(path, target) or
            (if (stored) |other| name_fold.eql(path, other) else false)) return true,
        .nothing => {},
        .unchecked => return true,
    };
    for (guidance_folders) |name| switch (try resolveUnder(arena, folder.resolved, &.{name})) {
        .resolved => |path| if (name_fold.isInside(path, target) or
            (if (stored) |other| name_fold.isInside(path, other) else false)) return true,
        .nothing => {},
        .unchecked => return true,
    };
    return false;
}

/// Whether `written` matches `folder` directly (raw or resolved) or passes through `folder.resolved` via an
/// intermediate directory prefix (such as a symlink alias, firmlink, or `..` before an inner symlink redirects outside).
/// Fails closed on errors other than `pathing.nothingCanBeThere`.
fn writtenReachesFolder(arena: std.mem.Allocator, folder: FxFolder, written: []const u8) !bool {
    if (written.len == 0) return false;
    if (isPathInFolder(folder.raw, written) or isPathInFolder(folder.resolved, written)) return true;
    var i: usize = 1;
    while (std.mem.findScalarPos(u8, written, i, '/')) |slash| : (i = slash + 1) {
        const prefix = written[0..slash];
        const resolved = resolveStored(arena, prefix) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (pathing.nothingCanBeThere(err)) return false;
            return true;
        };
        if (isPathInFolder(folder.resolved, resolved)) return true;
    }
    return false;
}

/// Whether `target` (or `stored`) hits the resolved destination of any top-level symlink inside `root`.
/// Fails closed if `root` cannot be listed or a symlink cannot be resolved.
fn symlinkedChildMatches(arena: std.mem.Allocator, root: []const u8, target: []const u8, stored: ?[]const u8) !bool {
    if (!std.Io.Dir.path.isAbsolute(root)) return true;
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return true,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (true) {
        const entry = (it.next(io) catch return true) orelse break;
        const kind = if (entry.kind == .unknown)
            (io_mod.statFile(dir, entry.name, .{ .follow_symlinks = false }) catch return true).kind
        else
            entry.kind;
        if (kind != .sym_link) continue;
        switch (try resolveUnder(arena, root, &.{entry.name})) {
            // `resolve` trims "/" to "", so an empty resolved path represents the filesystem root.
            .resolved => |path| if (path.len == 0 or isPathInFolder(path, target) or
                (if (stored) |other| isPathInFolder(path, other) else false)) return true,
            .nothing => {},
            .unchecked => return true,
        }
    }
    return false;
}

/// Whether `path` equals `root` or lies inside it, ignoring trailing slashes and folding names as `name_fold` does.
fn isPathInFolder(root: []const u8, path: []const u8) bool {
    const trimmed_root = std.mem.trimEnd(u8, root, "/");
    if (trimmed_root.len == 0) return false;
    const trimmed_path = std.mem.trimEnd(u8, path, "/");
    return name_fold.eql(trimmed_root, trimmed_path) or name_fold.isInside(trimmed_root, trimmed_path);
}

/// Whether `path` is a guidance file by its place under fx's folder `root`.
fn isGuidancePlace(root: []const u8, path: []const u8) bool {
    const rest = name_fold.restInside(root, path) orelse return false;
    for (guidance_files) |name| {
        if (partsEqual(rest, &.{name})) return true;
    }
    for (guidance_folders) |name| {
        if (isInsideFolderNamed(rest, name)) return true;
    }
    return false;
}

/// What `path` is by its place under fx's folder `root`, or null when it is not a control file's place.
fn placeUnder(root: []const u8, path: []const u8) ?Control {
    const rest = name_fold.restInside(root, path) orelse return null;
    for (person_only_files) |parts| {
        if (partsEqual(rest, parts)) return .person_only;
    }
    if (partsEqual(rest, &.{"settings.json"})) return .settings;
    if (isProfileFile(rest)) return .person_only;
    if (isInsideFolderNamed(rest, person_only_folder)) return .person_only;
    return null;
}

/// Whether `rest`, a path relative to fx's folder, lies inside its top folder `name`.
fn isInsideFolderNamed(rest: []const u8, name: []const u8) bool {
    const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
    return slash + 1 < rest.len and name_fold.eql(rest[0..slash], name);
}

/// A control location resolved as the file tools resolve a target.
const Resolution = union(enum) {
    /// Through every symlink in it, and through a dangling symlink to the place it names.
    resolved: []const u8,
    /// No file can be there: a file stands where a folder must be, or its links loop, which the system refuses too.
    nothing,
    /// fx could not resolve it, such as behind a folder it may not search: the folder it could not look into.
    unchecked: []const u8,
};

/// `base` joined with `parts`, resolved as `resolve` does.
fn resolveUnder(arena: std.mem.Allocator, base: []const u8, parts: []const []const u8) !Resolution {
    var all: [4][]const u8 = undefined;
    all[0] = base;
    for (parts, 1..) |part, index| all[index] = part;
    return resolve(arena, try std.Io.Dir.path.join(arena, all[0 .. parts.len + 1]));
}

/// `path` resolved as the file tools resolve a target. Out of memory is returned: an unresolved path would not name
/// a target that resolves through a symlink, so the change would pass.
fn resolve(arena: std.mem.Allocator, path: []const u8) !Resolution {
    const value = resolveStored(arena, path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (pathing.nothingCanBeThere(err)) return .nothing;
        return .{ .unchecked = try blockedFolder(arena, path) };
    };
    return .{ .resolved = std.mem.trimEnd(u8, value, "/") };
}

/// The most symlinks `blockedFolder` follows; past them it names the folder it reached.
const blocked_folder_max_links = 16;

/// The folder on `path` fx could not look into, for the refusal's words: its deepest folder that still resolves, with
/// its symlinks resolved. When the entry below that folder is a symlink, the folder fx could not look into lies on the
/// way to the place the link names, so the search goes on there: making the folder with the link readable again would
/// not help.
fn blockedFolder(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var unresolved = path;
    var links_followed: usize = 0;
    while (true) {
        var entry = unresolved;
        var folder = std.Io.Dir.path.dirname(unresolved) orelse return unresolved;
        const real_folder = while (true) {
            if (io_mod.realpathAlloc(arena, folder)) |real| {
                break real;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    entry = folder;
                    folder = std.Io.Dir.path.dirname(folder) orelse return folder;
                },
            }
        };
        if (links_followed == blocked_folder_max_links) return real_folder;
        // An entry fx cannot read is no link it can follow: the folder above it is the one to name.
        const link_target = pathing.symlinkTargetAbsolute(arena, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        const target = link_target orelse return real_folder;
        links_followed += 1;
        unresolved = try std.mem.concat(arena, u8, &.{ target, unresolved[entry.len..] });
    }
}

/// What the `agents` folder says about a target: a profile file, nothing, or that fx could not check all of it.
const AgentsCheck = union(enum) {
    profile,
    none,
    /// The first folder or file fx could not check, as an absolute path.
    unchecked: []const u8,
};

/// Whether `target` is a profile file reached through a symlinked `agents` folder, or straight at the file an agent's
/// symlinked folder or symlinked profile file points to. Inside the resolved `agents` folder, `<name>/<file>` counts
/// by its place. Past that, every entry of the folder is listed, with no limit: a symlinked entry has its two files
/// resolved, and a plain folder has its two files checked with `lstat`, resolved only when one is a symlink.
///
/// When fx cannot check the folder, an entry, or a profile file in it, such as a folder it may not search, it cannot
/// tell which file a profile's link leads to, and a link can lead anywhere: the result is `unchecked`, and every
/// target counts until the folder can be checked again. One such entry does not stop the listing, so a profile file
/// behind a later entry is still found. Out of memory is returned, so the file tool fails.
fn checkAgents(arena: std.mem.Allocator, root: []const u8, target: []const u8) !AgentsCheck {
    const agents_path = try std.Io.Dir.path.join(arena, &.{ root, "agents" });
    const agents = switch (try resolve(arena, agents_path)) {
        .resolved => |path| path,
        // No agents folder can be there, so no agent's file can be behind a link.
        .nothing => return .none,
        .unchecked => |place| return .{ .unchecked = place },
    };
    if (name_fold.restInside(agents, target)) |rest| {
        if (isProfileRest(rest)) return .profile;
    }
    const io = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(io, agents, .{ .iterate = true }) catch |err| switch (err) {
        // No agents folder: no agent's file can be behind a link.
        error.FileNotFound, error.NotDir => return .none,
        else => return .{ .unchecked = agents },
    };
    defer dir.close(io);
    var unchecked: ?[]const u8 = null;
    var sub_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var it = dir.iterate();
    while (true) {
        const next = it.next(io) catch return .{ .unchecked = unchecked orelse agents };
        const entry = next orelse break;
        const kind = if (entry.kind == .unknown) kind: {
            const stat = io_mod.statFile(dir, entry.name, .{ .follow_symlinks = false }) catch {
                if (unchecked == null) unchecked = try std.Io.Dir.path.join(arena, &.{ agents, entry.name });
                continue;
            };
            break :kind stat.kind;
        } else entry.kind;
        if (kind != .sym_link and kind != .directory) continue;
        for (profile_files) |file| {
            if (kind == .directory) {
                // Most agent folders hold plain files: one lstat each, with no allocation.
                var sub: std.Io.Writer = .fixed(&sub_buffer);
                sub.print("{s}/{s}", .{ entry.name, file }) catch {
                    if (unchecked == null) unchecked = try std.Io.Dir.path.join(arena, &.{ agents, entry.name });
                    continue;
                };
                const stat = io_mod.statFile(dir, sub.buffered(), .{ .follow_symlinks = false }) catch |err| switch (err) {
                    // No such profile file: nothing behind it to find.
                    error.FileNotFound, error.NotDir => continue,
                    else => {
                        if (unchecked == null) unchecked = try std.Io.Dir.path.join(arena, &.{ agents, entry.name });
                        continue;
                    },
                };
                if (stat.kind != .sym_link) continue;
            }
            // A symlinked entry is resolved whole, also when its link dangles, so a file it would lead to counts. A
            // link to a plain file, such as a dotfiles README, leads to no agent's file.
            const file_path = try std.Io.Dir.path.join(arena, &.{ agents, entry.name, file });
            switch (try resolve(arena, file_path)) {
                .resolved => |resolved| if (name_fold.eql(resolved, target)) return .profile,
                .nothing => {},
                .unchecked => |place| if (unchecked == null) {
                    unchecked = place;
                },
            }
        }
    }
    if (unchecked) |path| return .{ .unchecked = path };
    return .none;
}

/// fx's folder, as written (`~/.fx`, or `$FX_HOME`) and resolved through its nearest folder that exists.
const FxFolder = struct { raw: []const u8, resolved: []const u8 };

/// fx's folder, or null with no home folder. Out of memory is returned: the unresolved folder would not name a target
/// that resolves through a symlink, so the write would pass.
fn fxFolder(arena: std.mem.Allocator) !?FxFolder {
    const home = io_mod.homeDir() orelse return null;
    const raw = (try profile_paths.activeRoot(arena, home)) orelse return null;
    const resolved = resolveStored(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => raw,
    };
    return .{ .raw = std.mem.trimEnd(u8, raw, "/"), .resolved = std.mem.trimEnd(u8, resolved, "/") };
}

/// Whether `rest`, a path relative to fx's folder, is `agents/<name>/profile.json` or `agents/<name>/prompt.md`.
fn isProfileFile(rest: []const u8) bool {
    const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
    if (!name_fold.eql(rest[0..slash], "agents")) return false;
    return isProfileRest(rest[slash + 1 ..]);
}

/// Whether `rest`, a path relative to the `agents` folder, is `<name>/profile.json` or `<name>/prompt.md`.
fn isProfileRest(rest: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rest, '/');
    const name = parts.next() orelse return false;
    if (name.len == 0) return false;
    const file = parts.next() orelse return false;
    if (parts.next() != null) return false;
    for (profile_files) |profile_file| {
        if (name_fold.eql(file, profile_file)) return true;
    }
    return false;
}

/// Whether `target` ends in one of `project_person_only_files`.
fn isProjectControlFile(target: []const u8) bool {
    for (project_person_only_files) |parts| {
        var current = target;
        var i = parts.len;
        while (i > 0) : (i -= 1) {
            if (!name_fold.eql(std.Io.Dir.path.basename(current), parts[i - 1])) break;
            if (i == 1) return true;
            current = std.Io.Dir.path.dirname(current) orelse break;
        }
    }
    return false;
}

fn partsEqual(rest: []const u8, parts: []const []const u8) bool {
    var it = std.mem.splitScalar(u8, rest, '/');
    for (parts) |part| {
        const next = it.next() orelse return false;
        if (!name_fold.eql(next, part)) return false;
    }
    return it.next() == null;
}

/// Whether changing `settings.json` from `before` (null when it does not exist) to `after` changes a key in
/// `authority_keys`, at the top level or under any `workspaces` entry. Text that does not parse as one JSON object
/// counts as a change on the side that has it: fx cannot tell what such a file would grant, so the person decides.
/// An unreadable `before` reads as empty, so a new file that sets any of the keys counts as a change. Text on either
/// side that nests deeper than `json_depth.max_depth` counts as a change: the comparison recurses, so fx does not
/// compare it, and fx's loader may still read it.
pub fn settingsChangeNeedsPerson(alloc: std.mem.Allocator, before: ?[]const u8, after: []const u8) !bool {
    if (json_depth.exceeds(after)) return true;
    if (before) |text| {
        if (json_depth.exceeds(text)) return true;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const after_root = (try parseObject(arena, after)) orelse return true;
    const before_root = if (before) |text| (try parseObject(arena, text)) orelse std.json.ObjectMap.empty else std.json.ObjectMap.empty;
    if (!authorityEqual(before_root, after_root)) return true;
    const before_spaces = before_root.get("workspaces");
    const after_spaces = after_root.get("workspaces");
    const before_map = objectOf(before_spaces);
    const after_map = objectOf(after_spaces);
    // A `workspaces` value that is not an object holds no entry fx reads, but a change to it is compared as a whole.
    if ((before_spaces != null and before_map == null) or (after_spaces != null and after_map == null)) {
        return !optionalValueEqual(before_spaces, after_spaces);
    }
    const b = before_map orelse std.json.ObjectMap.empty;
    const a = after_map orelse std.json.ObjectMap.empty;
    if (try workspacesDiffer(b, a)) return true;
    return workspacesDiffer(a, b);
}

/// Whether some entry of `from` differs from its entry in `to` in an authority key.
fn workspacesDiffer(from: std.json.ObjectMap, to: std.json.ObjectMap) !bool {
    var it = from.iterator();
    while (it.next()) |entry| {
        const other = to.get(entry.key_ptr.*);
        const this_map = objectOf(entry.value_ptr.*);
        const other_map = objectOf(other);
        if (this_map == null or (other != null and other_map == null)) {
            if (!optionalValueEqual(entry.value_ptr.*, other)) return true;
            continue;
        }
        if (!authorityEqual(this_map.?, other_map orelse std.json.ObjectMap.empty)) return true;
    }
    return false;
}

fn parseObject(arena: std.mem.Allocator, text: []const u8) !?std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return objectOf(value);
}

fn objectOf(value: ?std.json.Value) ?std.json.ObjectMap {
    const present = value orelse return null;
    return switch (present) {
        .object => |object| object,
        else => null,
    };
}

fn authorityEqual(a: std.json.ObjectMap, b: std.json.ObjectMap) bool {
    for (authority_keys) |key| {
        if (!optionalValueEqual(a.get(key), b.get(key))) return false;
    }
    return true;
}

fn optionalValueEqual(a: ?std.json.Value, b: ?std.json.Value) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return valueEqual(left, right);
}

/// Whether two JSON values are the same: objects compare by key, not by order, and numbers by their tag and value.
fn valueEqual(a: std.json.Value, b: std.json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .integer => |value| value == b.integer,
        .float => |value| value == b.float,
        .number_string => |value| std.mem.eql(u8, value, b.number_string),
        .string => |value| std.mem.eql(u8, value, b.string),
        .array => |items| blk: {
            if (items.items.len != b.array.items.len) break :blk false;
            for (items.items, b.array.items) |left, right| {
                if (!valueEqual(left, right)) break :blk false;
            }
            break :blk true;
        },
        .object => |object| blk: {
            if (object.count() != b.object.count()) break :blk false;
            var it = object.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!valueEqual(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

/// The tool error for a file tool on `target`, which `classify` found to be `control`, where no person can answer, as
/// in `fx ask`. Only an `unchecked` target checks the control locations again, to name the place fx could not check.
/// The caller owns the result.
pub fn noPersonRefusal(alloc: std.mem.Allocator, workspace_root: []const u8, control: Control, target: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shown = try displayTarget(arena, target);
    if (control == .unchecked) {
        // The place can be readable again by now; the change was refused all the same.
        const place = (try check(arena, workspace_root, null, target)).unchecked orelse return alloc.print(
            "fx could not check which file one of its control files leads to, so only you can allow a change to any file until it can. No one can answer a permission prompt here, so fx did not change {f}. Make this change yourself.",
            .{text_utils.terminalSafe(shown)},
        );
        const shown_place = try displayTarget(arena, place);
        return alloc.print(
            "fx cannot check {f}, so it cannot tell which file one of its control files leads to, and until it can, only you can allow a change to any file. No one can answer a permission prompt here, so fx did not change {f}. Make {f} readable again, for example with chmod u+rwx, or make this change yourself.",
            .{ text_utils.terminalSafe(shown_place), text_utils.terminalSafe(shown), text_utils.terminalSafe(shown_place) },
        );
    }
    return alloc.print(
        "{f} is one of fx's control files, so only you can allow a change to it, and no one can answer a permission prompt here. fx did not change it. Make this change yourself.",
        .{text_utils.terminalSafe(shown)},
    );
}

/// How the person reads `target`: under `~/.fx` (or `$FX_HOME`) or `~`, else as it is.
fn displayTarget(arena: std.mem.Allocator, target: []const u8) ![]const u8 {
    if (try fxFolder(arena)) |folder| {
        const root = folder.resolved;
        if (name_fold.restInside(root, target)) |rest| return arena.print("{s}/{s}", .{ profile_paths.displayRoot(), rest });
    }
    const home = io_mod.homeDir() orelse return target;
    const resolved = resolveStored(arena, home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => home,
    };
    const trimmed = std.mem.trimEnd(u8, resolved, "/");
    if (name_fold.restInside(trimmed, target)) |rest| return arena.print("~/{s}", .{rest});
    return target;
}

test "a settings change needs the person only when it changes an authority key" {
    const alloc = std.testing.allocator;
    const base =
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":1}}}}
    ;
    // A preference, in any order or spacing, does not.
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, base,
        \\{"workspaces":{"/w":{"hooks":{"a":1},"effort":"high"}},"permission_mode":"ask","theme":"light"}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"full-access","workspaces":{"/w":{"effort":"low","hooks":{"a":1}}}}
    ));
    // Removing a key changes it too.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","workspaces":{"/w":{"effort":"low","hooks":{"a":1}}}}
    ));
    // A workspace's hooks, and a new workspace that sets an authority key.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":2}}}}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":1}},"/x":{"permission_mode":"full-access"}}}
    ));
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, base,
        \\{"theme":"dark","permission_mode":"ask","workspaces":{"/w":{"effort":"low","hooks":{"a":1}},"/x":{"effort":"low"}}}
    ));
    // Every nested experimental switch counts.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"experimental":{"hooks":false}}
    ,
        \\{"experimental":{"hooks":true}}
    ));
}

test "isAuthorityKey matches every key in authority_keys, dotted children, and settingsChangeNeedsPerson" {
    const alloc = std.testing.allocator;
    for (authority_keys) |key| {
        try std.testing.expect(isAuthorityKey(key));
        const child = try alloc.print("{s}.nested.leaf", .{key});
        defer alloc.free(child);
        try std.testing.expect(isAuthorityKey(child));
        const after = try alloc.print("{{\"{s}\":true}}", .{key});
        defer alloc.free(after);
        try std.testing.expect(try settingsChangeNeedsPerson(alloc, "{}", after));
    }
    for ([_][]const u8{ "", ".", ".auto_upgrade", "theme", "fast_mode", "provider_strict", "Auto_Upgrade", "experimental_other", "hooks_extra", "permission_other" }) |key| {
        try std.testing.expect(!isAuthorityKey(key));
    }
}

test "a settings change to where fx copies the repository, which credential it sends, or which build it installs needs the person" {
    const alloc = std.testing.allocator;
    const base =
        \\{"theme":"dark","workspaces":{"/w":{"effort":"low"}}}
    ;
    for ([_][]const u8{ "sandbox_team", "sandbox_project", "credential_source", "auto_upgrade", "update_channel" }) |key| {
        var top_buffer: [256]u8 = undefined;
        var top: std.Io.Writer = .fixed(&top_buffer);
        try top.print("{{\"theme\":\"dark\",\"{s}\":\"x\",\"workspaces\":{{\"/w\":{{\"effort\":\"low\"}}}}}}", .{key});
        var space_buffer: [256]u8 = undefined;
        var space: std.Io.Writer = .fixed(&space_buffer);
        try space.print("{{\"theme\":\"dark\",\"workspaces\":{{\"/w\":{{\"effort\":\"low\",\"{s}\":\"x\"}}}}}}", .{key});
        for ([_][]const u8{ top.buffered(), space.buffered() }) |after| {
            std.testing.expect(try settingsChangeNeedsPerson(alloc, base, after)) catch |err| {
                std.debug.print("after {s}\n", .{after});
                return err;
            };
        }
    }
}

test "a change to env_allow needs the person, at the top level and under a workspace" {
    const alloc = std.testing.allocator;
    const base =
        \\{"experimental":{"remove_env_secrets":true},"env_allow":["NPM_TOKEN"],"workspaces":{"/w":{"env_allow":["GH_TOKEN"]}}}
    ;
    const changed = [_][]const u8{
        // Added, changed, and removed at the top level.
        \\{"experimental":{"remove_env_secrets":true},"env_allow":["NPM_TOKEN","AI_GATEWAY_API_KEY"],"workspaces":{"/w":{"env_allow":["GH_TOKEN"]}}}
        ,
        \\{"experimental":{"remove_env_secrets":true},"env_allow":["OPENAI_API_KEY"],"workspaces":{"/w":{"env_allow":["GH_TOKEN"]}}}
        ,
        \\{"experimental":{"remove_env_secrets":true},"workspaces":{"/w":{"env_allow":["GH_TOKEN"]}}}
        ,
        // Added, changed, and removed under a workspace.
        \\{"experimental":{"remove_env_secrets":true},"env_allow":["NPM_TOKEN"],"workspaces":{"/w":{"env_allow":["GH_TOKEN"]},"/x":{"env_allow":["AI_GATEWAY_API_KEY"]}}}
        ,
        \\{"experimental":{"remove_env_secrets":true},"env_allow":["NPM_TOKEN"],"workspaces":{"/w":{"env_allow":["OPENAI_API_KEY"]}}}
        ,
        \\{"experimental":{"remove_env_secrets":true},"env_allow":["NPM_TOKEN"],"workspaces":{"/w":{}}}
        ,
    };
    for (changed) |after| {
        errdefer std.debug.print("after {s}\n", .{after});
        try std.testing.expect(try settingsChangeNeedsPerson(alloc, base, after));
    }
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, null,
        \\{"env_allow":["AI_GATEWAY_API_KEY"]}
    ));
}

test "a new or unreadable settings file needs the person when fx cannot tell what it grants" {
    const alloc = std.testing.allocator;
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, null,
        \\{"theme":"dark"}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, null,
        \\{"permission_mode":"full-access"}
    ));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"theme":"dark"}
    , "not json"));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"theme":"dark"}
    , "[1]"));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc,
        \\{"theme":"dark"}
    ,
        \\{"theme":"dark","permission_mode":"ask","permission_mode":"full-access"}
    ));
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, "broken",
        \\{"theme":"dark"}
    ));
}

test "settings text nested deeper than fx compares counts as a change, on either side, and never crashes fx" {
    const alloc = std.testing.allocator;
    const at_limit = "{\"hooks\":" ++ text_utils.repeat("[", json_depth.max_depth - 1) ++ text_utils.repeat("]", json_depth.max_depth - 1) ++ "}";
    const past_limit = "{\"hooks\":" ++ text_utils.repeat("[", json_depth.max_depth) ++ text_utils.repeat("]", json_depth.max_depth) ++ "}";
    try std.testing.expect(!try settingsChangeNeedsPerson(alloc, at_limit, at_limit));
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, past_limit, past_limit));
    // fx's loader may still read a deep file, so a change that drops its rules is a change too.
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, past_limit,
        \\{"theme":"dark"}
    ));

    // Deep enough to overflow a recursive comparison's stack: a settings.json of under 64 KiB once crashed fx here.
    const levels = 1_000_000;
    const deep = try alloc.alloc(u8, "{\"hooks\":".len + 2 * levels + 1);
    defer alloc.free(deep);
    @memcpy(deep[0.."{\"hooks\":".len], "{\"hooks\":");
    @memset(deep["{\"hooks\":".len..][0..levels], '[');
    @memset(deep["{\"hooks\":".len + levels ..][0..levels], ']');
    deep[deep.len - 1] = '}';
    try std.testing.expect(try settingsChangeNeedsPerson(alloc, deep, deep));
}

/// The most bytes of each settings text that `fuzzSettingsChange` reads: fx's limit for a settings file.
const control_file_settings_buffer_bytes = 64 * 1024;

/// Reads a settings file's text before a change, then after it. Text that fx cannot read as one object always needs
/// the person, and the same readable text on both sides never does.
fn fuzzSettingsChange(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    const before_buffer = try alloc.alloc(u8, control_file_settings_buffer_bytes);
    defer alloc.free(before_buffer);
    const after_buffer = try alloc.alloc(u8, control_file_settings_buffer_bytes);
    defer alloc.free(after_buffer);
    const before = before_buffer[0..smith.slice(before_buffer)];
    const after = after_buffer[0..smith.slice(after_buffer)];
    const needs_person = try settingsChangeNeedsPerson(alloc, before, after);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const readable = !json_depth.exceeds(after) and try parseObject(arena_state.allocator(), after) != null;
    if (!readable) try std.testing.expect(needs_person);
    if (readable) try std.testing.expect(!try settingsChangeNeedsPerson(alloc, after, after));
}

test "a settings change is judged on fuzzed text before and after it, and text fx cannot read needs the person" {
    const seed = @import("fuzz_seed");
    const deep = "{\"hooks\":" ++ text_utils.repeat("[", 300) ++ text_utils.repeat("]", 300) ++ "}";
    try std.testing.fuzz({}, fuzzSettingsChange, .{
        .corpus = &([_][]const u8{
            seed.encode(&.{ .{ .bytes = "" }, .{ .bytes = "" } }),
            seed.encode(&.{ .{ .bytes = "{\"theme\":\"dark\"}" }, .{ .bytes = "{\"theme\":\"light\"}" } }),
            seed.encode(&.{ .{ .bytes = "{\"permission_mode\":\"ask\"}" }, .{ .bytes = "{\"permission_mode\":\"full-access\"}" } }),
            seed.encode(&.{ .{ .bytes = "{\"workspaces\":{\"/w\":{\"hooks\":{\"a\":1}}}}" }, .{ .bytes = "{\"workspaces\":{\"/w\":{\"hooks\":{\"a\":2}}}}" } }),
            seed.encode(&.{ .{ .bytes = "{\"workspaces\":[1]}" }, .{ .bytes = "{\"workspaces\":{\"/w\":7}}" } }),
            seed.encode(&.{ .{ .bytes = "{\"a\":1,\"a\":2}" }, .{ .bytes = "[1]" } }),
            seed.encode(&.{ .{ .bytes = "{\"experimental\":{\"hooks\":1.5e300}}" }, .{ .bytes = "{\"experimental\":{\"hooks\":123456789012345678901234567890}}" } }),
            seed.encode(&.{ .{ .bytes = deep }, .{ .bytes = deep } }),
        } ++ @import("fuzz_corpus").control_file_settings.*),
    });
}

test "every saved input of the control_file_settings fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").control_file_settings, control_file_settings_buffer_bytes);
}

test "profile files and project control files are named by their place" {
    try std.testing.expect(isProfileFile("agents/reviewer/profile.json"));
    try std.testing.expect(isProfileFile("Agents/reviewer/PROMPT.md"));
    try std.testing.expect(!isProfileFile("agents/reviewer/notes.md"));
    try std.testing.expect(!isProfileFile("agents/profile.json"));
    try std.testing.expect(!isProfileFile("agents/a/b/profile.json"));
    try std.testing.expect(isProjectControlFile("/Users/example/repo/.fx/hooks.json") and isProjectControlFile("/Users/example/repo/.FX/Hooks.json"));
    try std.testing.expect(!isProjectControlFile("/Users/example/repo/hooks.json") and !isProjectControlFile("/Users/example/repo/.fx/hooks.json.bak"));
}

test "project MCP files classify as person-only across spellings and env" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();
    for ([_][]const u8{ ".mcp.json", "/.mcp.json", ".fx/mcp.json", "/.fx/mcp.json", "/Users/example/ws/.mcp.json", "/Users/example/ws/.fx/mcp.json", "/Users/example/ws/.mcp.json/", "/Users/example/ws/.fx/mcp.json/", "/Users/example/ws///.mcp.json", "/Users/example/ws/.fx//mcp.json", "/Users/example/ws/sub/.mcp.json", "/Users/example/ws/sub/.fx/mcp.json", "/Users/example/ws/.MCP.JSON", "/Users/example/ws/.FX/MCP.JSON", "/Users/example/ws/.mcp.j\u{17F}on", "/Users/example/ws/.m\u{200C}cp.json", "/Users/example/ws/\u{F029}mcp.json", "/Users/example/ws/\u{F029}fx/mcp.j\u{17F}on", "/Users/example/ws/.f\u{200B}x/mcp.json" }) |p| try std.testing.expectEqual(Control.person_only, try classify(a, "", null, p));
    for ([_][]const u8{ "", "/", "mcp.json", "/mcp.json", "/Users/example/ws/mcp.json", "/Users/example/ws/foo.mcp.json", "/Users/example/ws/not.fx/mcp.json", "/Users/example/ws/mcp.json/.fx", "/Users/example/.mcp.json/repo/notes.txt", "/Users/example/.fx/mcp.json/notes.txt", "/Users/example/ws/.mcp.json.bak", "/Users/example/ws/.fx/mcp.json.bak", "/Users/example/ws/.fx/sub/mcp.json", "/Users/example/ws/.fx-other/mcp.json" }) |p| try std.testing.expectEqual(Control.none, try classify(a, "", null, p));
    for ([_][2][]const u8{ .{ "/Users/example/other/.fx/mcp.json", "/Users/example/other/real/mcp.json" }, .{ "/Users/example/other/alias/mcp.json", "/Users/example/other/.fx/mcp.json" } }) |pair| try std.testing.expectEqual(Control.person_only, try classify(a, "/Users/example/ws", pair[0], pair[1]));
}

test "fixed-seed fuzz: project control-file check matches folded targets and rejects decoys" {
    var prng = std.Random.DefaultPrng.init(0x2026_1228);
    const rng = prng.random();
    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    for (0..256) |_| {
        w.clearRetainingCapacity();
        const hit = rng.boolean();
        const root = ([_][]const u8{ "/Users/example/ws", "/Users/example/ws/sub", "/Users/example", "/" })[rng.uintLessThan(usize, 4)];
        try w.writer.writeAll(root);
        if (!std.mem.endsWith(u8, root, "/") or (hit and rng.boolean())) try w.writer.writeByte('/');
        for (if (hit) ([_][]const u8{ ".mcp.json", ".fx/mcp.json", ".fx/hooks.json" })[rng.uintLessThan(usize, 3)] else ([_][]const u8{ "mcp.json", "x.mcp.json", ".mcp.json.bak", ".fx/sub/mcp.json", ".fx-other/mcp.json", ".fx/mcp.json/x", "hooks.json" })[rng.uintLessThan(usize, 7)]) |c| {
            if (c != '/' and hit and rng.uintLessThan(u8, 5) == 0) try w.writer.writeAll("\u{200C}");
            if (hit and c == 's' and rng.boolean()) try w.writer.writeAll("\u{017F}") else if (hit and c == '.' and rng.boolean()) try w.writer.writeAll("\u{F029}") else try w.writer.writeByte(if (c != '/' and rng.boolean()) std.ascii.toUpper(c) else c);
        }
        if (rng.boolean()) try w.writer.writeByte('/');
        try std.testing.expectEqual(hit, isProjectControlFile(w.written()));
    }
}

/// A home folder with fx's folder, a dotfiles folder beside it, and a workspace, with `HOME` set for the test.
const SymlinkFixture = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    top: []u8,

    fn init(self: *SymlinkFixture, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const io = io_mod.getIo();
        for ([_][]const u8{ "home/.fx", "home/dotfiles", "workspace" }) |dir| try self.tmp.dir.createDirPath(io, dir);
        self.top = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.top);
        self.env = std.process.Environ.Map.init(alloc);
        const home = try std.Io.Dir.path.join(alloc, &.{ self.top, "home" });
        defer alloc.free(home);
        try self.env.put("HOME", home);
        io_mod.setEnvironMap(&self.env);
    }

    fn deinit(self: *SymlinkFixture, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        alloc.free(self.top);
        self.tmp.cleanup();
    }

    /// Makes `link`, relative to the top folder, a symlink to `target`, also relative to it.
    fn link(self: *SymlinkFixture, alloc: std.mem.Allocator, target: []const u8, link_path: []const u8, is_directory: bool) !void {
        const absolute = try std.Io.Dir.path.join(alloc, &.{ self.top, target });
        defer alloc.free(absolute);
        try self.tmp.dir.symLink(io_mod.getIo(), absolute, link_path, .{ .is_directory = is_directory });
    }

    fn write(self: *SymlinkFixture, path: []const u8) !void {
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = path, .data = "{}" });
    }

    fn classifyAt(self: *SymlinkFixture, alloc: std.mem.Allocator, relative: []const u8) !Control {
        const target = try std.Io.Dir.path.join(alloc, &.{ self.top, relative });
        defer alloc.free(target);
        const workspace = try std.Io.Dir.path.join(alloc, &.{ self.top, "workspace" });
        defer alloc.free(workspace);
        return classify(alloc, workspace, null, target);
    }
};

test "a control file or folder that is a symlink is the file it points to" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();

    // A symlinked agents folder, reached through a chain of two links.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/agents-real");
    try fx.link(alloc, "home/dotfiles/agents-real", "home/dotfiles/agents-hop", true);
    try fx.link(alloc, "home/dotfiles/agents-hop", "home/.fx/agents", true);
    // One agent's folder and one agent's file that are symlinks themselves.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/helper");
    try fx.link(alloc, "home/dotfiles/helper", "home/dotfiles/agents-real/helper", true);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/agents-real/writer");
    try fx.write("home/dotfiles/writer-prompt.md");
    try fx.link(alloc, "home/dotfiles/writer-prompt.md", "home/dotfiles/agents-real/writer/prompt.md", false);
    // Symlinked files, a symlinked sandbox folder, and a dangling symlink at mcp.json.
    try fx.write("home/dotfiles/hooks-real.json");
    try fx.link(alloc, "home/dotfiles/hooks-real.json", "home/.fx/hooks.json", false);
    try fx.write("home/dotfiles/settings-real.json");
    try fx.link(alloc, "home/dotfiles/settings-real.json", "home/.fx/settings.json", false);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/sandbox-real");
    try fx.link(alloc, "home/dotfiles/sandbox-real", "home/.fx/sandbox", true);
    try fx.link(alloc, "home/dotfiles/mcp-not-yet.json", "home/.fx/mcp.json", false);
    // A project whose .fx folder is a symlink.
    try fx.write("home/dotfiles/proj-mcp.json");
    try fx.link(alloc, "home/dotfiles/proj-mcp.json", "workspace/.mcp.json", false);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/project-fx");
    try fx.link(alloc, "home/dotfiles/project-fx", "workspace/.fx", true);

    const Case = struct { path: []const u8, control: Control };
    const cases = [_]Case{
        .{ .path = "home/dotfiles/agents-real/evil/profile.json", .control = .person_only },
        .{ .path = "home/dotfiles/agents-real/Evil/PROFILE.json", .control = .person_only },
        .{ .path = "home/dotfiles/helper/profile.json", .control = .person_only },
        .{ .path = "home/dotfiles/writer-prompt.md", .control = .person_only },
        .{ .path = "home/dotfiles/hooks-real.json", .control = .person_only },
        .{ .path = "home/dotfiles/settings-real.json", .control = .settings },
        .{ .path = "home/dotfiles/sandbox-real/config.json", .control = .person_only },
        .{ .path = "home/dotfiles/mcp-not-yet.json", .control = .person_only },
        .{ .path = "home/dotfiles/project-fx/hooks.json", .control = .person_only },
        .{ .path = "home/dotfiles/project-fx/mcp.json", .control = .person_only },
        .{ .path = "home/dotfiles/proj-mcp.json", .control = .person_only },
        // The places under fx's folder still count, as before.
        .{ .path = "home/.fx/mcp.json", .control = .person_only },
        .{ .path = "home/.fx/settings.json", .control = .settings },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.control, try fx.classifyAt(alloc, case.path)) catch |err| {
            std.debug.print("path {s}\n", .{case.path});
            return err;
        };
    }
    var hb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var mb: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(Control.person_only, try classify(alloc, try std.mem.print(&hb, "{s}/home", .{fx.top}), null, try std.mem.print(&mb, "{s}/home/.mcp.json", .{fx.top})));
    try fx.link(alloc, "home/dotfiles/dangling-mcp.json", "home/dotfiles/project-fx/mcp.json", false);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/dangling-mcp.json"));
    _ = fx.env.orderedRemove("HOME");
    io_mod.setEnvironMap(&fx.env);
    for ([_][]const u8{ "workspace/.mcp.json", "workspace/.fx/mcp.json" }) |p| try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, p));
    try fx.tmp.dir.deleteFile(io, "workspace/.mcp.json");
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/locked");
    try fx.link(alloc, "home/dotfiles/locked/mcp.json", "workspace/.mcp.json", false);
    const locked = try lockFolder(fx.tmp.dir, "home/dotfiles/locked");
    defer fx.tmp.dir.setFilePermissions(io, "home/dotfiles/locked", .fromMode(0o700), .{}) catch {};
    if (locked) try std.testing.expect(try fx.classifyAt(alloc, "workspace/notes.md") == .unchecked and try fx.classifyAt(alloc, "workspace/.mcp.json") == .person_only);
}

test "guidance files count by their place and through symlinks, and are not control files" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/skills-real");
    try fx.link(alloc, "home/dotfiles/skills-real", "home/.fx/skills", true);
    try fx.link(alloc, "home/dotfiles/rules-not-yet.md", "home/.fx/AGENTS.md", false);

    const Case = struct { path: []const u8, guides: bool };
    for ([_]Case{
        .{ .path = "home/.fx/AGENTS.md", .guides = true },
        .{ .path = "home/.fx/agents.md", .guides = true },
        .{ .path = "home/.fx/skills/release/SKILL.md", .guides = true },
        // A change straight to the file or folder a symlink leads to counts too.
        .{ .path = "home/dotfiles/skills-real/release/SKILL.md", .guides = true },
        .{ .path = "home/dotfiles/rules-not-yet.md", .guides = true },
        // Names beside them, and the same names in a workspace, are not fx's guidance.
        .{ .path = "home/.fx/skills.md", .guides = false },
        .{ .path = "home/dotfiles/README.md", .guides = false },
        .{ .path = "workspace/AGENTS.md", .guides = false },
        .{ .path = "workspace/.fx/skills/build/SKILL.md", .guides = false },
    }) |case| {
        const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, case.path });
        defer alloc.free(target);
        std.testing.expectEqual(case.guides, try guidesAgent(alloc, null, target)) catch |err| {
            std.debug.print("path {s}\n", .{case.path});
            return err;
        };
        // A guidance file is the review's to check, not the person's: it is no control file.
        try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, case.path));
    }
}

test "monitor records and logs are control files by their place and through a symlinked monitors folder" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/monitors-real");
    try fx.link(alloc, "home/dotfiles/monitors-real", "home/.fx/monitors", true);

    const Case = struct { path: []const u8, control: Control };
    for ([_]Case{
        // A missing record, its approvals, and its log count by their place under fx's folder.
        .{ .path = "home/.fx/monitors/session-a.json", .control = .person_only },
        .{ .path = "home/.fx/MONITORS/session-a.json", .control = .person_only },
        .{ .path = "home/.fx/monitors/session-a/mon-1.log", .control = .person_only },
        // A change straight to the folder the symlink leads to counts too.
        .{ .path = "home/dotfiles/monitors-real/session-b.json", .control = .person_only },
        .{ .path = "home/dotfiles/monitors-real/session-b/mon-2.log.1", .control = .person_only },
        // Names beside it are not fx's monitors.
        .{ .path = "home/.fx/monitors.json", .control = .none },
        .{ .path = "home/dotfiles/monitors-notes.md", .control = .none },
    }) |case| {
        std.testing.expectEqual(case.control, try fx.classifyAt(alloc, case.path)) catch |err| {
            std.debug.print("path {s}\n", .{case.path});
            return err;
        };
    }
}

test "the rex that fx runs is a control file by its place and through a linked version folder" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/Library/rex/1.0.1");
    try fx.tmp.dir.writeFile(io, .{ .sub_path = "home/Library/rex/1.0.1/rex", .data = "#!/bin/sh\n" });
    try fx.link(alloc, "home/Library/rex/1.0.1", "home/Library/rex/current", true);
    const root = try io_mod.dirRealpathAlloc(alloc, fx.tmp.dir, ".");
    defer alloc.free(root);
    const bin_dir = try std.Io.Dir.path.join(alloc, &.{ root, "home/Library/rex/current" });
    defer alloc.free(bin_dir);

    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/Library/rex/1.0.1/rex"));
    try fx.env.put("REX_BIN_DIR", bin_dir);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/Library/rex/1.0.1/rex"));
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/Library/rex/1.0.1/REX"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/Library/rex/1.0.1/notes.md"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/code/rex"));
}

test "a file in the same dotfiles folder that no control file points to is not a control file" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/agents");
    try fx.link(alloc, "home/dotfiles/agents", "home/.fx/agents", true);
    try fx.write("home/dotfiles/hooks-real.json");
    try fx.link(alloc, "home/dotfiles/hooks-real.json", "home/.fx/hooks.json", false);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/sandbox");
    try fx.link(alloc, "home/dotfiles/sandbox", "home/.fx/sandbox", true);

    for ([_][]const u8{
        "home/dotfiles/notes.md",
        "home/dotfiles/mcp.json",
        "home/dotfiles/settings.json",
        "home/dotfiles/hooks.json",
        "home/dotfiles/agents/README.md",
        "home/dotfiles/agents/reviewer/notes.md",
        "home/dotfiles/agents/profile.json",
        "home/dotfiles/sandbox/other.json",
        "workspace/notes.md",
    }) |path| {
        std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, path)) catch |err| {
            std.debug.print("path {s}\n", .{path});
            return err;
        };
    }
}

test "the path as the agent wrote it counts by its place under fx's folder, wherever its links lead" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const written = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/agents/helper/prompt.md" });
    defer alloc.free(written);
    const elsewhere = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/dotfiles/somewhere/else.md" });
    defer alloc.free(elsewhere);
    try std.testing.expectEqual(Control.person_only, try classify(alloc, "", written, elsewhere));
    const notes = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/agents/helper/notes.md" });
    defer alloc.free(notes);
    try std.testing.expectEqual(Control.none, try classify(alloc, "", notes, elsewhere));
}

test "every agent folder is listed, however many, so a symlinked one after them still counts" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    var name_buffer: [64]u8 = undefined;
    for (0..3000) |index| {
        var name: std.Io.Writer = .fixed(&name_buffer);
        try name.print("home/.fx/agents/d{d:0>5}", .{index});
        try fx.tmp.dir.createDirPath(io, name.buffered());
    }
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/helper");
    try fx.link(alloc, "home/dotfiles/helper", "home/.fx/agents/zz-helper", true);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/helper/prompt.md"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/dotfiles/helper/notes.md"));
}

test "an agent folder fx may not search makes every target count, and a profile file behind a later folder is still found" {
    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfReadPermissionsBypassed();
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    var name_buffer: [64]u8 = undefined;
    // Many unsearchable folders, so the listing meets one before the linked folder whatever its order.
    for (0..64) |index| {
        var name: std.Io.Writer = .fixed(&name_buffer);
        try name.print("home/.fx/agents/locked{d:0>2}", .{index});
        try fx.tmp.dir.createDirPath(io, name.buffered());
        try fx.tmp.dir.setFilePermissions(io, name.buffered(), .fromMode(0o000), .{});
    }
    defer for (0..64) |index| {
        var name: std.Io.Writer = .fixed(&name_buffer);
        name.print("home/.fx/agents/locked{d:0>2}", .{index}) catch continue;
        fx.tmp.dir.setFilePermissions(io, name.buffered(), .fromMode(0o700), .{}) catch {};
    };
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents/writer");
    try fx.write("home/dotfiles/writer-voice.md");
    try fx.link(alloc, "home/dotfiles/writer-voice.md", "home/.fx/agents/writer/prompt.md", false);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/writer-voice.md"));
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "home/dotfiles/notes.md"));
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "workspace/notes.md"));
}

test "an agents folder that cannot be listed makes every target count, and the refusal names it" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfReadPermissionsBypassed();
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents");
    try fx.tmp.dir.setFilePermissions(io, "home/.fx/agents", .fromMode(0o000), .{});
    defer fx.tmp.dir.setFilePermissions(io, "home/.fx/agents", .fromMode(0o700), .{}) catch {};
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "home/dotfiles/anything/prompt.md"));
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "home/dotfiles/anything/notes.md"));
    // The places of the control files still count as themselves.
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/.fx/mcp.json"));
    const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace/notes.md" });
    defer alloc.free(target);
    const refusal = try noPersonRefusal(alloc, "", .unchecked, target);
    defer alloc.free(refusal);
    try std.testing.expect(std.mem.find(u8, refusal, "fx cannot check ~/.fx/agents,") != null);
    try std.testing.expect(std.mem.find(u8, refusal, "Make ~/.fx/agents readable again") != null);
}

test "a plain agent folder fx may not search, whose profile links to a file outside, makes every target count" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents/helper");
    try fx.link(alloc, "home/dotfiles/real-prompt.txt", "home/.fx/agents/helper/prompt.md", false);
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/real-prompt.txt"));
    const testing_permissions = @import("testing_permissions");
    try testing_permissions.skipIfReadPermissionsBypassed();
    try fx.tmp.dir.setFilePermissions(io, "home/.fx/agents/helper", .fromMode(0o000), .{});
    defer fx.tmp.dir.setFilePermissions(io, "home/.fx/agents/helper", .fromMode(0o700), .{}) catch {};
    // The link's file, missing or not, and any other file: fx cannot tell which one the profile leads to.
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "home/dotfiles/real-prompt.txt"));
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "home/dotfiles/other.txt"));
    const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/dotfiles/real-prompt.txt" });
    defer alloc.free(target);
    const refusal = try noPersonRefusal(alloc, "", .unchecked, target);
    defer alloc.free(refusal);
    try std.testing.expect(std.mem.find(u8, refusal, "fx cannot check ~/.fx/agents/helper,") != null);
    try std.testing.expect(std.mem.find(u8, refusal, "fx did not change ~/dotfiles/real-prompt.txt") != null);
}

/// Makes folder `path`, relative to the fixture's top folder, unsearchable; the caller gives it back its mode. Returns
/// false when this process bypasses read/search permissions, so the caller skips.
fn lockFolder(dir: std.Io.Dir, path: []const u8) !bool {
    const testing_permissions = @import("testing_permissions");
    if (testing_permissions.canBypassReadPermissions()) return false;
    try dir.setFilePermissions(io_mod.getIo(), path, .fromMode(0o000), .{});
    return true;
}

test "a dangling relative link with .. inside a symlinked control folder is the file the system would make" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    // Each link names `..`, which the system reads from the folder the link really sits in, under dotfiles.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/fx/sandbox");
    try fx.link(alloc, "home/dotfiles/fx/sandbox", "home/.fx/sandbox", true);
    try fx.tmp.dir.symLink(io, "../sandbox-config.json", "home/dotfiles/fx/sandbox/config.json", .{});
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/fx/agents/helper");
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents");
    try fx.link(alloc, "home/dotfiles/fx/agents/helper", "home/.fx/agents/helper", true);
    try fx.tmp.dir.symLink(io, "../shared-prompt.md", "home/dotfiles/fx/agents/helper/prompt.md", .{});
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/project/fx");
    try fx.link(alloc, "home/dotfiles/project/fx", "workspace/.fx", true);
    try fx.tmp.dir.symLink(io, "../hooks.json", "home/dotfiles/project/fx/hooks.json", .{});

    for ([_][]const u8{
        "home/dotfiles/fx/sandbox-config.json",
        "home/dotfiles/fx/agents/shared-prompt.md",
        "home/dotfiles/project/hooks.json",
    }) |path| {
        std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, path)) catch |err| {
            std.debug.print("path {s}\n", .{path});
            return err;
        };
    }
}

test "a control folder fx may not search makes every target count, and the refusal names it" {
    const alloc = std.testing.allocator;
    const Case = struct {
        /// The folder made unsearchable, and the symlinked control file inside it.
        folder: []const u8,
        link: []const u8,
        /// The file the link points to, and how the refusal shows the folder.
        real: []const u8,
        shown: []const u8,
    };
    const cases = [_]Case{
        .{ .folder = "home/.fx/sandbox", .link = "home/.fx/sandbox/config.json", .real = "home/dotfiles/sandbox-config.json", .shown = "~/.fx/sandbox" },
        .{ .folder = "workspace/.fx", .link = "workspace/.fx/hooks.json", .real = "home/dotfiles/project-hooks.json", .shown = "/workspace/.fx" },
        .{ .folder = "home/.fx", .link = "home/.fx/hooks-trust.json", .real = "home/dotfiles/trust-real.json", .shown = "~/.fx" },
        .{ .folder = "home/.fx", .link = "home/.fx/mcp.json", .real = "home/dotfiles/mcp-real.json", .shown = "~/.fx" },
    };
    const io = io_mod.getIo();
    for (cases) |case| {
        errdefer std.debug.print("folder {s}\n", .{case.folder});
        var fx: SymlinkFixture = undefined;
        try fx.init(alloc);
        defer fx.deinit(alloc);
        try fx.tmp.dir.createDirPath(io, case.folder);
        try fx.write(case.real);
        try fx.link(alloc, case.real, case.link, false);
        const locked = try lockFolder(fx.tmp.dir, case.folder);
        // A folder left locked fails only the temporary folder's cleanup, which reports it.
        defer fx.tmp.dir.setFilePermissions(io, case.folder, .fromMode(0o700), .{}) catch {};
        if (!locked) return error.SkipZigTest;
        // The file the hidden link points to, and any other file: fx cannot tell which one the link leads to.
        try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, case.real));
        try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "home/dotfiles/notes.md"));
        const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, case.real });
        defer alloc.free(target);
        const workspace = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace" });
        defer alloc.free(workspace);
        const refusal = try noPersonRefusal(alloc, workspace, .unchecked, target);
        defer alloc.free(refusal);
        const cannot = try alloc.print("fx cannot check {s}{s},", .{ if (case.shown[0] == '/') fx.top else "", case.shown });
        defer alloc.free(cannot);
        std.testing.expect(std.mem.find(u8, refusal, cannot) != null) catch |err| {
            std.debug.print("refusal {s}\n", .{refusal});
            return err;
        };
    }
}

test "a symlink to a plain file in the agents folder is no agent, and a dangling one to a folder still counts" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents");
    try fx.write("home/dotfiles/README.md");
    try fx.link(alloc, "home/dotfiles/README.md", "home/.fx/agents/README.md", false);
    try fx.link(alloc, "home/dotfiles/future-agent", "home/.fx/agents/future", true);
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "workspace/notes.md"));
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "home/dotfiles/README.md"));
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/dotfiles/future-agent/prompt.md"));
}

test "a control file named with letters a file system reads as its ASCII name is a control file, and other non-ASCII names are not" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const Case = struct { relative: []const u8, control: Control };
    const cases = [_]Case{
        // Letters that case-insensitive APFS opens as the ASCII name.
        .{ .relative = "home/.fx/hook\u{17F}.json", .control = .person_only },
        .{ .relative = "home/.fx/mcp.j\u{17F}on", .control = .person_only },
        .{ .relative = "home/.fx/\u{17F}etting\u{17F}.json", .control = .settings },
        .{ .relative = "home/.fx/\u{17F}andbox/con\u{FB01}g.json", .control = .person_only },
        .{ .relative = "home/.fx/agent\u{17F}/helper/pro\u{FB01}le.json", .control = .person_only },
        .{ .relative = "home/.fx/monitor\u{17F}/watch.json", .control = .person_only },
        .{ .relative = "home/.fx/hoo\u{212A}s.json", .control = .person_only },
        .{ .relative = "workspace/.fx/hook\u{17F}.json", .control = .person_only },
        // A code point HFS+ and casefolded Linux folders leave out of a name, and one exFAT stores for a dot.
        .{ .relative = "home/.fx/hoo\u{200C}ks.json", .control = .person_only },
        .{ .relative = "workspace/\u{F029}fx/hooks.json", .control = .person_only },
        // Names that stay different files: another letter, a combining mark, a fullwidth letter.
        .{ .relative = "home/.fx/Stra\u{DF}e.md", .control = .none },
        .{ .relative = "home/.fx/hooks\u{307}.json", .control = .none },
        .{ .relative = "home/.fx/hook\u{FF53}.json", .control = .none },
        .{ .relative = "home/.fx/sett\u{130}ngs.json", .control = .none },
        .{ .relative = "home/.fx/se\u{FF54}tings.json", .control = .none },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.control, try fx.classifyAt(alloc, case.relative)) catch |err| {
            std.debug.print("path {s}\n", .{case.relative});
            return err;
        };
    }
    // The path as the agent wrote it counts too, wherever its links lead.
    const elsewhere = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/dotfiles/hooks.json" });
    defer alloc.free(elsewhere);
    for ([_][]const u8{ "home/.fx/hook\u{17F}.json", "workspace/.fx/hoo\u{212A}s.json" }) |relative| {
        const written = try std.Io.Dir.path.join(alloc, &.{ fx.top, relative });
        defer alloc.free(written);
        const workspace = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace" });
        defer alloc.free(workspace);
        try std.testing.expectEqual(Control.person_only, try classify(alloc, workspace, written, elsewhere));
    }
    // The refusal shows the name as written.
    const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/hook\u{17F}.json" });
    defer alloc.free(target);
    const refusal = try noPersonRefusal(alloc, "", .person_only, target);
    defer alloc.free(refusal);
    try std.testing.expect(std.mem.find(u8, refusal, "~/.fx/hook\u{17F}.json is one of fx's control files") != null);
}

test "on a case-insensitive volume, a look-alike name opens the existing control file and is a control file" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    try fx.write("home/.fx/hooks.json");
    // Only a volume that opens the look-alike name as the existing file shows the symptom.
    fx.tmp.dir.access(io_mod.getIo(), "home/.fx/hook\u{17F}.json", .{}) catch return error.SkipZigTest;
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/.fx/hook\u{17F}.json"));
}

test "the refusal for a control file names it, also while an agent folder cannot be checked" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/.fx/agents/locked");
    const locked = try lockFolder(fx.tmp.dir, "home/.fx/agents/locked");
    // A folder left locked fails only the temporary folder's cleanup, which reports it.
    defer fx.tmp.dir.setFilePermissions(io, "home/.fx/agents/locked", .fromMode(0o700), .{}) catch {};
    if (!locked) return error.SkipZigTest;
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/.fx/mcp.json"));
    const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/mcp.json" });
    defer alloc.free(target);
    const refusal = try noPersonRefusal(alloc, "", .person_only, target);
    defer alloc.free(refusal);
    std.testing.expect(std.mem.find(u8, refusal, "~/.fx/mcp.json is one of fx's control files") != null) catch |err| {
        std.debug.print("refusal {s}\n", .{refusal});
        return err;
    };
}

test "a dangling control link whose target passes a symlinked folder before .. is the file the system would make" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    // `~/.fx/sub` links into the workspace, so the system reads `sub/..` as the workspace, not as `~/.fx`.
    try fx.tmp.dir.createDirPath(io, "workspace/deep");
    try fx.link(alloc, "workspace/deep", "home/.fx/sub", true);
    try fx.tmp.dir.symLink(io, "sub/../planted-mcp.json", "home/.fx/mcp.json", .{});
    const absolute = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/sub/../planted-hooks.json" });
    defer alloc.free(absolute);
    try fx.tmp.dir.symLink(io, absolute, "home/.fx/hooks.json", .{});

    const Case = struct { path: []const u8, control: Control };
    const cases = [_]Case{
        .{ .path = "workspace/planted-mcp.json", .control = .person_only },
        .{ .path = "workspace/planted-hooks.json", .control = .person_only },
        // The places the links read as, with `sub/..` folded away, are plain files.
        .{ .path = "home/.fx/planted-mcp.json", .control = .none },
        .{ .path = "home/.fx/planted-hooks.json", .control = .none },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.control, try fx.classifyAt(alloc, case.path)) catch |err| {
            std.debug.print("path {s}\n", .{case.path});
            return err;
        };
    }
}

test "a symlinked control folder that leads into a folder fx may not search: the refusal names that folder" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    // `~/.fx` stays readable; the link leads into `~/dotfiles/locked`, which is not.
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/locked/sandbox");
    try fx.link(alloc, "home/dotfiles/locked/sandbox", "home/.fx/sandbox", true);
    const locked = try lockFolder(fx.tmp.dir, "home/dotfiles/locked");
    // A folder left locked fails only the temporary folder's cleanup, which reports it.
    defer fx.tmp.dir.setFilePermissions(io, "home/dotfiles/locked", .fromMode(0o700), .{}) catch {};
    if (!locked) return error.SkipZigTest;
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "workspace/notes.md"));
    const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace/notes.md" });
    defer alloc.free(target);
    const refusal = try noPersonRefusal(alloc, "", .unchecked, target);
    defer alloc.free(refusal);
    std.testing.expect(std.mem.find(u8, refusal, "fx cannot check ~/dotfiles/locked,") != null) catch |err| {
        std.debug.print("refusal {s}\n", .{refusal});
        return err;
    };
}

test "a symlinked agents folder or agent folder that leads into a folder fx may not search: the refusal names that folder" {
    const alloc = std.testing.allocator;
    const Case = struct {
        /// The symlinked agents folder or agent folder, and the folder it leads to inside `home/dotfiles/locked`.
        link: []const u8,
        real: []const u8,
    };
    const cases = [_]Case{
        .{ .link = "home/.fx/agents", .real = "home/dotfiles/locked/agents" },
        .{ .link = "home/.fx/agents/helper", .real = "home/dotfiles/locked/helper" },
    };
    const io = io_mod.getIo();
    for (cases) |case| {
        errdefer std.debug.print("link {s}\n", .{case.link});
        var fx: SymlinkFixture = undefined;
        try fx.init(alloc);
        defer fx.deinit(alloc);
        // `~/.fx` and the folder that holds the link stay readable; the link leads into `~/dotfiles/locked`, which is not.
        try fx.tmp.dir.createDirPath(io, case.real);
        if (std.Io.Dir.path.dirname(case.link)) |parent| try fx.tmp.dir.createDirPath(io, parent);
        try fx.link(alloc, case.real, case.link, true);
        const locked = try lockFolder(fx.tmp.dir, "home/dotfiles/locked");
        // A folder left locked fails only the temporary folder's cleanup, which reports it.
        defer fx.tmp.dir.setFilePermissions(io, "home/dotfiles/locked", .fromMode(0o700), .{}) catch {};
        if (!locked) return error.SkipZigTest;
        try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "workspace/notes.md"));
        const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace/notes.md" });
        defer alloc.free(target);
        const refusal = try noPersonRefusal(alloc, "", .unchecked, target);
        defer alloc.free(refusal);
        std.testing.expect(std.mem.find(u8, refusal, "fx cannot check ~/dotfiles/locked,") != null) catch |err| {
            std.debug.print("refusal {s}\n", .{refusal});
            return err;
        };
    }
}

test "a dangling control link that loops through a missing folder leads to no file, so other targets need no person" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    // `missing/..` folds back to `~/.fx`, so the link names itself again and again, as the system finds too.
    try fx.tmp.dir.symLink(io_mod.getIo(), "missing/../mcp.json", "home/.fx/mcp.json", .{});
    try std.testing.expectEqual(Control.none, try fx.classifyAt(alloc, "workspace/notes.md"));
    try std.testing.expectEqual(Control.person_only, try fx.classifyAt(alloc, "home/.fx/mcp.json"));
}

test "a control link at the head of a chain longer than fx follows makes the file at its end count" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    // `~/.fx/settings.json` leads through more links than fx follows, none of them back to an earlier one, to a
    // missing workspace file. The system follows them all, so a write there writes the settings file.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const links = pathing.max_create_target_links + 1;
    for (0..links) |index| {
        const name = if (index == 0) "home/.fx/settings.json" else try arena.print("home/dotfiles/chain{d}", .{index});
        const next = if (index + 1 == links)
            try arena.print("{s}/workspace/settings-end.json", .{fx.top})
        else
            try arena.print("{s}/home/dotfiles/chain{d}", .{ fx.top, index + 1 });
        try fx.tmp.dir.symLink(io, next, name, .{});
    }
    try std.testing.expectEqual(Control.unchecked, try fx.classifyAt(alloc, "workspace/settings-end.json"));
}

const fx_home_folder_fuzz_buffer_bytes = 2048;

fn fuzzFxHomeFolderMatch(_: void, smith: *std.testing.Smith) !void {
    var root_buf: [fx_home_folder_fuzz_buffer_bytes]u8 = undefined;
    var path_buf: [fx_home_folder_fuzz_buffer_bytes]u8 = undefined;
    const root = root_buf[0..smith.slice(&root_buf)];
    const path = path_buf[0..smith.slice(&path_buf)];
    const matched = isPathInFolder(root, path);
    const trimmed_root = std.mem.trimEnd(u8, root, "/");
    if (trimmed_root.len == 0) {
        try std.testing.expect(!matched);
        return;
    }
    const trimmed_path = std.mem.trimEnd(u8, path, "/");
    try std.testing.expectEqual(matched, isPathInFolder(root, trimmed_path));
    try std.testing.expect(isPathInFolder(root, trimmed_root));
    var joined_buf: [fx_home_folder_fuzz_buffer_bytes + 16]u8 = undefined;
    const child = try std.mem.print(&joined_buf, "{s}/item.json", .{trimmed_root});
    try std.testing.expect(isPathInFolder(root, child));
    const sibling = try std.mem.print(&joined_buf, "{s}-other/x", .{trimmed_root});
    try std.testing.expect(!isPathInFolder(root, sibling));
    if (matched and trimmed_path.len > 0) {
        const nested = try std.mem.print(&joined_buf, "{s}/child", .{trimmed_path});
        try std.testing.expect(isPathInFolder(root, nested));
    }
}

test "fx home folder path check matches the folder and its children without matching siblings, on fuzzed bytes" {
    const seed = @import("fuzz_seed");
    try std.testing.fuzz({}, fuzzFxHomeFolderMatch, .{
        .corpus = &([_][]const u8{
            seed.encode(&.{ .{ .bytes = "/Users/example/.fx" }, .{ .bytes = "/Users/example/.fx/auth.json" } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/.fx/" }, .{ .bytes = "/Users/example/.fx" } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/.fx" }, .{ .bytes = "/Users/example/.FX/hosts/g.json" } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/.fx" }, .{ .bytes = "/Users/example/.f\u{200C}x/notes.txt" } }),
            seed.encode(&.{ .{ .bytes = "/Users/example/.fx" }, .{ .bytes = "/Users/example/.fx-other/a" } }),
            seed.encode(&.{ .{ .bytes = "/" }, .{ .bytes = "/anything" } }),
            seed.encode(&.{ .{ .bytes = "" }, .{ .bytes = "" } }),
        } ++ @import("fuzz_corpus").control_file_fx_folder.*),
    });
}

test "every saved input of the control_file_fx_folder fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").control_file_fx_folder, fx_home_folder_fuzz_buffer_bytes);
}

test "inFxFolderOrGuidesAgent matches every path under fx's folder across symlinks and FX_HOME, and rejects siblings" {
    const alloc = std.testing.allocator;
    var fx: SymlinkFixture = undefined;
    try fx.init(alloc);
    defer fx.deinit(alloc);
    const io = io_mod.getIo();
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/linked");
    try fx.link(alloc, "home/dotfiles/linked", "home/.fx/linked", true);

    const Case = struct { path: []const u8, written: ?[]const u8 = null, expected: bool };
    for ([_]Case{
        .{ .path = "home/.fx", .expected = true },
        .{ .path = "home/.fx/auth.json", .expected = true },
        .{ .path = "home/.fx/hosts/group.json", .expected = true },
        .{ .path = "home/.fx/mcp-credentials/credentials-v2.json", .expected = true },
        .{ .path = "home/.fx/notes.txt", .expected = true },
        .{ .path = "home/.FX/logins/a.json", .expected = true },
        .{ .path = "home/.f\u{200C}x/rex/r.json", .expected = true },
        .{ .path = "home/\u{F029}fx/run/pid", .expected = true },
        .{ .path = "home/dotfiles/linked/x.json", .written = "home/.fx/linked/x.json", .expected = true },
        .{ .path = "home/.fx-other/auth.json", .expected = false },
        .{ .path = "home/notes.txt", .expected = false },
        .{ .path = "workspace/.fx/notes.txt", .expected = false },
        .{ .path = "workspace/.fx/skills/build/SKILL.md", .expected = false },
    }) |case| {
        const target = try std.Io.Dir.path.join(alloc, &.{ fx.top, case.path });
        defer alloc.free(target);
        const written = if (case.written) |rel| try std.Io.Dir.path.join(alloc, &.{ fx.top, rel }) else null;
        defer if (written) |w| alloc.free(w);
        try std.testing.expectEqual(case.expected, try inFxFolderOrGuidesAgent(alloc, written, target));
    }

    // Symlink alias into ~/.fx -> symlinked subdir, empty written path, and direct write to symlinked subdir destination.
    try fx.link(alloc, "home/.fx", "home/alias-fx", true);
    try fx.tmp.dir.createDirPath(io, "home/dotfiles/hosts");
    try fx.link(alloc, "home/dotfiles/hosts", "home/.fx/hosts", true);
    const alias_written = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/alias-fx/linked/x.json" });
    defer alloc.free(alias_written);
    const linked_target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/dotfiles/linked/x.json" });
    defer alloc.free(linked_target);
    try std.testing.expect(try inFxFolderOrGuidesAgent(alloc, alias_written, linked_target));
    const host_target = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/dotfiles/hosts/group.json" });
    defer alloc.free(host_target);
    try std.testing.expect(try inFxFolderOrGuidesAgent(alloc, null, host_target));
    const plain_ws = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace/plain.txt" });
    defer alloc.free(plain_ws);
    try std.testing.expect(!try inFxFolderOrGuidesAgent(alloc, "", plain_ws));

    // Symlinked HOME combined with written path via real HOME into symlinked subdir.
    try fx.link(alloc, "home", "home-link", true);
    const home_link = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home-link" });
    defer alloc.free(home_link);
    try fx.env.put("HOME", home_link);
    const real_written = try std.Io.Dir.path.join(alloc, &.{ fx.top, "home/.fx/linked/x.json" });
    defer alloc.free(real_written);
    try std.testing.expect(try inFxFolderOrGuidesAgent(alloc, real_written, linked_target));

    // Custom FX_HOME inside the workspace is matched, while its sibling is not.
    const custom_fx = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace/.my-fx" });
    defer alloc.free(custom_fx);
    try profile_paths.useFxHome(custom_fx, null);
    defer profile_paths.resetFxHomeForTest();
    const inside = try std.Io.Dir.path.join(alloc, &.{ custom_fx, "intercom/state.json" });
    defer alloc.free(inside);
    const sibling = try std.Io.Dir.path.join(alloc, &.{ fx.top, "workspace/.my-fx-other/state.json" });
    defer alloc.free(sibling);
    try std.testing.expect(try inFxFolderOrGuidesAgent(alloc, inside, inside));
    try std.testing.expect(!try inFxFolderOrGuidesAgent(alloc, sibling, sibling));

    // A top-level symlink pointing to "/" fails closed (matching guidesAgent), and an FX_HOME resolving to "/"
    // (trimmed to "" by fxFolder) fails closed without calling openDirAbsolute on an empty path.
    profile_paths.resetFxHomeForTest();
    try fx.tmp.dir.symLink(io, "/", "home/.fx/skills", .{ .is_directory = true });
    try std.testing.expect(try inFxFolderOrGuidesAgent(alloc, plain_ws, plain_ws));
    try profile_paths.useFxHome("/.", null);
    try std.testing.expect(try inFxFolderOrGuidesAgent(alloc, plain_ws, plain_ws));
}

test "fixed-seed fuzz: isPathInFolder matches case-folded children and rejects siblings" {
    var prng = std.Random.DefaultPrng.init(0x2026_1226);
    const rand = prng.random();
    const roots = [_][]const u8{ "/Users/example/.fx", "/tmp/ws/.my-fx", "/var/data/fx-home/" };
    const names = [_][]const u8{ "auth.json", "hosts/g.json", "logins/a", "rex/r.json", "notes.txt", "a/b/c" };
    var root_var: [128]u8 = undefined;
    var path_buf: [256]u8 = undefined;
    for (0..256) |_| {
        const root = roots[rand.uintLessThan(usize, roots.len)];
        const trimmed = std.mem.trimEnd(u8, root, "/");
        for (trimmed, 0..) |ch, idx| {
            root_var[idx] = if (std.ascii.isAlphabetic(ch) and rand.boolean()) std.ascii.toUpper(ch) else ch;
        }
        const folded = root_var[0..trimmed.len];
        const name = names[rand.uintLessThan(usize, names.len)];
        const child = try std.mem.print(&path_buf, "{s}/{s}", .{ folded, name });
        try std.testing.expect(isPathInFolder(root, child));
        const sibling = try std.mem.print(&path_buf, "{s}_copy/{s}", .{ folded, name });
        try std.testing.expect(!isPathInFolder(root, sibling));
    }
}
