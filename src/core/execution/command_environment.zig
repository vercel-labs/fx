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

/// Where an admitted command runs: this machine, or the remote sandbox. A grant
/// binds it, so a grant for one placement never approves another.
pub const Placement = types.CommandPlacement;

const permission_identity_prefix = "@fx-terminal-env:";
const tty_permission_identity_prefix = "@fx-shell-mode:tty:";
const placement_permission_identity_prefix = "@fx-placement:";
const remote_placement_tag = "remote:";

/// Whether a captured command runs once, as a background streaming monitor, or
/// on a recurring monitor schedule (`vercel-labs/fx/92`).
pub const MonitorKind = enum {
    none,
    stream,
    scheduled,
};

pub fn isExplicitPermissionCommandIdentity(value: []const u8) bool {
    return std.mem.startsWith(u8, value, permission_identity_prefix) or
        std.mem.startsWith(u8, value, tty_permission_identity_prefix) or
        std.mem.startsWith(u8, value, placement_permission_identity_prefix);
}

/// Binds shell startup to a retained command grant. Legacy callers keep the
/// plain-command identity; terminal profile calls bind the selected shell.
pub fn permissionCommandIdentity(
    alloc: std.mem.Allocator,
    environment: Environment,
    command: []const u8,
) ![]u8 {
    return switch (environment) {
        .legacy, .workspace_clean => alloc.dupe(u8, command),
        .clean => |path| formatPermissionCommandIdentity(alloc, "clean", path, command),
        .user => |path| formatPermissionCommandIdentity(alloc, "user", path, command),
    };
}

pub fn ttyPermissionCommandIdentity(
    alloc: std.mem.Allocator,
    environment: Environment,
    command: []const u8,
) ![]u8 {
    const identity = try permissionCommandIdentity(alloc, environment, command);
    defer alloc.free(identity);
    return std.mem.concat(alloc, u8, &.{ tty_permission_identity_prefix, identity });
}

/// Which project a placed command runs in. A grant names the project, so it
/// never covers another project.
pub const Destination = union(enum) {
    project: []const u8,
};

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
/// match it. The caller owns the returned slice.
pub fn placementPermissionCommandIdentity(
    alloc: std.mem.Allocator,
    placement: Placement,
    destination: Destination,
    identity: []const u8,
) ![]u8 {
    if (comptime host_target.is_wasm) return alloc.dupe(u8, identity);
    if (placement == .local) return alloc.dupe(u8, identity);
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    switch (destination) {
        .project => |id| try writeProjectId(&text.writer, id),
    }
    return alloc.print(
        placement_permission_identity_prefix ++ remote_placement_tag ++ "{s}:{s}",
        .{ text.written(), identity },
    );
}

/// Removes the prefix that `placementPermissionCommandIdentity` writes: the
/// placement and the destination. An unknown placement name or a missing
/// destination leaves the identity unchanged.
fn withoutPlacement(identity: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, identity, placement_permission_identity_prefix)) return identity;
    const rest = identity[placement_permission_identity_prefix.len..];
    if (std.mem.startsWith(u8, rest, remote_placement_tag)) {
        return withoutDestination(rest[remote_placement_tag.len..], identity);
    }
    return identity;
}

/// Skips the destination that starts `text`, up to its `:`. `unchanged` is the
/// whole identity, returned when no destination ends in `text`.
fn withoutDestination(text: []const u8, unchanged: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, ':') orelse return unchanged;
    return text[end + 1 ..];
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

/// Removes the opaque placement and environment prefixes only for configured permission-rule
/// matching and human-facing policy display. Session grants retain it.
pub fn commandFromPermissionIdentity(identity: []const u8) []const u8 {
    const placed_identity = withoutPlacement(identity);
    const environment_identity = if (std.mem.startsWith(
        u8,
        placed_identity,
        tty_permission_identity_prefix,
    ))
        placed_identity[tty_permission_identity_prefix.len..]
    else
        placed_identity;
    if (!std.mem.startsWith(u8, environment_identity, permission_identity_prefix)) {
        return environment_identity;
    }
    var rest = environment_identity[permission_identity_prefix.len..];
    const profile_end = std.mem.findScalar(u8, rest, ':') orelse return identity;
    rest = rest[profile_end + 1 ..];
    const length_end = std.mem.findScalar(u8, rest, ':') orelse return identity;
    const shell_len = std.fmt.parseInt(usize, rest[0..length_end], 10) catch return identity;
    rest = rest[length_end + 1 ..];
    if (shell_len > rest.len or rest.len - shell_len < 2) return identity;
    if (!std.mem.eql(u8, rest[shell_len .. shell_len + 2], "::")) return identity;
    return rest[shell_len + 2 ..];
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
    const local = try placementPermissionCommandIdentity(alloc, .local, project, base);
    defer alloc.free(local);
    const remote = try placementPermissionCommandIdentity(alloc, .remote, project, base);
    defer alloc.free(remote);

    try std.testing.expectEqualStrings(base, local);
    try std.testing.expect(!std.mem.eql(u8, local, remote));
    try std.testing.expect(isExplicitPermissionCommandIdentity(remote));
    try std.testing.expectEqualStrings("@fx-placement:remote:prj_1:zig build test", remote);
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(remote));

    // A grant for one project never covers another project.
    const other_project = try placementPermissionCommandIdentity(alloc, .remote, .{ .project = "prj_2" }, base);
    defer alloc.free(other_project);
    try std.testing.expect(!std.mem.eql(u8, remote, other_project));

    // A project id with a colon or a space cannot end the destination early.
    const odd = try placementPermissionCommandIdentity(alloc, .remote, .{ .project = "a:b c" }, base);
    defer alloc.free(odd);
    try std.testing.expectEqualStrings("@fx-placement:remote:a%3ab%20c:zig build test", odd);
    try std.testing.expectEqualStrings("zig build test", commandFromPermissionIdentity(odd));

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
