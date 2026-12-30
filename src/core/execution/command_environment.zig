const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const host_target = @import("../hosts/target.zig");
const types = @import("../shared/types.zig");

pub const Profile = enum {
    clean,
    user,
};

/// Captured-command startup semantics bound into permission admission.
///
/// The shell path is part of explicit native profiles so execution cannot
/// silently switch environments after permission has been granted.
pub const Environment = union(enum) {
    legacy,
    clean: []const u8,
    user: []const u8,
    workspace_clean,

    pub fn eql(self: Environment, other: Environment) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .legacy, .workspace_clean => true,
            .clean => |path| std.mem.eql(u8, path, other.clean),
            .user => |path| std.mem.eql(u8, path, other.user),
        };
    }

    pub fn requiresShellRoute(self: Environment) bool {
        return switch (self) {
            .clean, .user => true,
            .legacy, .workspace_clean => false,
        };
    }
};

/// Where an admitted command runs: this machine, the kept remote
/// sandbox, or a fresh isolated sandbox. A grant binds it, so a grant for one
/// placement never approves another.
pub const Placement = types.CommandPlacement;

const permission_identity_prefix = "@fx-terminal-env:";
const workspace_clean_permission_identity_prefix = "@fx-workspace-clean:";
const any_env_permission_identity_prefix = "@fx-any-env:";
const tty_permission_identity_prefix = "@fx-shell-mode:tty:";
const placement_permission_identity_prefix = "@fx-placement:";
const remote_placement_tag = "remote:";
const isolated_placement_tag = "isolated/";
/// The name of the default profile, which every isolated run without a profile uses.
pub const default_profile_name = "default";
/// The longest profile name fx accepts. The error texts that name the rule use it too.
pub const max_profile_name_len: usize = 40;

/// Whether a captured command runs once, as a background streaming monitor, or
/// on a recurring monitor schedule.
pub const MonitorKind = enum {
    none,
    stream,
    scheduled,
};

pub noinline fn isExplicitPermissionCommandIdentity(value: []const u8) bool {
    return std.mem.startsWith(u8, value, permission_identity_prefix) or
        std.mem.startsWith(u8, value, workspace_clean_permission_identity_prefix) or
        std.mem.startsWith(u8, value, tty_permission_identity_prefix) or
        std.mem.startsWith(u8, value, placement_permission_identity_prefix);
}

noinline fn prependPrefix(
    alloc: std.mem.Allocator,
    prefix: []const u8,
    value: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ prefix, value });
}

/// Binds shell startup to a retained command grant. `.legacy` keeps the
/// plain-command identity for read-only backward compatibility;
/// `.workspace_clean` wraps with `@fx-workspace-clean:`; `.clean` and `.user`
/// bind the selected shell. The caller owns the returned slice.
pub fn permissionCommandIdentity(
    alloc: std.mem.Allocator,
    environment: Environment,
    command: []const u8,
) ![]u8 {
    return switch (environment) {
        .legacy => alloc.dupe(u8, command),
        .workspace_clean => prependPrefix(alloc, workspace_clean_permission_identity_prefix, command),
        .clean => |path| formatPermissionCommandIdentity(alloc, "clean", path, command),
        .user => |path| formatPermissionCommandIdentity(alloc, "user", path, command),
    };
}

/// Wraps `command` solely for cross-profile saved deny keys. Not stripped by
/// `parsePermissionIdentity` and excluded from
/// `isExplicitPermissionCommandIdentity`. The caller owns the returned slice.
pub fn anyEnvironmentPermissionCommandIdentity(
    alloc: std.mem.Allocator,
    command: []const u8,
) std.mem.Allocator.Error![]u8 {
    return prependPrefix(alloc, any_env_permission_identity_prefix, command);
}

pub fn ttyPermissionCommandIdentity(
    alloc: std.mem.Allocator,
    environment: Environment,
    command: []const u8,
) ![]u8 {
    const identity = try permissionCommandIdentity(alloc, environment, command);
    defer alloc.free(identity);
    return prependPrefix(alloc, tty_permission_identity_prefix, identity);
}

/// Which project a placed command runs in. A grant names the project, so it
/// never covers another project, and a grant made before a project exists does
/// not cover a run after setup (spec A1). `setup` is a remote run whose project is
/// not set up yet. `provider` is a third-party provider, which names no project.
pub const Destination = union(enum) {
    project: []const u8,
    setup,
    provider,
};

const setup_destination_text = "setup";
const provider_destination_text = "provider";

/// Writes a project id so it holds no `:`. Letters, digits, `_` and `-` stay as
/// they are; every other byte becomes `%xx`, so the id stays readable to a
/// reviewer and cannot end the destination early.
fn writeProjectId(writer: *std.Io.Writer, id: []const u8) !void {
    for (id) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') {
            try writer.writeByte(byte);
        } else {
            try writer.print("%{x:0>2}", .{byte});
        }
    }
}

/// Binds a permission identity to its placement and destination. A local command
/// keeps the identity it had before placements existed, so saved grants still
/// match it. An isolated command names its profile, and a null profile means
/// `default`, so the two bind the same grant. The caller owns the returned slice.
pub fn placementPermissionCommandIdentity(
    alloc: std.mem.Allocator,
    placement: Placement,
    profile: ?[]const u8,
    destination: Destination,
    identity: []const u8,
) ![]u8 {
    if (comptime host_target.is_wasm) return alloc.dupe(u8, identity);
    if (placement == .local) return alloc.dupe(u8, identity);
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    switch (destination) {
        .project => |id| try writeProjectId(&text.writer, id),
        .setup => try text.writer.writeAll(setup_destination_text),
        .provider => try text.writer.writeAll(provider_destination_text),
    }
    const destination_text = text.written();
    return switch (placement) {
        .local => unreachable,
        .remote => alloc.print(
            placement_permission_identity_prefix ++ remote_placement_tag ++ "{s}:{s}",
            .{ destination_text, identity },
        ),
        .isolated => alloc.print(
            placement_permission_identity_prefix ++ isolated_placement_tag ++ "{s}:{s}:{s}",
            .{ profile orelse default_profile_name, destination_text, identity },
        ),
    };
}

/// Removes the prefix that `placementPermissionCommandIdentity` writes: the
/// placement, the profile of an isolated run, and the destination. An unknown
/// placement name, a profile name outside `a-z 0-9 _ -`, or a missing destination
/// leaves the identity unchanged.
fn withoutPlacement(identity: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, identity, placement_permission_identity_prefix)) return identity;
    const rest = identity[placement_permission_identity_prefix.len..];
    if (std.mem.startsWith(u8, rest, remote_placement_tag)) {
        return withoutDestination(rest[remote_placement_tag.len..], identity);
    }
    if (std.mem.startsWith(u8, rest, isolated_placement_tag)) {
        const after_tag = rest[isolated_placement_tag.len..];
        const name_end = std.mem.findScalar(u8, after_tag, ':') orelse return identity;
        if (!isProfileName(after_tag[0..name_end])) return identity;
        return withoutDestination(after_tag[name_end + 1 ..], identity);
    }
    return identity;
}

/// Skips the destination that starts `text`, up to its `:`. `unchanged` is the
/// whole identity, returned when no destination ends in `text`.
fn withoutDestination(text: []const u8, unchanged: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, ':') orelse return unchanged;
    return text[end + 1 ..];
}

/// A profile name is 1 to 40 characters of `a-z`, `0-9`, `_`, and `-`.
pub fn isProfileName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_profile_name_len) return false;
    for (name) |byte| {
        const allowed = (byte >= 'a' and byte <= 'z') or
            (byte >= '0' and byte <= '9') or
            byte == '_' or
            byte == '-';
        if (!allowed) return false;
    }
    return true;
}

fn formatPermissionCommandIdentity(
    alloc: std.mem.Allocator,
    profile: []const u8,
    shell_path: []const u8,
    command: []const u8,
) ![]u8 {
    return alloc.print(
        permission_identity_prefix ++ "{s}:{d}:{s}::{s}",
        .{ profile, shell_path.len, shell_path, command },
    );
}

const ParsedPermissionIdentity = struct {
    shell_path: ?[]const u8,
    command: []const u8,
};

fn parsePermissionIdentity(identity: []const u8) ParsedPermissionIdentity {
    const placed_identity = withoutPlacement(identity);
    const environment_identity = if (std.mem.startsWith(
        u8,
        placed_identity,
        tty_permission_identity_prefix,
    ))
        placed_identity[tty_permission_identity_prefix.len..]
    else
        placed_identity;
    if (std.mem.cutPrefix(u8, environment_identity, workspace_clean_permission_identity_prefix)) |command| {
        return .{ .shell_path = null, .command = command };
    }
    if (!std.mem.startsWith(u8, environment_identity, permission_identity_prefix)) {
        return .{ .shell_path = null, .command = environment_identity };
    }
    var rest = environment_identity[permission_identity_prefix.len..];
    const profile_end = std.mem.findScalar(u8, rest, ':') orelse return .{ .shell_path = null, .command = identity };
    rest = rest[profile_end + 1 ..];
    const length_end = std.mem.findScalar(u8, rest, ':') orelse return .{ .shell_path = null, .command = identity };
    const shell_len = std.fmt.parseInt(usize, rest[0..length_end], 10) catch return .{ .shell_path = null, .command = identity };
    rest = rest[length_end + 1 ..];
    if (shell_len > rest.len or rest.len - shell_len < 2) return .{ .shell_path = null, .command = identity };
    if (!std.mem.eql(u8, rest[shell_len .. shell_len + 2], "::")) return .{ .shell_path = null, .command = identity };
    return .{ .shell_path = rest[0..shell_len], .command = rest[shell_len + 2 ..] };
}

/// Removes the opaque placement and environment prefixes only for configured permission-rule
/// matching and human-facing policy display. Session grants retain it.
pub fn commandFromPermissionIdentity(identity: []const u8) []const u8 {
    return parsePermissionIdentity(identity).command;
}

/// Returns the explicit shell path recorded in `identity`, or null when the
/// identity carries no terminal environment prefix.
pub fn shellPathFromPermissionIdentity(identity: []const u8) ?[]const u8 {
    return parsePermissionIdentity(identity).shell_path;
}

/// The environment lines `formatApprovalCommand` writes. Their bytes are the
/// approval's identity: the control hash, a subagent approval's
/// fingerprint, and a child's grant read them, so they never change. A
/// person reads them through `writeApprovalDisplay`.
const approval_legacy_line = "# shell.run profile=omitted (legacy)";
const approval_workspace_clean_line = "# shell.run profile=clean workspace=root-fixed";
const approval_clean_prefix = "# shell.run profile=clean shell=";
const approval_user_prefix = "# shell.run profile=user shell=";

/// The command an approval names, after a line that binds its environment.
/// The caller owns the result.
pub fn formatApprovalCommand(
    alloc: std.mem.Allocator,
    environment: Environment,
    command: []const u8,
) ![]u8 {
    return switch (environment) {
        .legacy => fmt_rt.allocPrint(alloc, approval_legacy_line ++ "\n{s}", .{command}),
        .workspace_clean => fmt_rt.allocPrint(alloc, approval_workspace_clean_line ++ "\n{s}", .{command}),
        .clean => |path| fmt_rt.allocPrint(alloc, approval_clean_prefix ++ "{s}\n{s}", .{ path, command }),
        .user => |path| fmt_rt.allocPrint(alloc, approval_user_prefix ++ "{s}\n{s}", .{ path, command }),
    };
}

/// The environment line an approval command starts with, as
/// `formatApprovalCommand` wrote it, and where that line ends.
const ApprovalEnvironmentLine = struct {
    environment: union(enum) {
        legacy,
        workspace_clean,
        clean: []const u8,
        user: []const u8,
    },
    line_end: usize,
};

fn approvalEnvironmentLine(approval_command: []const u8) ?ApprovalEnvironmentLine {
    const line_end = std.mem.findScalar(u8, approval_command, '\n') orelse return null;
    const line = approval_command[0..line_end];
    if (std.mem.eql(u8, line, approval_legacy_line)) return .{ .environment = .legacy, .line_end = line_end };
    if (std.mem.eql(u8, line, approval_workspace_clean_line)) return .{ .environment = .workspace_clean, .line_end = line_end };
    if (std.mem.cutPrefix(u8, line, approval_clean_prefix)) |shell| return .{ .environment = .{ .clean = shell }, .line_end = line_end };
    if (std.mem.cutPrefix(u8, line, approval_user_prefix)) |shell| return .{ .environment = .{ .user = shell }, .line_end = line_end };
    return null;
}

/// Whether `approval_command` starts with an environment line, which
/// `writeApprovalDisplay` shows in words above the command itself.
pub fn hasApprovalEnvironmentLine(approval_command: []const u8) bool {
    return approvalEnvironmentLine(approval_command) != null;
}

/// Writes `approval_command` as a person reads it: its environment line in
/// words, such as "# runs in your shell (/bin/bash)", then the command. Text
/// without such a line is written as it is.
pub fn writeApprovalDisplay(writer: *std.Io.Writer, approval_command: []const u8) std.Io.Writer.Error!void {
    const line = approvalEnvironmentLine(approval_command) orelse return writer.writeAll(approval_command);
    switch (line.environment) {
        .legacy => try writer.writeAll("# runs in the default shell"),
        .workspace_clean => try writer.writeAll("# runs in a clean shell at the workspace root"),
        .clean => |shell| try writer.print("# runs in a clean shell ({s})", .{shell}),
        .user => |shell| try writer.print("# runs in your shell ({s})", .{shell}),
    }
    try writer.writeAll(approval_command[line.line_end..]);
}

pub const Host = enum {
    native,
    workspace_clean,
};

test "a profile name is 1 to max_profile_name_len characters of a-z, 0-9, _ or -, and default names the default profile" {
    const longest: [max_profile_name_len]u8 = @splat('a');
    const too_long: [max_profile_name_len + 1]u8 = @splat('a');
    try std.testing.expect(isProfileName(&longest));
    try std.testing.expect(!isProfileName(&too_long));
    try std.testing.expect(!isProfileName(""));
    try std.testing.expect(!isProfileName("Work"));
    try std.testing.expect(isProfileName("ok_-9"));
    try std.testing.expect(isProfileName(default_profile_name));
    try std.testing.expectEqualStrings("default", default_profile_name);
}

test "command environment equality includes explicit shell identity" {
    try std.testing.expect((Environment{ .legacy = {} }).eql(.legacy));
    try std.testing.expect((Environment{ .workspace_clean = {} }).eql(.workspace_clean));
    try std.testing.expect((Environment{ .clean = "/bin/zsh" }).eql(.{ .clean = "/bin/zsh" }));
    try std.testing.expect(!(Environment{ .clean = "/bin/zsh" }).eql(.{ .clean = "/bin/bash" }));
    try std.testing.expect(!(Environment{ .clean = "/bin/zsh" }).eql(.{ .user = "/bin/zsh" }));
}

test "explicit profiles require their selected shell route" {
    try std.testing.expect(!(Environment{ .legacy = {} }).requiresShellRoute());
    try std.testing.expect((Environment{ .clean = "/bin/zsh" }).requiresShellRoute());
    try std.testing.expect((Environment{ .user = "/bin/zsh" }).requiresShellRoute());
    try std.testing.expect(!(Environment{ .workspace_clean = {} }).requiresShellRoute());
}

test "explicit permission identities bind profile and exact shell" {
    const alloc = std.testing.allocator;
    const command = "printf 'a::b'";
    const clean = try permissionCommandIdentity(alloc, .{ .clean = "/bin/zsh" }, command);
    defer alloc.free(clean);
    const user = try permissionCommandIdentity(alloc, .{ .user = "/bin/zsh" }, command);
    defer alloc.free(user);
    const other_shell = try permissionCommandIdentity(alloc, .{ .clean = "/opt/bin::zsh" }, command);
    defer alloc.free(other_shell);

    try std.testing.expect(!std.mem.eql(u8, clean, user));
    try std.testing.expect(!std.mem.eql(u8, clean, other_shell));
    try std.testing.expectEqualStrings(command, commandFromPermissionIdentity(clean));
    try std.testing.expectEqualStrings(command, commandFromPermissionIdentity(other_shell));

    const tty = try ttyPermissionCommandIdentity(
        alloc,
        .{ .clean = "/bin/zsh" },
        command,
    );
    defer alloc.free(tty);
    try std.testing.expect(isExplicitPermissionCommandIdentity(tty));
    try std.testing.expect(!std.mem.eql(u8, clean, tty));
    try std.testing.expectEqualStrings(command, commandFromPermissionIdentity(tty));

    const legacy = try permissionCommandIdentity(alloc, .legacy, command);
    defer alloc.free(legacy);
    try std.testing.expectEqualStrings(command, legacy);
    try std.testing.expectEqualStrings(command, commandFromPermissionIdentity(legacy));
}

test "placement identities keep local grants and separate sandbox grants" {
    const alloc = std.testing.allocator;
    const base = try permissionCommandIdentity(alloc, .legacy, "zig build test");
    defer alloc.free(base);
    const project: Destination = .{ .project = "prj_1" };
    const local = try placementPermissionCommandIdentity(alloc, .local, null, project, base);
    defer alloc.free(local);
    const remote = try placementPermissionCommandIdentity(alloc, .remote, null, project, base);
    defer alloc.free(remote);
    const isolated = try placementPermissionCommandIdentity(alloc, .isolated, null, project, base);
    defer alloc.free(isolated);

    try std.testing.expectEqualStrings(base, local);
    try std.testing.expect(!std.mem.eql(u8, local, remote));
    try std.testing.expect(!std.mem.eql(u8, local, isolated));
    try std.testing.expect(!std.mem.eql(u8, remote, isolated));
    try std.testing.expect(isExplicitPermissionCommandIdentity(remote));
    try std.testing.expect(isExplicitPermissionCommandIdentity(isolated));
    try std.testing.expectEqualStrings("@fx-placement:remote:prj_1:zig build test", remote);
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(remote));
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(isolated));

    const tty = try ttyPermissionCommandIdentity(alloc, .{ .clean = "/bin/zsh" }, "python3");
    defer alloc.free(tty);
    const tty_isolated = try placementPermissionCommandIdentity(alloc, .isolated, "media", project, tty);
    defer alloc.free(tty_isolated);
    try std.testing.expectEqualStrings("python3", commandFromPermissionIdentity(tty_isolated));

    const media = try placementPermissionCommandIdentity(alloc, .isolated, "media", project, base);
    defer alloc.free(media);
    const open = try placementPermissionCommandIdentity(alloc, .isolated, "open", project, base);
    defer alloc.free(open);
    const isolated_default = try placementPermissionCommandIdentity(alloc, .isolated, "default", project, base);
    defer alloc.free(isolated_default);

    try std.testing.expectEqualStrings("@fx-placement:isolated/media:prj_1:zig build test", media);
    try std.testing.expect(!std.mem.eql(u8, media, open));
    try std.testing.expectEqualStrings(isolated, isolated_default);
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(media));

    // A grant for one project never covers another project, and a grant made
    // before setup (`setup`) never covers the run after it.
    const other_project = try placementPermissionCommandIdentity(alloc, .remote, null, .{ .project = "prj_2" }, base);
    defer alloc.free(other_project);
    const before_setup = try placementPermissionCommandIdentity(alloc, .remote, null, .setup, base);
    defer alloc.free(before_setup);
    const provider = try placementPermissionCommandIdentity(alloc, .remote, null, .provider, base);
    defer alloc.free(provider);
    try std.testing.expect(!std.mem.eql(u8, remote, other_project));
    try std.testing.expect(!std.mem.eql(u8, remote, before_setup));
    try std.testing.expect(!std.mem.eql(u8, remote, provider));
    try std.testing.expectEqualStrings("@fx-placement:remote:setup:zig build test", before_setup);
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(before_setup));
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(provider));

    // A project id with a colon or a space cannot end the destination early.
    const odd = try placementPermissionCommandIdentity(alloc, .remote, null, .{ .project = "a:b c" }, base);
    defer alloc.free(odd);
    try std.testing.expectEqualStrings("@fx-placement:remote:a%3ab%20c:zig build test", odd);
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(odd));
    try std.testing.expectEqualStrings(
        "@fx-placement:isolated/Bad Name:ls",
        commandFromPermissionIdentity("@fx-placement:isolated/Bad Name:ls"),
    );

    try std.testing.expectEqualStrings(
        "@fx-placement:elsewhere:ls",
        commandFromPermissionIdentity("@fx-placement:elsewhere:ls"),
    );
}

test "an approval's command text keeps its bytes, which grants and hashes read, and its display reads in words" {
    const alloc = std.testing.allocator;
    const Case = struct { environment: Environment, canonical: []const u8, shown: []const u8 };
    for ([_]Case{
        .{ .environment = .{ .user = "/bin/bash" }, .canonical = "# shell.run profile=user shell=/bin/bash\ntouch x", .shown = "# runs in your shell (/bin/bash)\ntouch x" },
        .{ .environment = .{ .clean = "/bin/sh" }, .canonical = "# shell.run profile=clean shell=/bin/sh\ntouch x", .shown = "# runs in a clean shell (/bin/sh)\ntouch x" },
        .{ .environment = .workspace_clean, .canonical = "# shell.run profile=clean workspace=root-fixed\ntouch x", .shown = "# runs in a clean shell at the workspace root\ntouch x" },
        .{ .environment = .legacy, .canonical = "# shell.run profile=omitted (legacy)\ntouch x", .shown = "# runs in the default shell\ntouch x" },
    }) |case| {
        const canonical = try formatApprovalCommand(alloc, case.environment, "touch x");
        defer alloc.free(canonical);
        try std.testing.expectEqualStrings(case.canonical, canonical);

        var shown: std.Io.Writer.Allocating = .init(alloc);
        defer shown.deinit();
        try writeApprovalDisplay(&shown.writer, canonical);
        try std.testing.expectEqualStrings(case.shown, shown.written());
        try std.testing.expect(hasApprovalEnvironmentLine(canonical));
    }
    // A command with no environment line shows as it is.
    var plain: std.Io.Writer.Allocating = .init(alloc);
    defer plain.deinit();
    try writeApprovalDisplay(&plain.writer, "# shell.run is a comment\ntouch x");
    try std.testing.expectEqualStrings("# shell.run is a comment\ntouch x", plain.written());
    try std.testing.expect(!hasApprovalEnvironmentLine("# shell.run is a comment\ntouch x"));
    try std.testing.expect(!hasApprovalEnvironmentLine("# shell.run profile=user shell=/bin/bash"));
}

test "shellPathFromPermissionIdentity extracts explicit shell paths across prefixes" {
    const alloc = std.testing.allocator;
    try std.testing.expect(shellPathFromPermissionIdentity("echo ok") == null);
    try std.testing.expect(shellPathFromPermissionIdentity("@fx-placement:remote:prj_1:echo ok") == null);
    try std.testing.expect(shellPathFromPermissionIdentity("@fx-terminal-env:bad") == null);
    try std.testing.expect(shellPathFromPermissionIdentity("@fx-terminal-env:clean:999:/bin/bash::echo") == null);

    const env_id = try permissionCommandIdentity(alloc, .{ .clean = "/opt/bin::zsh" }, "echo ok");
    defer alloc.free(env_id);
    try std.testing.expectEqualStrings("/opt/bin::zsh", shellPathFromPermissionIdentity(env_id).?);

    const tty_id = try ttyPermissionCommandIdentity(alloc, .{ .user = "/tmp/custom/bash" }, "echo ok");
    defer alloc.free(tty_id);
    try std.testing.expectEqualStrings("/tmp/custom/bash", shellPathFromPermissionIdentity(tty_id).?);

    const placed_id = try placementPermissionCommandIdentity(alloc, .isolated, "default", .{ .project = "prj_1" }, tty_id);
    defer alloc.free(placed_id);
    try std.testing.expectEqualStrings("/tmp/custom/bash", shellPathFromPermissionIdentity(placed_id).?);
}

const perm_id_shells = [_][]const u8{ "/bin/zsh", "/bin/bash", "/opt/bin::zsh", "", "a:b" };
const perm_id_dests = [_][]const u8{ "prj_1", "a:b c", "setup", "provider", "x%20y" };
const perm_id_tails = [_][]const u8{ "", " ", "\n", "echo a\x00b", "\xff\xfe", "a::b", "echo safe" };
const perm_id_test_commands = [_][]const u8{
    "@fx-terminal-env:user:8:/bin/zsh::echo safe",
    "@fx-terminal-env:clean:9:/bin/bash::echo safe",
    "@fx-terminal-env:clean:999:/bin/bash::x",
    "@fx-shell-mode:tty:echo safe",
    "@fx-shell-mode:tty:@fx-workspace-clean:echo safe",
    "@fx-placement:remote:prj_1:echo safe",
    "@fx-placement:remote:prj_1:@fx-workspace-clean:echo safe",
    "@fx-placement:isolated/media:prj_1:echo safe",
    "@fx-workspace-clean:echo safe",
    "@FX-workspace-clean:echo safe",
    "@fx-workspace-clean:",
    "@fx-any-env:echo safe",
    "@fx-any-env:",
    "echo a::b",
    "echo safe",
    "",
    " ",
    "\n",
    "echo a\x00b",
};

fn expectShellPath(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| {
        try std.testing.expectEqualStrings(w, got.?);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
}

test "permission identity: workspace_clean wraps reserved prefixes and keeps legacy read-only" {
    const alloc = std.testing.allocator;
    for (perm_id_test_commands) |cmd| {
        errdefer std.debug.print("cmd={s}\n", .{cmd});
        const ws = try permissionCommandIdentity(alloc, .workspace_clean, cmd);
        defer alloc.free(ws);
        const want = try std.mem.concat(alloc, u8, &.{ "@fx-workspace-clean:", cmd });
        defer alloc.free(want);
        try std.testing.expect(isExplicitPermissionCommandIdentity(ws));
        try std.testing.expectEqualStrings(want, ws);
        try std.testing.expectEqualStrings(cmd, commandFromPermissionIdentity(ws));
        try expectShellPath(null, shellPathFromPermissionIdentity(ws));

        const any_env = try anyEnvironmentPermissionCommandIdentity(alloc, cmd);
        defer alloc.free(any_env);
        try std.testing.expect(!isExplicitPermissionCommandIdentity(any_env));
        try std.testing.expectEqualStrings(any_env, commandFromPermissionIdentity(any_env));
        try expectShellPath(null, shellPathFromPermissionIdentity(any_env));

        const legacy = try permissionCommandIdentity(alloc, .legacy, cmd);
        defer alloc.free(legacy);
        try std.testing.expectEqualStrings(cmd, legacy);
    }
}

fn genFuzzTuple(
    alloc: std.mem.Allocator,
    rng: std.Random,
    cmd: []const u8,
) !struct { id: []u8, key: []u8, shell: ?[]const u8 } {
    const profs = [_]?[]const u8{ null, "default", "media", "open_1" };
    const dests = [_]Destination{ .setup, .provider, .{ .project = "prj_1" }, .{ .project = "a:b c" } };
    const env_tag = rng.uintLessThan(u8, 3);
    const sh = perm_id_shells[rng.uintLessThan(usize, 3)];
    const env: Environment = switch (env_tag) {
        0 => .workspace_clean,
        1 => .{ .clean = sh },
        else => .{ .user = sh },
    };
    const tty = rng.boolean();
    const placement: Placement = @fromBackingInt(@intCast(rng.uintLessThan(u8, 3)));
    const prof = profs[rng.uintLessThan(usize, profs.len)];
    const dest = dests[rng.uintLessThan(usize, dests.len)];
    const base = if (tty)
        try ttyPermissionCommandIdentity(alloc, env, cmd)
    else
        try permissionCommandIdentity(alloc, env, cmd);
    defer alloc.free(base);
    const id = try placementPermissionCommandIdentity(alloc, placement, prof, dest, base);
    const c_prof: []const u8 = if (placement == .isolated) prof orelse default_profile_name else "";
    const c_dest: []const u8 = if (placement == .local) "" else switch (dest) {
        .setup => "setup",
        .provider => "provider",
        .project => |p| p,
    };
    const sh_part: []const u8 = if (env_tag != 0) sh else "";
    const key = try alloc.print(
        "{d}|{d}:{s}|{}|{t}|{s}|{d}:{s}|{s}",
        .{ env_tag, sh_part.len, sh_part, tty, placement, c_prof, c_dest.len, c_dest, cmd },
    );
    return .{ .id = id, .key = key, .shell = if (env_tag == 0) null else sh };
}

test "permission identity: seeded fuzz of round-trip and injectivity" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x7a31_4c01);
    const rng = prng.random();
    const fixed_pfx = [_][]const u8{ "@fx-shell-mode:tty:", "@fx-workspace-clean:", "@fx-any-env:" };
    for (0..1500) |iter| {
        errdefer std.debug.print("seed=0x7a314c01 iter={d}\n", .{iter});
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        for (0..rng.uintLessThan(u8, 3)) |_| switch (rng.uintLessThan(u8, 6)) {
            0, 1 => |k| {
                const sh = perm_id_shells[rng.uintLessThan(usize, perm_id_shells.len)];
                const s = try alloc.print(
                    "@fx-terminal-env:{s}:{d}:{s}::",
                    .{ if (k == 0) "user" else "clean", sh.len, sh },
                );
                defer alloc.free(s);
                try buf.appendSlice(alloc, s);
            },
            2 => {
                const d = perm_id_dests[rng.uintLessThan(usize, perm_id_dests.len)];
                const s = try alloc.print("@fx-placement:remote:{s}:", .{d});
                defer alloc.free(s);
                try buf.appendSlice(alloc, s);
            },
            else => |k| try buf.appendSlice(alloc, fixed_pfx[k - 3]),
        };
        try buf.appendSlice(alloc, perm_id_tails[rng.uintLessThan(usize, perm_id_tails.len)]);
        const cmd = buf.items;
        const a = try genFuzzTuple(alloc, rng, cmd);
        defer alloc.free(a.id);
        defer alloc.free(a.key);
        const cmd_b = if (rng.boolean()) cmd else perm_id_tails[rng.uintLessThan(usize, perm_id_tails.len)];
        const b = try genFuzzTuple(alloc, rng, cmd_b);
        defer alloc.free(b.id);
        defer alloc.free(b.key);
        for ([_]@TypeOf(a){ a, b }, [_][]const u8{ cmd, cmd_b }) |item, want_cmd| {
            try std.testing.expect(isExplicitPermissionCommandIdentity(item.id));
            try std.testing.expectEqualStrings(want_cmd, commandFromPermissionIdentity(item.id));
            try expectShellPath(item.shell, shellPathFromPermissionIdentity(item.id));
        }
        try std.testing.expectEqual(std.mem.eql(u8, a.key, b.key), std.mem.eql(u8, a.id, b.id));
        const any_env = try anyEnvironmentPermissionCommandIdentity(alloc, cmd);
        defer alloc.free(any_env);
        try std.testing.expect(!isExplicitPermissionCommandIdentity(any_env));
        try std.testing.expectEqualStrings(any_env, commandFromPermissionIdentity(any_env));
    }
}

const command_permission_identity_buffer_bytes = 512;

fn fuzzCommandPermissionIdentity(_: void, smith: *std.testing.Smith) !void {
    var buf: [command_permission_identity_buffer_bytes]u8 = undefined;
    const data = buf[0..@intCast(smith.slice(&buf))];
    _ = isExplicitPermissionCommandIdentity(data);
    _ = commandFromPermissionIdentity(data);
    _ = shellPathFromPermissionIdentity(data);
    const alloc = std.testing.allocator;
    const Round = struct { env: Environment, tty: bool, shell: ?[]const u8 };
    for ([_]Round{
        .{ .env = .workspace_clean, .tty = false, .shell = null },
        .{ .env = .workspace_clean, .tty = true, .shell = null },
        .{ .env = .{ .clean = "/bin/zsh" }, .tty = false, .shell = "/bin/zsh" },
        .{ .env = .{ .user = "/bin/zsh" }, .tty = true, .shell = "/bin/zsh" },
    }) |r| {
        const id = if (r.tty)
            try ttyPermissionCommandIdentity(alloc, r.env, data)
        else
            try permissionCommandIdentity(alloc, r.env, data);
        defer alloc.free(id);
        try std.testing.expectEqualStrings(data, commandFromPermissionIdentity(id));
        try expectShellPath(r.shell, shellPathFromPermissionIdentity(id));
    }
    const any_env = try anyEnvironmentPermissionCommandIdentity(alloc, data);
    defer alloc.free(any_env);
    try std.testing.expect(!isExplicitPermissionCommandIdentity(any_env));
    try std.testing.expectEqualStrings(any_env, commandFromPermissionIdentity(any_env));
    try expectShellPath(null, shellPathFromPermissionIdentity(any_env));
}

test "command_permission_identity: fuzz parse and round-trip" {
    try std.testing.fuzz({}, fuzzCommandPermissionIdentity, .{
        .corpus = &(@import("fuzz_seed").slices(perm_id_test_commands) ++
            @import("fuzz_corpus").command_permission_identity.*),
    });
}

test "every saved input of command_permission_identity fits in its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(
        @import("fuzz_corpus").command_permission_identity,
        command_permission_identity_buffer_bytes,
    );
}
