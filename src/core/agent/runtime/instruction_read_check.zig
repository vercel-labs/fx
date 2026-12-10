const std = @import("std");
const context_contract = @import("../../workspace/context_contract.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const types = @import("../../shared/types.zig");
const deps_mod = @import("deps.zig");

const Allocator = std.mem.Allocator;

/// The read policy a turn's context selections ask before they load an
/// `AGENTS.md` outside the workspace: the host's `instruction_read_allowed`,
/// under the permission mode of the action and the turn's grants. It must
/// outlive every selection that holds its policy.
pub const InstructionReadCheck = struct {
    deps: *const deps_mod.AgentRuntimeDeps,
    arena: Allocator,
    captured_permission_mode: types.PermissionMode,
    local_grants: *const std.ArrayList(types.PermissionGrant),

    /// Null when the host cannot check a read, so no file outside the
    /// workspace loads.
    pub fn policy(self: *InstructionReadCheck) ?context_contract.InstructionReadPolicy {
        if (self.deps.instruction_read_allowed == null) return null;
        return .{ .context = self, .allows = allows };
    }

    fn allows(context: *anyopaque, path: []const u8) bool {
        const self: *InstructionReadCheck = @ptrCast(@alignCast(context));
        const read_allowed = self.deps.instruction_read_allowed orelse return false;
        return read_allowed(self.deps.ctx, self.arena, path, self.permissionMode(), self.local_grants.items) catch |err| {
            // A check that cannot finish leaves the file out, as a denial does.
            debug_trace.logf("context", "instruction read check failed err={s}", .{@errorName(err)});
            return false;
        };
    }

    /// The live root mode when the host reports one, as an action's admission uses.
    fn permissionMode(self: *const InstructionReadCheck) types.PermissionMode {
        const snapshot = self.deps.snapshot_root_permission_mode orelse return self.captured_permission_mode;
        return snapshot(self.deps.ctx);
    }
};
