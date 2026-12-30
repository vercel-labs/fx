const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const error_words = @import("../shared/error_words.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const tool_contracts = @import("../agent/runtime/tool_contracts.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation = @import("file_mutation.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const max_file_mutation_success_bytes: usize = 8 * 1024;

const FileMutationPrepareError = @typeInfo(
    @typeInfo(@TypeOf(file_mutation.prepare)).@"fn".return_type.?,
).error_union.error_set;

const FileMutationApplyError = @typeInfo(
    @typeInfo(@TypeOf(file_mutation.apply)).@"fn".return_type.?,
).error_union.error_set;

pub const Input = struct {
    call_allocator: Allocator,
    result_allocator: Allocator,
    /// Optional owner for `CommittedFileHandoff` (preview, tracker preimage,
    /// and post-commit full view). Defaults to `result_allocator` when null so
    /// direct callers keep the result-scoped contract.
    handoff_allocator: ?Allocator = null,
    /// Must match the workspace root used when evaluating `authorization.policy_targets`.
    workspace_root: []const u8,
    call: ToolCall,
    authorization: ?file_mutation_contract.FileExecutionAuthorization,
    maybe_cancel_flag: ?*std.atomic.Value(bool) = null,
    lifecycle_id: ?types.ToolLifecycleId = null,
};

pub const Error = error{
    OutOfMemory,
    Cancelled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

pub fn execute(input: Input) Error!ToolExecutionResult {
    var authorization = input.authorization orelse return fileMutationFailure(
        input.result_allocator,
        "file mutation execution authority is invalid",
        "preflight failed",
        .denied,
    );
    if (allocatorsEqual(input.call_allocator, input.result_allocator)) {
        return fileMutationFailure(
            input.result_allocator,
            "file mutation execution requires distinct call and result owners",
            "preflight failed",
            .preflight,
        );
    }
    if (authorization.prepared == null) {
        if (authorization.policy_targets.prompt_required) {
            return fileMutationFailure(
                input.result_allocator,
                "file mutation execution requires prepared approval",
                "preflight failed",
                .denied,
            );
        }
        authorization.prepared = switch (file_mutation.prepare(
            input.call_allocator,
            input.workspace_root,
            input.call,
            authorization.input,
            authorization.policy_targets,
            authorization.edit_failure_detail,
        ) catch |err| return mapFileMutationOperationalError(err)) {
            .prepared => |prepared| prepared,
            .semantic_failure => |reason| return fileMutationFailure(
                input.result_allocator,
                reason,
                "preflight failed",
                .preflight,
            ),
        };
    }

    const prepared = authorization.prepared.?;
    if (file_mutation_contract.preparedMutationIsNoop(prepared)) {
        if (file_mutation.verifyFreshness(
            input.call,
            authorization,
        )) |rejection| {
            return fileMutationRejectionResult(
                input.result_allocator,
                authorization.policy_targets,
                input.call,
                rejection,
            );
        }
        return .{
            .status = .success,
            .model_output = try fmt_rt.allocPrint(
                input.result_allocator,
                "No changes to {s}; it already contains the requested content",
                .{prepared.display_path},
            ),
        };
    }

    const prepared_result = try prepareFileMutationSuccessResult(
        input.call_allocator,
        input.result_allocator,
        prepared,
    );
    var prepared_result_owned = true;
    defer if (prepared_result_owned) {
        input.result_allocator.free(prepared_result.model_output);
    };

    const handoff_allocator = input.handoff_allocator orelse input.result_allocator;
    var fallback_cancel_flag = std.atomic.Value(bool).init(false);
    const applied = file_mutation.apply(
        input.call_allocator,
        handoff_allocator,
        input.call,
        authorization,
        input.maybe_cancel_flag orelse &fallback_cancel_flag,
    ) catch |err| return mapFileMutationApplyError(
        input.result_allocator,
        err,
    );
    return switch (applied) {
        .committed => |committed_file_handoff| blk: {
            var handoff = committed_file_handoff;
            if (input.lifecycle_id) |lifecycle_id| {
                captureFullViewAfterCommit(
                    &handoff,
                    handoff_allocator,
                    prepared.after_content,
                    lifecycle_id,
                );
            }
            prepared_result_owned = false;
            break :blk .{
                .status = .success,
                .model_output = prepared_result.model_output,
                .tool_result_memory = prepared_result.memory,
                .tool_result_memory_prepared = true,
                .committed_file_handoff = handoff,
            };
        },
        .rejected => |rejection| fileMutationRejectionResult(
            input.result_allocator,
            authorization.policy_targets,
            input.call,
            rejection,
        ),
    };
}

fn captureFullViewAfterCommit(
    handoff: *file_mutation.CommittedFileHandoff,
    alloc: Allocator,
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
) void {
    handoff.attachFullView(alloc, after_content, lifecycle_id) catch |err| {
        debug_trace.logf(
            "tool",
            "committed file full-view capture unavailable call_id={s} err={t}",
            .{ lifecycle_id.call_id, err },
        );
    };
}

/// A committed change's result for the model, such as "edited
/// src/main.zig (120 bytes)": its verb, the file's path, and its size.
const success_result_format = "{s} {s} ({d} bytes)";

/// The path a committed change's result names (`success_result_format`):
/// the file's path in the project, or its resolved path outside it, the same
/// for every way the call named the file. Null for any other text.
pub fn changedPathOfResult(output: []const u8) ?[]const u8 {
    const verb_end = for ([_][]const u8{ "edited ", "wrote " }) |verb| {
        if (std.mem.startsWith(u8, output, verb)) break verb.len;
    } else return null;
    const size = std.mem.findLast(u8, output, " (") orelse return null;
    if (size <= verb_end or !std.mem.endsWith(u8, output, " bytes)")) return null;
    const digits = output[size + 2 .. output.len - " bytes)".len];
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return output[verb_end..size];
}

test "a committed change's result names the file it changed" {
    var buf: [128]u8 = undefined;
    for ([_][]const u8{ "edited", "wrote" }) |verb| {
        for ([_][]const u8{ "src/main.zig", "/private/tmp/notes (draft).md" }) |path| {
            const output = try std.mem.print(&buf, success_result_format, .{ verb, path, 120 });
            try std.testing.expectEqualStrings(path, changedPathOfResult(output).?);
        }
    }
    for ([_][]const u8{ "edited src/main.zig", "read src/main.zig (120 bytes)", "edited src/main.zig (many bytes)", "edited  (1 bytes)", "edited src/main.zig ( bytes)" }) |output| {
        try std.testing.expect(changedPathOfResult(output) == null);
    }
}

fn prepareFileMutationSuccessResult(
    call_alloc: Allocator,
    result_alloc: Allocator,
    prepared: file_mutation_contract.PreparedFileMutation,
) Allocator.Error!tool_result_limits.PreparedInlineResult {
    var encoded_path = try text_utils.encodeTerminalSafe(
        call_alloc,
        fileMutationDisplayTargetPath(prepared.policy_targets),
        diff_mod.max_encoded_path_bytes,
    );
    defer encoded_path.deinit(call_alloc);

    const raw_output = try call_alloc.print(
        success_result_format,
        .{
            if (prepared.kind == .write) "wrote" else "edited",
            encoded_path.bytes,
            prepared.after_content.len,
        },
    );
    defer call_alloc.free(raw_output);
    return tool_result_limits.prepareInlineResult(
        result_alloc,
        prepared.tool_name,
        raw_output,
        max_file_mutation_success_bytes,
    );
}

fn fileMutationDisplayTargetPath(
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
) []const u8 {
    if (policy_targets.anchor.scope == .external) {
        return policy_targets.canonical_target_path;
    }
    const start = @min(
        policy_targets.anchor.path_end + 1,
        policy_targets.canonical_target_path.len,
    );
    return policy_targets.canonical_target_path[start..];
}

fn fileMutationFailure(
    alloc: Allocator,
    message: []const u8,
    detail: []const u8,
    kind: tool_contracts.ToolFailureKind,
) Allocator.Error!ToolExecutionResult {
    return .{
        .status = .failure,
        .status_detail = detail,
        .failure_kind = kind,
        .model_output = try alloc.dupe(u8, message),
    };
}

fn allocatorsEqual(a: Allocator, b: Allocator) bool {
    return a.ptr == b.ptr and a.vtable == b.vtable;
}

fn mapFileMutationOperationalError(
    err: FileMutationPrepareError,
) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Cancelled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
    };
}

fn mapFileMutationApplyError(
    alloc: Allocator,
    err: FileMutationApplyError,
) Error!ToolExecutionResult {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ResultContractViolation => fileMutationFailure(
            alloc,
            "file mutation result contract is invalid",
            "preflight failed",
            .preflight,
        ),
    };
}

noinline fn fileMutationRejectionResult(
    alloc: Allocator,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    call: ToolCall,
    rejection: file_mutation.ApplyRejection,
) Allocator.Error!ToolExecutionResult {
    switch (rejection.reason) {
        .io_failure => |err| debug_trace.logf("tool", "typed file mutation apply rejected call_id={s} reason=io_failure err={t} residue_count={d}", .{ call.id, err, rejection.created_parent_residue.len }),
        else => debug_trace.logf("tool", "typed file mutation apply rejected call_id={s} reason={s} residue_count={d}", .{ call.id, @tagName(rejection.reason), rejection.created_parent_residue.len }),
    }

    const io_failure_prefix = "file mutation failed before commit: ";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&out);
    out.writer.writeAll(switch (rejection.reason) {
        .binding_mismatch => "file mutation rejected because the approved call no longer matches",
        .stale_preimage => "file mutation rejected because the file changed after preview; make a new tool call for a fresh preview",
        .cancelled => "file mutation cancelled before commit",
        .traversal_changed => "file mutation rejected because the approved path traversal changed",
        .staged_source_changed => "file mutation rejected because the staged file changed before commit",
        .io_failure => io_failure_prefix,
    }) catch return error.OutOfMemory;
    if (rejection.reason == .io_failure) out.writer.writeAll(@errorName(rejection.reason.io_failure)) catch return error.OutOfMemory;
    if (rejection.created_parent_residue.len > 0) {
        out.writer.writeAll("; approved parent cleanup residue:") catch
            return error.OutOfMemory;
        for (rejection.created_parent_residue) |residue| {
            const raw_path =
                policy_targets.canonical_target_path[0..residue.path_end];
            var encoded = try text_utils.encodeTerminalSafe(
                alloc,
                raw_path,
                diff_mod.max_encoded_label_bytes,
            );
            defer encoded.deinit(alloc);
            out.writer.print(" {s} ({s})", .{
                encoded.bytes,
                @tagName(residue.reason),
            }) catch return error.OutOfMemory;
        }
    }
    var detail_owned: ?[]u8 = null;
    errdefer if (detail_owned) |slice| mem_utils.free(alloc, slice);
    var display_output: ?[]u8 = null;
    errdefer if (display_output) |slice| mem_utils.free(alloc, slice);
    if (rejection.reason == .io_failure) {
        detail_owned = try error_words.text(alloc, rejection.reason.io_failure);
        display_output = try fmt_rt.allocPrint(alloc, "{s}{s}", .{ io_failure_prefix, detail_owned.? });
    }
    return .{
        .status = .failure,
        .status_detail = switch (rejection.reason) {
            .stale_preimage => "stale preview",
            .cancelled => "cancelled",
            .io_failure => detail_owned.?,
            else => "rejected",
        },
        .display_output = display_output,
        .failure_kind = switch (rejection.reason) {
            // The approved binding was invalidated or the commit was
            // cancelled before its effect landed.
            .binding_mismatch, .traversal_changed, .staged_source_changed, .cancelled => .denied,
            // Authorized work failed at the effect boundary; retry with a
            // fresh preview.
            .stale_preimage, .io_failure => .apply,
        },
        .model_output = try out.toOwnedSlice(),
    };
}

test "canonical file executor rejects aliased call and result owners before mutation" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{
        .id = "aliased-write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"aliased.txt\",\"content\":\"blocked\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try arena.dupe(u8, "aliased.txt"),
        .content = try arena.dupe(u8, "blocked\n"),
    } };
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        arena,
        workspace,
        mutation_input,
        .auto,
        .{},
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    const result = try execute(.{
        .call_allocator = arena,
        .result_allocator = arena,
        .workspace_root = workspace,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
        },
        .maybe_cancel_flag = &cancel_flag,
    });

    try std.testing.expectEqual(
        tool_contracts.ToolExecutionStatus.failure,
        result.status,
    );
    try std.testing.expectEqualStrings(
        "file mutation execution requires distinct call and result owners",
        result.model_output,
    );
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), "workspace/aliased.txt", .{}),
    );
}

test "file executor retains full review input after committing an interactive write" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const call: ToolCall = .{
        .id = "full-review",
        .name = "write_file",
        .arguments_json = "{\"path\":\"full.txt\",\"content\":\"full review\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try call_alloc.dupe(u8, "full.txt"),
        .content = try call_alloc.dupe(u8, "full review\n"),
    } };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = workspace,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
        },
        .lifecycle_id = .{ .turn_id = 37, .call_id = "full-review" },
    });
    const handoff = result.committed_file_handoff orelse return error.TestExpectedCommit;
    const full_view = handoff.full_view orelse return error.TestExpectedFullView;

    try std.testing.expectEqualStrings("full review\n", full_view.after_content);
    try std.testing.expectEqual(@as(u64, 37), full_view.lifecycle_id.turn_id);
    try std.testing.expectEqualStrings("full-review", full_view.lifecycle_id.call_id);

    var installed_file = try tmp.dir.openFile(io_mod.getIo(), "workspace/full.txt", .{});
    defer installed_file.close(io_mod.getIo());
    const installed = try io_mod.readFileToEnd(alloc, &installed_file, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("full review\n", installed);
}

test "post-commit full view capture failure preserves the committed file" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = testing_allocator.no_resize;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const call: ToolCall = .{
        .id = "full-review-fallback",
        .name = "write_file",
        .arguments_json = "{\"path\":\"fallback.txt\",\"content\":\"committed\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try call_alloc.dupe(u8, "fallback.txt"),
        .content = try call_alloc.dupe(u8, "committed\n"),
    } };
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{},
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    const prepared = switch (try file_mutation.prepare(
        call_alloc,
        workspace,
        call,
        mutation_input,
        policy_targets,
        .plain,
    )) {
        .prepared => |value| value,
        .semantic_failure => return error.TestExpectedPreparedMutation,
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var handoff = switch (try file_mutation.apply(
        call_alloc,
        result_alloc,
        call,
        .{
            .input = mutation_input,
            .policy_targets = policy_targets,
            .prepared = prepared,
        },
        &cancel_flag,
    )) {
        .committed => |value| value,
        .rejected => return error.TestExpectedCommit,
    };
    defer handoff.deinit(result_alloc);

    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            alloc,
            .{ .fail_index = fail_index },
        );
        captureFullViewAfterCommit(
            &handoff,
            failing.allocator(),
            prepared.after_content,
            .{ .turn_id = 38, .call_id = "full-review-fallback" },
        );
        try std.testing.expect(handoff.full_view == null);
    }

    var installed_file = try tmp.dir.openFile(io_mod.getIo(), "workspace/fallback.txt", .{});
    defer installed_file.close(io_mod.getIo());
    const installed = try io_mod.readFileToEnd(alloc, &installed_file, 1024);
    defer alloc.free(installed);
    try std.testing.expectEqualStrings("committed\n", installed);
}

test "file executor kinds semantic failures preflight and missing authority denied" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/strategy.ts",
        .data = "export interface RacePlan {\n  laps: number;\n}\n",
    });

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();

    // The requested edit was already applied, so the content match fails.
    const call: ToolCall = .{
        .id = "kinds",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"strategy.ts\",\"old_string\":\"  trajectory?: Trajectory;\\n}\",\"new_string\":\"}\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .edit = .{
        .path = try call_alloc.dupe(u8, "strategy.ts"),
        .old_string = try call_alloc.dupe(u8, "  trajectory?: Trajectory;\n}"),
        .new_string = try call_alloc.dupe(u8, "}"),
    } };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    try std.testing.expect(!policy_targets.prompt_required);

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = workspace,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
        },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expectEqual(tool_contracts.ToolFailureKind.preflight, result.failure_kind);
    try std.testing.expect(std.mem.find(u8, result.model_output, "old_string not found in file") != null);

    // The executed failure must not modify the file.
    var file = try tmp.dir.openFile(io_mod.getIo(), "workspace/strategy.ts", .{});
    defer file.close(io_mod.getIo());
    const unchanged = try io_mod.readFileToEnd(alloc, &file, 4096);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("export interface RacePlan {\n  laps: number;\n}\n", unchanged);

    // A call without execution authority is denial-class.
    const no_authority = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = workspace,
        .call = call,
        .authorization = null,
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, no_authority.status);
    try std.testing.expectEqual(tool_contracts.ToolFailureKind.denied, no_authority.failure_kind);
}

test "1998_U3: prepared no-op rejects stale file bytes changed on disk after preview" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/noop.txt",
        .data = "same\n",
    });

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();

    const call: ToolCall = .{
        .id = "1998-u3",
        .name = "write_file",
        .arguments_json = "{\"path\":\"noop.txt\",\"content\":\"same\\n\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try call_alloc.dupe(u8, "noop.txt"),
        .content = try call_alloc.dupe(u8, "same\n"),
    } };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    const prepared = switch (try file_mutation.prepare(
        call_alloc,
        workspace,
        call,
        mutation_input,
        policy_targets,
        .plain,
    )) {
        .prepared => |value| value,
        .semantic_failure => return error.TestExpectedPrepared,
    };
    try std.testing.expect(file_mutation_contract.preparedMutationIsNoop(prepared));

    // Disk changes after preview: no-op must reject rather than falsely claiming "No changes".
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/noop.txt",
        .data = "changed-on-disk\n",
    });

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = workspace,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
            .prepared = prepared,
        },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expectEqual(tool_contracts.ToolFailureKind.apply, result.failure_kind);
    try std.testing.expect(std.mem.find(u8, result.model_output, "changed after preview") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "No changes") == null);

    var file = try tmp.dir.openFile(io_mod.getIo(), "workspace/noop.txt", .{});
    defer file.close(io_mod.getIo());
    const after = try io_mod.readFileToEnd(alloc, &file, 4096);
    defer alloc.free(after);
    try std.testing.expectEqualStrings("changed-on-disk\n", after);
}

const NoopFixture = struct {
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    prepared: file_mutation_contract.PreparedFileMutation,
};

fn prepareNoopFixture(
    call_alloc: Allocator,
    workspace: []const u8,
    permission_mode: types.PermissionMode,
    call: ToolCall,
    path: []const u8,
) !NoopFixture {
    const permissions = @import("../permissions/permissions.zig");

    const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try call_alloc.dupe(u8, path),
        .content = try call_alloc.dupe(u8, "same\n"),
    } };
    const allow_rules = try call_alloc.dupe(types.PermissionRule, &.{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }});
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        permission_mode,
        .{ .rules = allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    const prepared = switch (try file_mutation.prepare(
        call_alloc,
        workspace,
        call,
        mutation_input,
        policy_targets,
        .plain,
    )) {
        .prepared => |value| value,
        .semantic_failure => return error.TestExpectedPrepared,
    };
    return .{
        .input = mutation_input,
        .policy_targets = policy_targets,
        .prepared = prepared,
    };
}

test "2090_U2: prepared no-op target replaced with FIFO returns stale without hanging" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const io_mod = @import("../shared/io.zig");
    const fifo_c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/target.txt",
        .data = "same\n",
    });

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();

    const call: ToolCall = .{
        .id = "2090-u2",
        .name = "write_file",
        .arguments_json = "{\"path\":\"target.txt\",\"content\":\"same\\n\"}",
    };
    const fixture = try prepareNoopFixture(call_alloc, workspace, .auto, call, "target.txt");
    const mutation_input = fixture.input;
    const policy_targets = fixture.policy_targets;
    const prepared = fixture.prepared;
    try std.testing.expect(file_mutation_contract.preparedMutationIsNoop(prepared));

    try tmp.dir.deleteFile(io_mod.getIo(), "workspace/target.txt");
    const target_path = try std.Io.Dir.path.join(call_alloc, &.{ workspace, "target.txt" });
    const target_z = try call_alloc.allocSentinel(u8, target_path.len, 0);
    @memcpy(target_z, target_path);
    try std.testing.expectEqual(@as(c_int, 0), fifo_c.mkfifo(target_z.ptr, 0o600));

    var done_event: std.Io.Event = .unset;
    var released_by_helper = std.atomic.Value(bool).init(false);
    const Helper = struct {
        const release_deadline_ms = 250;

        fn releaseAfterDeadline(
            event: *std.Io.Event,
            released: *std.atomic.Value(bool),
            fifo: [*:0]const u8,
        ) void {
            event.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(release_deadline_ms),
            } }) catch |err| switch (err) {
                error.Timeout => {
                    released.store(true, .seq_cst);
                    // NONBLOCK: with no reader waiting, the open fails with ENXIO instead of blocking. Nothing to release.
                    const fd = std.c.open(fifo, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, @as(c_uint, 0));
                    if (fd >= 0) _ = std.c.close(fd);
                },
                else => {},
            };
        }
    };
    const helper = try std.Thread.spawn(.{}, Helper.releaseAfterDeadline, .{
        &done_event,
        &released_by_helper,
        target_z.ptr,
    });
    defer helper.join();
    defer done_event.set(io_mod.getIo());

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = workspace,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
            .prepared = prepared,
        },
    });

    try std.testing.expect(!released_by_helper.load(.seq_cst));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "No changes") == null);
}

test "2090_U3: unchanged 0444 file no-op write after reveal-once succeeds with No changes" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const io_mod = @import("../shared/io.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "external/readonly.txt",
        .data = "same\n",
        .flags = .{ .permissions = .fromMode(0o444) },
    });
    defer {
        if (tmp.dir.openFile(io_mod.getIo(), "external/readonly.txt", .{})) |file| {
            defer file.close(io_mod.getIo());
            // A failed chmod leaves a read-only file that the temp cleanup still deletes, since its folder is writable.
            file.setPermissions(io_mod.getIo(), .fromMode(0o644)) catch {};
        } else |_| {}
    }
    const ro_path = try std.Io.Dir.path.join(alloc, &.{ external, "readonly.txt" });
    defer alloc.free(ro_path);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();

    const call: ToolCall = .{
        .id = "2090-u3",
        .name = "write_file",
        .arguments_json = try call_alloc.print("{{\"path\":\"{s}\",\"content\":\"same\\n\"}}", .{ro_path}),
    };
    const fixture = try prepareNoopFixture(call_alloc, external, .ask, call, ro_path);
    const mutation_input = fixture.input;
    const policy_targets = fixture.policy_targets;
    const prepared = fixture.prepared;
    try std.testing.expect(file_mutation_contract.preparedMutationIsNoop(prepared));

    const result = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = external,
        .call = call,
        .authorization = .{
            .input = mutation_input,
            .policy_targets = policy_targets,
            .prepared = prepared,
            .read_disclosure_required = true,
            .approval_intent = .equality_disclosure,
        },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "No changes to ") != null);
}

test "2090_U6: prepared no-op target deleted or replaced with symlink rejects as stale" {
    const io_mod = @import("../shared/io.zig");

    const alloc = std.testing.allocator;
    // Part A: deleted after preview
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        try tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = "workspace/target.txt",
            .data = "same\n",
        });

        var call_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer result_arena_state.deinit();
        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();

        const call: ToolCall = .{
            .id = "2090-u6-del",
            .name = "write_file",
            .arguments_json = "{\"path\":\"target.txt\",\"content\":\"same\\n\"}",
        };
        const fixture = try prepareNoopFixture(call_alloc, workspace, .auto, call, "target.txt");
        const mutation_input = fixture.input;
        const policy_targets = fixture.policy_targets;
        const prepared = fixture.prepared;

        try tmp.dir.deleteFile(io_mod.getIo(), "workspace/target.txt");
        const result = try execute(.{
            .call_allocator = call_alloc,
            .result_allocator = result_alloc,
            .workspace_root = workspace,
            .call = call,
            .authorization = .{
                .input = mutation_input,
                .policy_targets = policy_targets,
                .prepared = prepared,
            },
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try std.testing.expect(std.mem.find(u8, result.model_output, "No changes") == null);
    }

    // Part B: replaced with a symlink after preview
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        try tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = "workspace/target.txt",
            .data = "same\n",
        });
        try tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = "workspace/other.txt",
            .data = "same\n",
        });

        var call_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer result_arena_state.deinit();
        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();

        const call: ToolCall = .{
            .id = "2090-u6-sym",
            .name = "write_file",
            .arguments_json = "{\"path\":\"target.txt\",\"content\":\"same\\n\"}",
        };
        const fixture = try prepareNoopFixture(call_alloc, workspace, .auto, call, "target.txt");
        const mutation_input = fixture.input;
        const policy_targets = fixture.policy_targets;
        const prepared = fixture.prepared;

        try tmp.dir.deleteFile(io_mod.getIo(), "workspace/target.txt");
        try tmp.dir.symLink(io_mod.getIo(), "other.txt", "workspace/target.txt", .{});
        const result = try execute(.{
            .call_allocator = call_alloc,
            .result_allocator = result_alloc,
            .workspace_root = workspace,
            .call = call,
            .authorization = .{
                .input = mutation_input,
                .policy_targets = policy_targets,
                .prepared = prepared,
            },
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try std.testing.expect(std.mem.find(u8, result.model_output, "No changes") == null);
    }
}

test "handoff_allocator keeps committed file snapshots off result_allocator while preserving default ownership" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    const payload_size: usize = 8 * 1024;
    const before_content = try alloc.alloc(u8, payload_size);
    defer alloc.free(before_content);
    @memset(before_content, 'a');
    before_content[payload_size - 1] = '\n';
    const after_content = try alloc.alloc(u8, payload_size);
    defer alloc.free(after_content);
    @memset(after_content, 'b');
    after_content[payload_size - 1] = '\n';
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/note.txt",
        .data = before_content,
    });

    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};

    // 1. Explicit handoff_allocator routes preimage and full_view off result_allocator.
    {
        var call_arena_state = std.heap.ArenaAllocator.init(alloc);
        var call_arena_live = true;
        defer if (call_arena_live) call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer result_arena_state.deinit();
        var counted_result: testing_allocator.LiveBytes = .{ .child = result_arena_state.allocator() };

        const call_alloc = call_arena_state.allocator();
        const call: ToolCall = .{
            .id = "handoff-call-scoped",
            .name = "write_file",
            .arguments_json = "{}",
        };
        const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
            .path = try call_alloc.dupe(u8, "note.txt"),
            .content = try call_alloc.dupe(u8, after_content),
        } };
        const policy_targets = switch (try permissions.evaluateFileMutationTargets(
            call_alloc,
            workspace,
            mutation_input,
            .auto,
            .{ .rules = &allow_rules },
            &.{},
            &.{},
        )) {
            .evaluated => |value| value,
            .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
        };

        const result = try execute(.{
            .call_allocator = call_alloc,
            .result_allocator = counted_result.allocator(),
            .handoff_allocator = call_alloc,
            .workspace_root = workspace,
            .call = call,
            .authorization = .{
                .input = mutation_input,
                .policy_targets = policy_targets,
            },
            .lifecycle_id = .{ .turn_id = 41, .call_id = "handoff-call-scoped" },
        });
        const handoff = result.committed_file_handoff orelse return error.TestExpectedCommit;
        try std.testing.expectEqualStrings(before_content, handoff.tracker.previous_content.?);
        try std.testing.expectEqualStrings(after_content, handoff.full_view.?.after_content);
        try std.testing.expect(counted_result.peak < payload_size);

        call_arena_state.deinit();
        call_arena_live = false;
        try std.testing.expectEqualStrings("wrote note.txt (8192 bytes)", result.model_output);
    }

    // 2. Omitting handoff_allocator keeps handoff valid on result_allocator after call_allocator ends.
    {
        var call_arena_state = std.heap.ArenaAllocator.init(alloc);
        var call_arena_live = true;
        defer if (call_arena_live) call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer result_arena_state.deinit();

        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();
        const call: ToolCall = .{
            .id = "handoff-default-result",
            .name = "write_file",
            .arguments_json = "{}",
        };
        const mutation_input: file_mutation_contract.FileMutationInput = .{ .write = .{
            .path = try call_alloc.dupe(u8, "note.txt"),
            .content = try call_alloc.dupe(u8, before_content),
        } };
        const policy_targets = switch (try permissions.evaluateFileMutationTargets(
            call_alloc,
            workspace,
            mutation_input,
            .auto,
            .{ .rules = &allow_rules },
            &.{},
            &.{},
        )) {
            .evaluated => |value| value,
            .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
        };

        const result = try execute(.{
            .call_allocator = call_alloc,
            .result_allocator = result_alloc,
            .workspace_root = workspace,
            .call = call,
            .authorization = .{
                .input = mutation_input,
                .policy_targets = policy_targets,
            },
            .lifecycle_id = .{ .turn_id = 42, .call_id = "handoff-default-result" },
        });
        call_arena_state.deinit();
        call_arena_live = false;

        const handoff = result.committed_file_handoff orelse return error.TestExpectedCommit;
        try std.testing.expectEqualStrings(after_content, handoff.tracker.previous_content.?);
        try std.testing.expectEqualStrings(before_content, handoff.full_view.?.after_content);
        try std.testing.expectEqualStrings("wrote note.txt (8192 bytes)", result.model_output);
    }
}

test "lazy file mutation execution resolves nested relative external path against workspace root" {
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external/nested/dir");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "external/nested/dir/edit.txt",
        .data = "before\n",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    const nested = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external/nested/dir");
    defer alloc.free(nested);
    const allow_pattern = try fmt_rt.allocPrint(alloc, "{s}/**", .{external});
    defer alloc.free(allow_pattern);
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = allow_pattern,
        .action = .allow,
    }};

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const call: ToolCall = .{
        .id = "nested-rel-edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"../external/nested/dir/edit.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
    };
    const mutation_input: file_mutation_contract.FileMutationInput = .{ .edit = .{
        .path = try call_alloc.dupe(u8, "../external/nested/dir/edit.txt"),
        .old_string = try call_alloc.dupe(u8, "before"),
        .new_string = try call_alloc.dupe(u8, "after"),
    } };
    const policy_targets = switch (try permissions.evaluateFileMutationTargets(
        call_alloc,
        workspace,
        mutation_input,
        .auto,
        .{ .rules = &allow_rules },
        &.{},
        &.{},
    )) {
        .evaluated => |value| value,
        .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
    };
    try std.testing.expect(!policy_targets.prompt_required);

    const wrong_root = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = nested,
        .call = call,
        .authorization = .{ .input = mutation_input, .policy_targets = policy_targets },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, wrong_root.status);
    try std.testing.expectEqualStrings(
        "file mutation preparation failed: approved target no longer matches the call",
        wrong_root.model_output,
    );

    const ok = try execute(.{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .workspace_root = workspace,
        .call = call,
        .authorization = .{ .input = mutation_input, .policy_targets = policy_targets },
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, ok.status);
    var file = try tmp.dir.openFile(io_mod.getIo(), "external/nested/dir/edit.txt", .{});
    defer file.close(io_mod.getIo());
    const after = try io_mod.readFileToEnd(alloc, &file, 64);
    defer alloc.free(after);
    try std.testing.expectEqualStrings("after\n", after);
}

test "execute surfaces AccessDenied and plain words for read-only 0444 file and 0555 dir" {
    const expectNoControlOrAnsiBytes = struct {
        fn check(text: []const u8) !void {
            for (text) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f and byte != 0x9b);
        }
    }.check;
    const builtin = @import("builtin");
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const test_error_words = @import("../shared/error_words.zig");
    const io_mod = @import("../shared/io.zig");
    const permissions = @import("../permissions/permissions.zig");

    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};

    const TargetKind = enum { readonly_file, readonly_dir };
    const euid = std.c.geteuid();
    inline for (.{ TargetKind.readonly_file, TargetKind.readonly_dir }) |target_kind| {
        if (target_kind != .readonly_dir or euid != 0) {
            inline for (.{ "edit_file", "write_file" }) |tool_name| {
                var tmp = std.testing.tmpDir(.{ .iterate = true });
                defer tmp.cleanup();
                try tmp.dir.createDirPath(zio, "workspace");
                const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
                defer alloc.free(workspace);

                const rel_path = switch (target_kind) {
                    .readonly_file => "readonly.txt",
                    .readonly_dir => "locked/target.txt",
                };
                const sub_path = switch (target_kind) {
                    .readonly_file => "workspace/readonly.txt",
                    .readonly_dir => "workspace/locked/target.txt",
                };
                if (target_kind == .readonly_dir) {
                    try tmp.dir.createDirPath(zio, "workspace/locked");
                }
                try tmp.dir.writeFile(zio, .{ .sub_path = sub_path, .data = "before\n" });
                if (target_kind == .readonly_file) {
                    try tmp.dir.setFilePermissions(zio, sub_path, .fromMode(0o444), .{});
                } else {
                    try tmp.dir.setFilePermissions(zio, "workspace/locked", .fromMode(0o555), .{});
                }
                defer {
                    if (target_kind == .readonly_file) {
                        tmp.dir.setFilePermissions(zio, sub_path, .fromMode(0o644), .{}) catch {};
                    } else {
                        tmp.dir.setFilePermissions(zio, "workspace/locked", .fromMode(0o755), .{}) catch {};
                    }
                }

                var call_arena_state = std.heap.ArenaAllocator.init(alloc);
                defer call_arena_state.deinit();
                var result_arena_state = std.heap.ArenaAllocator.init(alloc);
                defer result_arena_state.deinit();
                const call_alloc = call_arena_state.allocator();
                const result_alloc = result_arena_state.allocator();

                const call_id = @tagName(target_kind) ++ "-" ++ tool_name;
                const call: ToolCall = .{
                    .id = call_id,
                    .name = tool_name,
                    .arguments_json = "{}",
                };
                const mutation_input: file_mutation_contract.FileMutationInput = if (comptime std.mem.eql(u8, tool_name, "edit_file"))
                    .{ .edit = .{
                        .path = try call_alloc.dupe(u8, rel_path),
                        .old_string = try call_alloc.dupe(u8, "before"),
                        .new_string = try call_alloc.dupe(u8, "after"),
                    } }
                else
                    .{ .write = .{
                        .path = try call_alloc.dupe(u8, rel_path),
                        .content = try call_alloc.dupe(u8, "after\n"),
                    } };
                const policy_targets = switch (try permissions.evaluateFileMutationTargets(
                    call_alloc,
                    workspace,
                    mutation_input,
                    .auto,
                    .{ .rules = &allow_rules },
                    &.{},
                    &.{},
                )) {
                    .evaluated => |value| value,
                    .target_resolution_failure, .policy_denied => return error.TestExpectedAllowed,
                };

                var trace = try debug_trace.TestTraceFile.start(alloc, "apply-ro.log", "tool");
                defer trace.deinit(alloc);

                const result = try execute(.{
                    .call_allocator = call_alloc,
                    .result_allocator = result_alloc,
                    .workspace_root = workspace,
                    .call = call,
                    .authorization = .{
                        .input = mutation_input,
                        .policy_targets = policy_targets,
                    },
                });

                try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
                try std.testing.expectEqual(tool_contracts.ToolFailureKind.apply, result.failure_kind);
                try std.testing.expect(std.mem.find(u8, result.model_output, "file mutation failed before commit: AccessDenied") != null);
                const display = result.display_output orelse return error.TestExpectedDisplay;
                const detail = result.status_detail orelse return error.TestExpectedDetail;
                try std.testing.expectEqualStrings("file mutation failed before commit: access was denied", display);
                try std.testing.expectEqualStrings("access was denied", detail);
                try test_error_words.expectNoErrorName(display);
                try test_error_words.expectNoErrorName(detail);
                try expectNoControlOrAnsiBytes(display);
                try expectNoControlOrAnsiBytes(detail);

                const log = try trace.finish(alloc, 64 * 1024);
                defer alloc.free(log);
                const expected_trace = try alloc.print(
                    "typed file mutation apply rejected call_id={s} reason=io_failure err=AccessDenied residue_count=0",
                    .{call_id},
                );
                defer alloc.free(expected_trace);
                try std.testing.expect(std.mem.find(u8, log, expected_trace) != null);

                var file = try tmp.dir.openFile(zio, sub_path, .{});
                defer file.close(zio);
                const disk = try io_mod.readFileToEnd(alloc, &file, 4096);
                defer alloc.free(disk);
                try std.testing.expectEqualStrings("before\n", disk);
            }
        }
    }
}

test "fileMutationRejectionResult formats io_failure with exact name, plain words, trace, and residue safety" {
    const expectNoControlOrAnsiBytes = struct {
        fn check(text: []const u8) !void {
            for (text) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f and byte != 0x9b);
        }
    }.check;
    const test_error_words = @import("../shared/error_words.zig");
    const alloc = std.testing.allocator;
    const Residue = std.meta.Elem(@FieldType(file_mutation.ApplyRejection, "created_parent_residue"));

    const secret_token = "sk-proj-" ++ "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const canonical = "/tmp/ws/\x1b[31m" ++ secret_token ++ "\x1b[0m/target.txt";
    const residue_end = "/tmp/ws/\x1b[31m".len + secret_token.len + "\x1b[0m".len;
    const policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets = .{
        .canonical_target_path = canonical,
        .anchor = .{
            .scope = .workspace,
            .path_end = 0,
            .identity = .{ .device = 0, .inode = 0, .kind = .directory },
            .relative_components = &.{},
        },
        .traversal_directories = &.{},
        .items = &.{},
        .prompt_required = false,
    };

    var trace = try debug_trace.TestTraceFile.start(alloc, "reject-format.log", "tool");
    defer trace.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Without residue: exact model_output, display_output, status_detail, and trace across representative errors.
    for ([_]anyerror{
        error.AccessDenied,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.InputOutput,
        error.Canceled,
    }) |err| {
        const call_id = try arena.print("rej-clean-{s}", .{@errorName(err)});
        const res = try fileMutationRejectionResult(
            arena,
            policy_targets,
            .{ .id = call_id, .name = "write_file", .arguments_json = "{}" },
            .{ .reason = .{ .io_failure = err }, .created_parent_residue = &.{} },
        );
        const words = try test_error_words.text(arena, err);
        const expected_model = try arena.print("file mutation failed before commit: {s}", .{@errorName(err)});
        const expected_display = try arena.print("file mutation failed before commit: {s}", .{words});
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, res.status);
        try std.testing.expectEqual(tool_contracts.ToolFailureKind.apply, res.failure_kind);
        try std.testing.expectEqualStrings(expected_model, res.model_output);
        const display = res.display_output orelse return error.TestExpectedDisplay;
        const detail = res.status_detail orelse return error.TestExpectedDetail;
        try std.testing.expectEqualStrings(expected_display, display);
        try std.testing.expectEqualStrings(words, detail);
        try test_error_words.expectNoErrorName(display);
        try test_error_words.expectNoErrorName(detail);
        try expectNoControlOrAnsiBytes(display);
        try expectNoControlOrAnsiBytes(detail);
    }

    // With residue containing ANSI escapes and a secret-like token: model keeps encoded residue,
    // display either omits residue or masks and terminal-escapes it with no raw ANSI or secret bytes.
    const residues = [_]Residue{.{ .path_end = residue_end, .reason = .not_empty }};
    const with_res = try fileMutationRejectionResult(
        arena,
        policy_targets,
        .{ .id = "rej-residue", .name = "write_file", .arguments_json = "{}" },
        .{ .reason = .{ .io_failure = error.AccessDenied }, .created_parent_residue = &residues },
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        with_res.model_output,
        "file mutation failed before commit: AccessDenied; approved parent cleanup residue:",
    ));
    try std.testing.expect(std.mem.find(u8, with_res.model_output, "(not_empty)") != null);
    const display_res = with_res.display_output orelse return error.TestExpectedDisplay;
    const detail_res = with_res.status_detail orelse return error.TestExpectedDetail;
    try std.testing.expect(std.mem.startsWith(u8, display_res, "file mutation failed before commit: access was denied"));
    try std.testing.expectEqualStrings("access was denied", detail_res);
    try std.testing.expect(std.mem.find(u8, display_res, "bbbbbbbbbbbbbbbb") == null);
    try expectNoControlOrAnsiBytes(display_res);
    try expectNoControlOrAnsiBytes(detail_res);
    try test_error_words.expectNoErrorName(display_res);
    try test_error_words.expectNoErrorName(detail_res);

    const log = try trace.finish(alloc, 128 * 1024);
    defer alloc.free(log);
    for ([_]anyerror{
        error.AccessDenied,
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.InputOutput,
        error.Canceled,
    }) |err| {
        const needle = try arena.print(
            "typed file mutation apply rejected call_id=rej-clean-{s} reason=io_failure err={s} residue_count=0",
            .{ @errorName(err), @errorName(err) },
        );
        try std.testing.expect(std.mem.find(u8, log, needle) != null);
    }
    try std.testing.expect(std.mem.find(
        u8,
        log,
        "typed file mutation apply rejected call_id=rej-residue reason=io_failure err=AccessDenied residue_count=1",
    ) != null);
}

test "seeded fuzz fileMutationRejectionResult io_failure invariants" {
    const expectNoControlOrAnsiBytes = struct {
        fn check(text: []const u8) !void {
            for (text) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f and byte != 0x9b);
        }
    }.check;
    const test_error_words = @import("../shared/error_words.zig");
    const alloc = std.testing.allocator;
    const Residue = std.meta.Elem(@FieldType(file_mutation.ApplyRejection, "created_parent_residue"));
    const ResidueReason = @FieldType(Residue, "reason");
    const residue_reasons = [_]ResidueReason{ .not_empty, .identity_changed, .remove_failed };
    const errors = [_]anyerror{
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.FileTooBig,
        error.NameTooLong,
        error.FileBusy,
        error.InputOutput,
        error.CrossDevice,
        error.BrokenPipe,
        error.Unexpected,
        error.Canceled,
    };
    const id_alphabet = "abcdefghijklmnopqrstuvwxyz0123456789-_";
    const secret_token = "sk-proj-" ++ "kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk";
    const secret_probe = "kkkkkkkkkkkkkkkk";

    var prng = std.Random.DefaultPrng.init(0x51a7_c309);
    const rng = prng.random();

    var trace = try debug_trace.TestTraceFile.start(alloc, "reject-fuzz.log", "tool");
    defer trace.deinit(alloc);

    var expected_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer expected_arena_state.deinit();
    const expected_alloc = expected_arena_state.allocator();
    var expected_needles: std.ArrayList([]const u8) = .empty;
    defer expected_needles.deinit(alloc);

    var iter: usize = 0;
    while (iter < 500) : (iter += 1) {
        var iter_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer iter_arena_state.deinit();
        const iter_alloc = iter_arena_state.allocator();

        const err = errors[rng.uintLessThan(usize, errors.len)];
        const suffix_len = rng.intRangeAtMost(usize, 1, 24);
        var suffix_buf: [24]u8 = undefined;
        for (suffix_buf[0..suffix_len]) |*ch| {
            ch.* = id_alphabet[rng.uintLessThan(usize, id_alphabet.len)];
        }
        const call_id = try iter_alloc.print("fz-{d}-{s}", .{ iter, suffix_buf[0..suffix_len] });

        const residue_count = rng.intRangeAtMost(usize, 0, 3);
        var path_buf: std.ArrayList(u8) = .empty;
        try path_buf.appendSlice(iter_alloc, "/tmp/ws");
        var residue_buf: [3]Residue = undefined;
        var has_secret = false;
        var r_idx: usize = 0;
        while (r_idx < residue_count) : (r_idx += 1) {
            try path_buf.append(iter_alloc, '/');
            switch (rng.uintLessThan(u8, 4)) {
                0 => try path_buf.appendSlice(iter_alloc, "dir_item"),
                1 => try path_buf.appendSlice(iter_alloc, "\x1b[31mansi\x1b]0;osc\x07\x1b[0m"),
                2 => {
                    try path_buf.appendSlice(iter_alloc, secret_token);
                    has_secret = true;
                },
                else => {
                    const repeats = rng.intRangeAtMost(usize, 12, 48);
                    var k: usize = 0;
                    while (k < repeats) : (k += 1) try path_buf.appendSlice(iter_alloc, "seg-");
                },
            }
            residue_buf[r_idx] = .{
                .path_end = path_buf.items.len,
                .reason = residue_reasons[rng.uintLessThan(usize, residue_reasons.len)],
            };
        }
        try path_buf.appendSlice(iter_alloc, "/leaf.txt");

        const policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets = .{
            .canonical_target_path = path_buf.items,
            .anchor = .{
                .scope = .workspace,
                .path_end = 0,
                .identity = .{ .device = 0, .inode = 0, .kind = .directory },
                .relative_components = &.{},
            },
            .traversal_directories = &.{},
            .items = &.{},
            .prompt_required = false,
        };
        const res = try fileMutationRejectionResult(
            iter_alloc,
            policy_targets,
            .{ .id = call_id, .name = "edit_file", .arguments_json = "{}" },
            .{
                .reason = .{ .io_failure = err },
                .created_parent_residue = residue_buf[0..residue_count],
            },
        );

        const expected_model_prefix = try iter_alloc.print(
            "file mutation failed before commit: {s}",
            .{@errorName(err)},
        );
        const expected_words = try test_error_words.text(iter_alloc, err);
        const expected_display_prefix = try iter_alloc.print(
            "file mutation failed before commit: {s}",
            .{expected_words},
        );

        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, res.status);
        try std.testing.expectEqual(tool_contracts.ToolFailureKind.apply, res.failure_kind);
        try std.testing.expect(std.mem.startsWith(u8, res.model_output, expected_model_prefix));
        const display = res.display_output orelse return error.TestExpectedDisplay;
        const detail = res.status_detail orelse return error.TestExpectedDetail;
        try std.testing.expectEqualStrings(expected_words, detail);
        if (residue_count == 0) {
            try std.testing.expectEqualStrings(expected_model_prefix, res.model_output);
            try std.testing.expectEqualStrings(expected_display_prefix, display);
        } else {
            try std.testing.expect(std.mem.find(u8, res.model_output, "; approved parent cleanup residue:") != null);
            try std.testing.expect(std.mem.startsWith(u8, display, expected_display_prefix));
        }
        if (has_secret) {
            try std.testing.expect(std.mem.find(u8, display, secret_probe) == null);
        }
        try expectNoControlOrAnsiBytes(display);
        try expectNoControlOrAnsiBytes(detail);
        try test_error_words.expectNoErrorName(display);
        try test_error_words.expectNoErrorName(detail);

        const needle = try expected_alloc.print(
            "typed file mutation apply rejected call_id={s} reason=io_failure err={s} residue_count={d}",
            .{ call_id, @errorName(err), residue_count },
        );
        try expected_needles.append(alloc, needle);
    }

    const log = try trace.finish(alloc, 2 * 1024 * 1024);
    defer alloc.free(log);
    for (expected_needles.items) |needle| {
        try std.testing.expect(std.mem.find(u8, log, needle) != null);
    }
}
