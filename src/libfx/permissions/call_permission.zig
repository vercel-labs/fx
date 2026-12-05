//! The permission a tool call asks for, read from the call and the tool
//! registry alone: whether it is a command, the rule name its tool answers
//! to, its target kind, and the exact read grants a file change brings. The
//! engine and the host's admission both use it; it reads no disk.

const std = @import("std");
const build_options = @import("build_options");
const permissions = @import("permissions.zig");
const tool_args = @import("../tools/tools.zig").tool_args;
const tool_dispatch = @import("../tools/tools.zig").tool_dispatch;
const file_mutation_contract = @import("../tools/tools.zig").file_mutation_contract;
const types = @import("shared").types;

const Allocator = std.mem.Allocator;

/// The host's answer to "what does this call act on?"
/// (`Socket.permission_target_for_call`): the permission target, and whether
/// it names an existing folder, both from the one walk the host made. A grant
/// uses that same answer, so it never covers more than the target the person
/// approved.
pub const PermissionTarget = struct {
    path: []const u8,
    is_folder: bool = false,
};
const PermissionGrant = types.PermissionGrant;
const ToolCall = types.ToolCall;

pub fn permissionTargetKind(registry: tool_dispatch.Registry, name: []const u8) permissions.PermissionTargetKind {
    return if (registry.lookup(name)) |tool| tool.permission_target_kind else .none;
}

pub fn callUsesCommandAuthority(
    registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !bool {
    if (!build_options.builtin_tools) return false;
    const tool = registry.lookup(call.name) orelse return false;
    if (tool.executor_kind == .run_command) return true;
    const expected_action = tool.captured_command_action orelse return false;
    const args = try tool_args.parseToolArgsObject(arena, call.arguments_json);
    const action = tool_args.optionalStringArg(args, "action") orelse return false;
    return std.mem.eql(u8, action, expected_action);
}

pub fn permissionNameForTool(
    tool_name: []const u8,
    target_kind: permissions.PermissionTargetKind,
) []const u8 {
    if (target_kind == .command_cwd) return "run_command";
    // The monitor tool's list and stop are the shell tool's kind of action on
    // the agent's own commands, so the terminal rules cover them too.
    return if (std.mem.eql(u8, tool_name, "shell") or std.mem.eql(u8, tool_name, "monitor")) "terminal" else tool_name;
}

pub fn permissionNameForCallWithRegistry(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) ![]const u8 {
    // A toolbox open or search meets the rules of the tool it replaced.
    if (call.toolbox_lookup) |lookup| return lookup.permission;
    const command_call = try callUsesCommandAuthority(tool_registry, arena, call);
    return permissionNameForTool(call.name, if (command_call) .command_cwd else .none);
}

pub fn permissionTargetKindForCallWithRegistry(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    call: ToolCall,
) !permissions.PermissionTargetKind {
    if (call.toolbox_lookup != null) return .none;
    return if (try callUsesCommandAuthority(tool_registry, arena, call))
        .command_cwd
    else
        permissionTargetKind(tool_registry, call.name);
}

pub fn exactTargetReadGrants(
    arena: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    shell_epoch: u64,
) ![]const PermissionGrant {
    var grants: std.ArrayList(PermissionGrant) = .empty;
    for (policy_targets.items) |item| {
        if (item.kind != .target) continue;
        try grants.append(arena, .{
            .shell_epoch = shell_epoch,
            .tool_name = try arena.dupe(u8, "read"),
            .target_path = try arena.dupe(
                u8,
                policy_targets.permissionPath(item),
            ),
        });
    }
    return grants.toOwnedSlice(arena);
}
