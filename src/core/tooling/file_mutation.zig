const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const diff_mod = @import("../output/diff.zig");
const display_width = @import("../shared/display_width.zig");
const edit_range = @import("edit_range.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const io_mod = @import("../shared/io.zig");
const testing_fifo = @import("../shared/testing_fifo.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const pathing = @import("../workspace/pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const testing_permissions = if (builtin.is_test)
    @import("../permissions/permissions.zig")
else
    struct {};
const testing_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const testing_write_file = if (builtin.is_test)
    @import("../../tools/filesystem/write_file.zig")
else
    struct {};
const testing_edit_file = if (builtin.is_test)
    @import("../../tools/filesystem/edit_file.zig")
else
    struct {};

const Allocator = std.mem.Allocator;
const PreparedFileMutation = file_mutation_contract.PreparedFileMutation;
const PolicyEvaluatedFileTargets = file_mutation_contract.PolicyEvaluatedFileTargets;

const max_content_bytes: usize = 16 * 1024 * 1024;
const max_total_content_bytes: usize = 32 * 1024 * 1024;

const ParentCleanupResidueReason = enum {
    not_empty,
    identity_changed,
    remove_failed,
};

const CreatedParentResidue = struct {
    path_end: usize,
    reason: ParentCleanupResidueReason,
};

const ApplyRejectionReason = union(enum) {
    binding_mismatch,
    stale_preimage,
    cancelled,
    traversal_changed,
    staged_source_changed,
    io_failure: anyerror,
};

pub const ApplyRejection = struct {
    reason: ApplyRejectionReason,
    created_parent_residue: []const CreatedParentResidue,
};

const ChangeTrackerHandoff = struct {
    kind: file_mutation_contract.Kind,
    raw_path: []const u8,
    previous_content: ?[]const u8,
    committed_at_ms: i64,
};

const FullViewSnapshot = struct {
    after_content: []const u8,
    lifecycle_id: types.ToolLifecycleId,
};

pub const CommittedFileHandoff = struct {
    preview: diff_mod.FileChangePreview,
    tracker: ChangeTrackerHandoff,
    full_view: ?FullViewSnapshot = null,

    pub fn init(
        preview: diff_mod.FileChangePreview,
        tracker: ChangeTrackerHandoff,
    ) CommittedFileHandoff {
        return .{
            .preview = preview,
            .tracker = tracker,
        };
    }

    pub fn deinit(self: CommittedFileHandoff, alloc: Allocator) void {
        alloc.free(@constCast(self.preview.path));
        for (self.preview.lines) |line| alloc.free(@constCast(line.text));
        alloc.free(@constCast(self.preview.lines));
        alloc.free(@constCast(self.tracker.raw_path));
        if (self.tracker.previous_content) |content| {
            alloc.free(@constCast(content));
        }
        if (self.full_view) |full_view| {
            alloc.free(@constCast(full_view.after_content));
            alloc.free(@constCast(full_view.lifecycle_id.call_id));
        }
    }

    pub fn attachFullView(
        self: *CommittedFileHandoff,
        alloc: Allocator,
        after_content: []const u8,
        lifecycle_id: types.ToolLifecycleId,
    ) Allocator.Error!void {
        const owned_after_content = try alloc.dupe(u8, after_content);
        errdefer alloc.free(owned_after_content);
        const owned_call_id = try alloc.dupe(u8, lifecycle_id.call_id);
        errdefer alloc.free(owned_call_id);

        self.full_view = .{
            .after_content = owned_after_content,
            .lifecycle_id = .{
                .turn_id = lifecycle_id.turn_id,
                .step_id = lifecycle_id.step_id,
                .call_id = owned_call_id,
            },
        };
    }
};

const ApplyResult = union(enum) {
    rejected: ApplyRejection,
    committed: CommittedFileHandoff,
};

const target_mismatch_message =
    "file mutation preparation failed: approved target no longer matches the call";
const identity_changed_message =
    "file mutation preparation failed: approved filesystem identity changed";
const preview_too_large_message =
    "file mutation preparation failed: diff preview exceeds preparation limits";
// Limit messages name the limit and the way around it, so the model can
// still make the change.
const file_too_large_message = std.fmt.comptimePrint(
    "file mutation preparation failed: the file is larger than the {d} MiB limit for edit_file and write_file; make the change with a shell command instead",
    .{max_content_bytes / mib},
);
const edited_file_too_large_message = std.fmt.comptimePrint(
    "edit_file failed: the edit would make the file larger than the {d} MiB limit for edit_file; make the change with a shell command instead",
    .{max_content_bytes / mib},
);
const total_content_too_large_message = std.fmt.comptimePrint(
    "file mutation preparation failed: the old and new file together are larger than the {d} MiB limit for edit_file and write_file; make the change with a shell command instead",
    .{max_total_content_bytes / mib},
);
const mib = 1024 * 1024;

const FileMutationPrepareError = error{
    OutOfMemory,
    Canceled,
    Unexpected,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
};

const FileMutationApplyError = error{
    OutOfMemory,
    ResultContractViolation,
};

const PreimageResult = union(enum) {
    preimage: file_mutation_contract.Preimage,
    semantic_failure: []const u8,
};

const PostimageResult = union(enum) {
    content: []const u8,
    semantic_failure: []const u8,
};

const PreviewResult = union(enum) {
    preview: diff_mod.FileChangePreview,
    semantic_failure: []const u8,
};

const CommitClaim = struct {
    claimed: std.atomic.Value(bool) = .init(false),
};

var target_resolution_check_count: usize = 0;

pub fn resetTargetResolutionCheckCountForTest() void {
    if (builtin.is_test) target_resolution_check_count = 0;
}

pub fn targetResolutionCheckCountForTest() usize {
    return if (builtin.is_test) target_resolution_check_count else 0;
}

const AfterTargetStatHook = *const fn (dir: std.Io.Dir, name: []const u8) void;
var after_target_stat_hook_for_test: if (builtin.is_test) ?AfterTargetStatHook else void =
    if (builtin.is_test) null else {};

pub fn prepare(
    call_alloc: std.mem.Allocator,
    call: types.ToolCall,
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    failure_detail: file_mutation_contract.EditFailureDetail,
) FileMutationPrepareError!file_mutation_contract.PrepareResult {
    return prepareInternal(call_alloc, call, input, policy_targets, true, failure_detail);
}

/// Prepares a mutation whose decoded input and canonical target proof were
/// produced together by tool admission. Identity, proof, preimage, and diff
/// validation remain unchanged; only duplicate canonical resolution is skipped.
pub fn prepareResolvedTarget(
    call_alloc: std.mem.Allocator,
    call: types.ToolCall,
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    failure_detail: file_mutation_contract.EditFailureDetail,
) FileMutationPrepareError!file_mutation_contract.PrepareResult {
    return prepareInternal(call_alloc, call, input, policy_targets, false, failure_detail);
}

fn prepareInternal(
    call_alloc: std.mem.Allocator,
    call: types.ToolCall,
    input: file_mutation_contract.FileMutationInput,
    policy_targets: file_mutation_contract.PolicyEvaluatedFileTargets,
    verify_target_resolution: bool,
    failure_detail: file_mutation_contract.EditFailureDetail,
) FileMutationPrepareError!file_mutation_contract.PrepareResult {
    const policy = io_mod.dataless_policy.off();
    defer policy.restore();
    if (policyIdentityBindingMismatch(policy_targets)) {
        return .{ .semantic_failure = identity_changed_message };
    }
    if (!policy_targets.proofValid()) {
        return .{ .semantic_failure = target_mismatch_message };
    }
    if (verify_target_resolution and !try resolvedTargetMatches(input, policy_targets)) {
        return .{ .semantic_failure = target_mismatch_message };
    }

    const preimage_result = try verifyAndReadPreimage(call_alloc, input, policy_targets);
    const preimage = switch (preimage_result) {
        .preimage => |preimage| preimage,
        .semantic_failure => |message| return .{ .semantic_failure = message },
    };

    const postimage_result = try derivePostimage(
        call_alloc,
        input,
        policy_targets.canonical_target_path,
        preimage,
        failure_detail,
    );
    const after_content = switch (postimage_result) {
        .content => |content| content,
        .semantic_failure => |message| return .{ .semantic_failure = message },
    };
    const before_content = switch (preimage) {
        .absent => "",
        .present => |present| present.content,
    };
    const total_content_bytes = std.math.add(
        usize,
        before_content.len,
        after_content.len,
    ) catch return .{ .semantic_failure = total_content_too_large_message };
    if (total_content_bytes > max_total_content_bytes) {
        return .{ .semantic_failure = total_content_too_large_message };
    }

    // External anchors show the resolved target so a symlink redirect cannot look local.
    const approval_path = switch (policy_targets.anchor.scope) {
        .external => policy_targets.canonical_target_path,
        .workspace => input.path(),
    };
    const encoded_path = text_utils.encodeTerminalSafePathTail(
        call_alloc,
        approval_path,
        diff_mod.max_encoded_path_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathBasenameTooLong => return .{
            .semantic_failure = preview_too_large_message,
        },
    };
    const preview_result = try buildPreview(
        call_alloc,
        encoded_path,
        preimage,
        before_content,
        after_content,
    );
    const preview = switch (preview_result) {
        .preview => |preview| preview,
        .semantic_failure => |message| return .{ .semantic_failure = message },
    };
    const review = diff_mod.FileReview.init(
        call_alloc,
        before_content,
        after_content,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ArithmeticOverflow => return .{
            .semantic_failure = preview_too_large_message,
        },
    };

    var arguments_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    arguments_hasher.update(call.arguments_json);
    const commit_claim = try call_alloc.create(CommitClaim);
    commit_claim.* = .{};
    return .{ .prepared = .{
        .call_id = call.id,
        .tool_name = call.name,
        .arguments_hash = arguments_hasher.finalResult(),
        .target_path = policy_targets.canonical_target_path,
        .display_path = encoded_path.bytes,
        .policy_targets = policy_targets,
        .kind = std.meta.activeTag(input),
        .preimage = preimage,
        .after_content = after_content,
        .preview = preview,
        .review = review,
        .commit_token = commit_claim,
    } };
}

const ApplyTestControls = struct {
    ctx: ?*anyopaque = null,
    after_write_chunk: ?*const fn (?*anyopaque, usize) anyerror!void = null,
    after_stage: ?*const fn (?*anyopaque, std.Io.Dir, []const u8) anyerror!void = null,
    after_final_preimage_read: ?*const fn (?*anyopaque, std.Io.Dir, []const u8) anyerror!void = null,
    after_final_validation: ?*const fn (?*anyopaque) anyerror!void = null,
};

const CreatedParentRecord = struct {
    component_index: usize,
    path_end: usize,
    identity: file_mutation_contract.FileIdentity,
};

const PreimageValidation = union(enum) {
    valid: ?std.Io.File.Permissions,
    stale,
    io_failure: anyerror,
};

const TraversalValidation = union(enum) {
    parent: std.Io.Dir,
    changed,
    io_failure: anyerror,
};

const StagedSourceValidation = union(enum) {
    valid,
    changed,
    io_failure: anyerror,
};

const TargetEntryValidation = union(enum) {
    valid,
    changed,
    io_failure: anyerror,
};

const StagedWriteOutcome = union(enum) {
    ok,
    cancelled,
    io_failure: anyerror,
};

const ApplyResources = struct {
    policy: PolicyEvaluatedFileTargets,
    created: *[file_mutation_contract.max_file_target_components]CreatedParentRecord,
    realized: *[file_mutation_contract.max_file_target_components]file_mutation_contract.FileIdentity,
    residue_storage: []CreatedParentResidue,
    created_count: usize = 0,
    parent: ?std.Io.Dir = null,
    temp_name: ?[]const u8 = null,
    temp_identity: ?file_mutation_contract.FileIdentity = null,

    fn closeParent(self: *ApplyResources) void {
        if (self.parent) |parent| parent.close(io_mod.getIo());
        self.parent = null;
    }

    noinline fn reject(
        self: *ApplyResources,
        reason: ApplyRejectionReason,
    ) ApplyResult {
        self.cleanupTemp();
        self.closeParent();
        const residues = self.cleanupCreatedParents();
        return .{ .rejected = .{
            .reason = reason,
            .created_parent_residue = residues,
        } };
    }

    fn cleanupTemp(self: *ApplyResources) void {
        const parent = self.parent orelse return;
        const temp_name = self.temp_name orelse return;
        const expected_identity = self.temp_identity orelse return;
        const actual_identity = observedFileIdentity(parent, temp_name) orelse return;
        if (!identityEql(actual_identity, expected_identity)) return;
        parent.deleteFile(io_mod.getIo(), temp_name) catch return;
        self.temp_name = null;
        self.temp_identity = null;
    }

    fn cleanupCreatedParents(
        self: *ApplyResources,
    ) []const CreatedParentResidue {
        var residue_count: usize = 0;
        var index = self.created_count;
        while (index > 0) {
            index -= 1;
            const created = self.created[index];
            if (cleanupCreatedParent(self.policy, self.realized, created)) |residue| {
                self.residue_storage[residue_count] = residue;
                residue_count += 1;
            }
        }
        return self.residue_storage[0..residue_count];
    }
};

pub fn verifyFreshness(
    call: types.ToolCall,
    authorization: file_mutation_contract.FileExecutionAuthorization,
) ?ApplyRejection {
    const policy = io_mod.dataless_policy.off();
    defer policy.restore();
    const prepared = authorization.prepared orelse {
        return .{ .reason = .binding_mismatch, .created_parent_residue = &.{} };
    };
    if (!applyBindingValid(call, authorization.policy_targets, prepared)) {
        return .{ .reason = .binding_mismatch, .created_parent_residue = &.{} };
    }

    var parent = switch (verifyExistingTraversal(prepared.policy_targets)) {
        .parent => |dir| dir,
        .rejected => |reason| return .{ .reason = reason, .created_parent_residue = &.{} },
    };
    defer parent.close(io_mod.getIo());

    const target_name = prepared.policy_targets.component(
        prepared.policy_targets.anchor.relative_components[
            prepared.policy_targets.anchor.relative_components.len - 1
        ],
    );

    return switch (validatePreimage(
        parent,
        target_name,
        prepared,
        null,
        null,
        null,
        false,
    )) {
        .valid => null,
        .stale => .{ .reason = .stale_preimage, .created_parent_residue = &.{} },
        .io_failure => |err| .{ .reason = .{ .io_failure = err }, .created_parent_residue = &.{} },
    };
}

pub fn apply(
    call_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    call: types.ToolCall,
    authorization: file_mutation_contract.FileExecutionAuthorization,
    cancel_flag: *std.atomic.Value(bool),
) FileMutationApplyError!ApplyResult {
    return applyWithTestControls(
        call_alloc,
        result_alloc,
        call,
        authorization,
        cancel_flag,
        .{},
    );
}

fn applyWithTestControls(
    call_alloc: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    call: types.ToolCall,
    authorization: file_mutation_contract.FileExecutionAuthorization,
    cancel_flag: *std.atomic.Value(bool),
    test_controls: ApplyTestControls,
) FileMutationApplyError!ApplyResult {
    const policy = io_mod.dataless_policy.off();
    defer policy.restore();
    const prepared = authorization.prepared orelse {
        return rejectedWithoutResidue(.binding_mismatch);
    };
    if (!applyBindingValid(call, authorization.policy_targets, prepared)) {
        return rejectedWithoutResidue(.binding_mismatch);
    }
    const commit_claim = preparedCommitClaim(prepared);
    if (commit_claim.claimed.load(.seq_cst)) {
        return error.ResultContractViolation;
    }
    if (cancel_flag.load(.seq_cst)) return rejectedWithoutResidue(.cancelled);

    const residue_storage = try call_alloc.alloc(
        CreatedParentResidue,
        prepared.policy_targets.traversal_directories.len,
    );
    const previous_content = switch (prepared.preimage) {
        .absent => null,
        .present => |present| present.content,
    };
    var handoff = try dupeCommittedFileHandoff(
        result_alloc,
        prepared.preview,
        prepared.kind,
        prepared.target_path,
        previous_content,
    );
    var handoff_owned = true;
    defer if (handoff_owned) handoff.deinit(result_alloc);

    var created: [file_mutation_contract.max_file_target_components]CreatedParentRecord =
        undefined;
    var realized: [file_mutation_contract.max_file_target_components]file_mutation_contract.FileIdentity =
        undefined;
    var resources: ApplyResources = .{
        .policy = prepared.policy_targets,
        .created = &created,
        .realized = &realized,
        .residue_storage = residue_storage,
    };
    defer resources.closeParent();

    io_mod.e2eFailIfDurableMutationAttempted();
    if (realizeTraversal(&resources)) |reason| return resources.reject(reason);
    const parent = resources.parent.?;
    const target_name = prepared.policy_targets.component(
        prepared.policy_targets.anchor.relative_components[
            prepared.policy_targets.anchor.relative_components.len - 1
        ],
    );

    const initial_preimage = validatePreimage(
        parent,
        target_name,
        prepared,
        null,
        null,
        null,
        true,
    );
    const destination_permissions = switch (initial_preimage) {
        .valid => |permissions| permissions,
        .stale => return resources.reject(.stale_preimage),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    };

    var random_bytes: [16]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const suffix = std.fmt.bytesToHex(random_bytes, .lower);
    var temp_name_buffer: [".fx-stage-".len + suffix.len]u8 = undefined;
    @memcpy(temp_name_buffer[0..".fx-stage-".len], ".fx-stage-");
    @memcpy(temp_name_buffer[".fx-stage-".len..], suffix[0..]);
    const temp_name = temp_name_buffer[0..];

    var stage = parent.createFile(io_mod.getIo(), temp_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = destination_permissions orelse .default_file,
        .resolve_beneath = true,
    }) catch |err| return resources.reject(.{ .io_failure = err });
    resources.temp_name = temp_name;
    defer stage.close(io_mod.getIo());

    const initial_stage_stat = stage.stat(io_mod.getIo()) catch |err| return resources.reject(.{ .io_failure = err });
    if (initial_stage_stat.kind != .file or initial_stage_stat.nlink != 1) {
        return resources.reject(.staged_source_changed);
    }
    resources.temp_identity = pathing.fileIdentity(
        pathing.descriptorDevice(stage.handle) catch |err| return resources.reject(.{ .io_failure = err }),
        initial_stage_stat,
    );
    if (destination_permissions) |permissions| {
        stage.setPermissions(io_mod.getIo(), permissions) catch |err| return resources.reject(.{ .io_failure = err });
    }
    switch (writeStagedContent(
        &stage,
        prepared.after_content,
        cancel_flag,
        test_controls,
    )) {
        .ok => {},
        .cancelled => return resources.reject(.cancelled),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    }
    stage.sync(io_mod.getIo()) catch |err| return resources.reject(.{ .io_failure = err });
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);

    if (test_controls.after_stage) |after_stage| {
        after_stage(test_controls.ctx, parent, temp_name) catch |err| return resources.reject(.{ .io_failure = err });
    }
    if (!applyBindingValid(call, authorization.policy_targets, prepared)) {
        return resources.reject(.binding_mismatch);
    }
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);

    switch (validatePreimage(
        parent,
        target_name,
        prepared,
        destination_permissions,
        test_controls.ctx,
        test_controls.after_final_preimage_read,
        true,
    )) {
        .valid => {},
        .stale => return resources.reject(.stale_preimage),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    }
    switch (validateStagedSource(
        parent,
        temp_name,
        &stage,
        resources.temp_identity.?,
        prepared.after_content,
    )) {
        .valid => {},
        .changed => return resources.reject(.staged_source_changed),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    }
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);

    const revalidated = revalidateTraversal(&resources);
    var commit_parent = switch (revalidated) {
        .parent => |revalidated_parent| revalidated_parent,
        .changed => return resources.reject(.traversal_changed),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    };
    defer commit_parent.close(io_mod.getIo());

    switch (validateTargetEntry(
        commit_parent,
        target_name,
        prepared.policy_targets.items[0].expected_identity,
    )) {
        .valid => {},
        .changed => return resources.reject(.stale_preimage),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    }
    switch (validateStagedSourceIdentity(
        commit_parent,
        temp_name,
        &stage,
        resources.temp_identity.?,
        prepared.after_content.len,
    )) {
        .valid => {},
        .changed => return resources.reject(.staged_source_changed),
        .io_failure => |err| return resources.reject(.{ .io_failure = err }),
    }
    if (cancel_flag.load(.seq_cst)) return resources.reject(.cancelled);
    if (test_controls.after_final_validation) |after_final_validation| {
        after_final_validation(test_controls.ctx) catch |err| return resources.reject(.{ .io_failure = err });
    }
    if (commit_claim.claimed.cmpxchgStrong(
        false,
        true,
        .seq_cst,
        .seq_cst,
    ) != null) {
        resources.cleanupTemp();
        resources.closeParent();
        _ = resources.cleanupCreatedParents();
        return error.ResultContractViolation;
    }

    // The fresh descriptor binds the final entry checks and rename to the
    // revalidated parent. The platform cannot freeze its namespace after
    // these checks, so a competing move can still win the remaining window.
    commit_parent.rename(
        temp_name,
        commit_parent,
        target_name,
        io_mod.getIo(),
    ) catch |err| return resources.reject(.{ .io_failure = err });
    resources.temp_name = null;
    resources.temp_identity = null;
    resources.closeParent();

    handoff.tracker.committed_at_ms = io_mod.milliTimestamp();
    handoff_owned = false;
    return .{ .committed = handoff };
}

fn preparedCommitClaim(prepared: PreparedFileMutation) *CommitClaim {
    return @ptrCast(@alignCast(prepared.commit_token));
}

fn dupeCommittedFileHandoff(
    alloc: Allocator,
    preview: diff_mod.FileChangePreview,
    kind: file_mutation_contract.Kind,
    raw_path: []const u8,
    previous_content: ?[]const u8,
) Allocator.Error!CommittedFileHandoff {
    const owned_path = try alloc.dupe(u8, preview.path);
    errdefer alloc.free(owned_path);

    const owned_lines = try alloc.alloc(
        diff_mod.PreviewLine,
        preview.lines.len,
    );
    errdefer alloc.free(owned_lines);
    var initialized_lines: usize = 0;
    errdefer for (owned_lines[0..initialized_lines]) |line| {
        alloc.free(@constCast(line.text));
    };
    for (preview.lines, owned_lines) |source, *destination| {
        destination.* = source;
        destination.text = try alloc.dupe(u8, source.text);
        initialized_lines += 1;
    }

    const owned_raw_path = try alloc.dupe(u8, raw_path);
    errdefer alloc.free(owned_raw_path);
    const owned_previous_content = if (previous_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (owned_previous_content) |content| alloc.free(content);

    return CommittedFileHandoff.init(
        .{
            .path = owned_path,
            .lines = owned_lines,
            .additions = preview.additions,
            .deletions = preview.deletions,
            .truncated = preview.truncated,
        },
        .{
            .kind = kind,
            .raw_path = owned_raw_path,
            .previous_content = owned_previous_content,
            .committed_at_ms = 0,
        },
    );
}

fn writeStagedContent(
    stage: *std.Io.File,
    content: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    test_controls: ApplyTestControls,
) StagedWriteOutcome {
    const chunk_bytes: usize = 64 * 1024;
    var offset: usize = 0;
    while (offset < content.len) {
        if (cancel_flag.load(.seq_cst)) return .cancelled;
        const end = @min(offset + chunk_bytes, content.len);
        stage.writeStreamingAll(io_mod.getIo(), content[offset..end]) catch |err| return .{ .io_failure = err };
        offset = end;
        if (test_controls.after_write_chunk) |after_write_chunk| {
            after_write_chunk(test_controls.ctx, offset) catch |err| return .{ .io_failure = err };
        }
    }
    if (cancel_flag.load(.seq_cst)) return .cancelled;
    return .ok;
}

fn rejectedWithoutResidue(
    reason: ApplyRejectionReason,
) ApplyResult {
    return .{ .rejected = .{
        .reason = reason,
        .created_parent_residue = &.{},
    } };
}

fn validateStagedSource(
    parent: std.Io.Dir,
    temp_name: []const u8,
    stage: *std.Io.File,
    expected_identity: file_mutation_contract.FileIdentity,
    expected_content: []const u8,
) StagedSourceValidation {
    switch (validateStagedSourceIdentity(
        parent,
        temp_name,
        stage,
        expected_identity,
        expected_content.len,
    )) {
        .valid => {},
        .changed => return .changed,
        .io_failure => |err| return .{ .io_failure = err },
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var reader_buffer: [8192]u8 = undefined;
    var reader = stage.reader(io_mod.getIo(), &reader_buffer);
    reader.seekTo(0) catch |err| return .{ .io_failure = err };
    var chunk: [8192]u8 = undefined;
    while (true) {
        const bytes_read = reader.interface.readSliceShort(&chunk) catch |err| return .{ .io_failure = reader.err orelse err };
        hasher.update(chunk[0..bytes_read]);
        if (bytes_read < chunk.len) break;
    }

    var expected_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    expected_hasher.update(expected_content);
    if (!std.mem.eql(
        u8,
        &hasher.finalResult(),
        &expected_hasher.finalResult(),
    )) return .changed;
    return .valid;
}

fn validateStagedSourceIdentity(
    parent: std.Io.Dir,
    temp_name: []const u8,
    stage: *std.Io.File,
    expected_identity: file_mutation_contract.FileIdentity,
    expected_size: usize,
) StagedSourceValidation {
    const zio = io_mod.getIo();
    const stat = stage.stat(zio) catch |err| return .{ .io_failure = err };
    if (stat.kind != .file or
        stat.nlink != 1 or
        stat.size != expected_size)
    {
        return .changed;
    }
    const handle_identity = pathing.fileIdentity(
        pathing.descriptorDevice(stage.handle) catch |err| return .{ .io_failure = err },
        stat,
    );
    if (!identityEql(handle_identity, expected_identity)) return .changed;

    const named_identity = observedFileIdentity(parent, temp_name) orelse
        return .changed;
    if (!identityEql(named_identity, expected_identity)) return .changed;
    return .valid;
}

fn applyBindingValid(
    call: types.ToolCall,
    policy: PolicyEvaluatedFileTargets,
    prepared: PreparedFileMutation,
) bool {
    if (!std.mem.eql(u8, call.id, prepared.call_id)) return false;
    if (!std.mem.eql(u8, call.name, prepared.tool_name)) return false;
    const expected_kind: file_mutation_contract.Kind =
        if (std.mem.eql(u8, call.name, "write_file"))
            .write
        else if (std.mem.eql(u8, call.name, "edit_file"))
            .edit
        else
            return false;
    if (prepared.kind != expected_kind) return false;

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(call.arguments_json);
    if (!std.mem.eql(u8, &hasher.finalResult(), &prepared.arguments_hash)) {
        return false;
    }
    if (!PolicyEvaluatedFileTargets.authorizationEql(policy, prepared.policy_targets)) {
        return false;
    }
    if (!policy.proofValid()) return false;
    if (!std.mem.eql(u8, prepared.target_path, policy.canonical_target_path)) {
        return false;
    }
    if (!std.mem.eql(u8, prepared.display_path, prepared.preview.path)) return false;
    prepared.preview.validate() catch return false;
    if (prepared.after_content.len > max_content_bytes) return false;
    switch (prepared.preimage) {
        .absent => {},
        .present => |present| {
            if (present.content.len > max_content_bytes) return false;
            var content_hasher = std.crypto.hash.sha2.Sha256.init(.{});
            content_hasher.update(present.content);
            if (!std.mem.eql(
                u8,
                &content_hasher.finalResult(),
                &present.content_hash,
            )) return false;
        },
    }
    return true;
}

fn realizeTraversal(
    resources: *ApplyResources,
) ?ApplyRejectionReason {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        resources.policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| return if (pathStateChanged(err)) .traversal_changed else .{ .io_failure = err };

    const anchor_identity = pathing.directoryIdentity(current) catch |err| {
        current.close(zio);
        return .{ .io_failure = err };
    };
    if (!identityEql(anchor_identity, resources.policy.anchor.identity)) {
        current.close(zio);
        return .traversal_changed;
    }

    for (resources.policy.traversal_directories, 0..) |entry, index| {
        const component = resources.policy.component(
            resources.policy.anchor.relative_components[entry.component_index],
        );
        switch (entry.state) {
            .existing => |expected_identity| {
                const next = current.openDir(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| {
                    current.close(zio);
                    return if (pathStateChanged(err)) .traversal_changed else .{ .io_failure = err };
                };
                const actual_identity = pathing.directoryIdentity(next) catch |err| {
                    next.close(zio);
                    current.close(zio);
                    return .{ .io_failure = err };
                };
                if (!identityEql(actual_identity, expected_identity)) {
                    next.close(zio);
                    current.close(zio);
                    return .traversal_changed;
                }
                resources.realized[index] = actual_identity;
                current.close(zio);
                current = next;
            },
            .create => {
                current.createDir(zio, component, .default_dir) catch |err| {
                    current.close(zio);
                    return if (pathStateChanged(err) or err == error.PathAlreadyExists)
                        .traversal_changed
                    else
                        .{ .io_failure = err };
                };
                const next = current.openDir(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| {
                    current.deleteDir(zio, component) catch {};
                    current.close(zio);
                    return .{ .io_failure = err };
                };
                const actual_identity = pathing.directoryIdentity(next) catch |err| {
                    next.close(zio);
                    current.deleteDir(zio, component) catch {};
                    current.close(zio);
                    return .{ .io_failure = err };
                };
                resources.realized[index] = actual_identity;
                resources.created[resources.created_count] = .{
                    .component_index = entry.component_index,
                    .path_end = entry.path_end,
                    .identity = actual_identity,
                };
                resources.created_count += 1;
                current.close(zio);
                current = next;
            },
        }
    }
    resources.parent = current;
    return null;
}

fn revalidateTraversal(resources: *ApplyResources) TraversalValidation {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        resources.policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| return if (pathStateChanged(err)) .changed else .{ .io_failure = err };

    const anchor_identity = pathing.directoryIdentity(current) catch |err| {
        current.close(zio);
        return .{ .io_failure = err };
    };
    if (!identityEql(anchor_identity, resources.policy.anchor.identity)) {
        current.close(zio);
        return .changed;
    }

    for (resources.policy.traversal_directories, 0..) |entry, index| {
        const component = resources.policy.component(
            resources.policy.anchor.relative_components[entry.component_index],
        );
        const next = current.openDir(
            zio,
            component,
            .{ .follow_symlinks = false },
        ) catch |err| {
            current.close(zio);
            return if (pathStateChanged(err)) .changed else .{ .io_failure = err };
        };
        const actual_identity = pathing.directoryIdentity(next) catch |err| {
            next.close(zio);
            current.close(zio);
            return .{ .io_failure = err };
        };
        if (!identityEql(actual_identity, resources.realized[index])) {
            next.close(zio);
            current.close(zio);
            return .changed;
        }
        current.close(zio);
        current = next;
    }
    return .{ .parent = current };
}

fn verifyExistingTraversal(
    policy: PolicyEvaluatedFileTargets,
) union(enum) {
    parent: std.Io.Dir,
    rejected: ApplyRejectionReason,
} {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| return .{
        .rejected = if (pathStateChanged(err)) .traversal_changed else .{ .io_failure = err },
    };

    const anchor_identity = pathing.directoryIdentity(current) catch |err| {
        current.close(zio);
        return .{ .rejected = .{ .io_failure = err } };
    };
    if (!identityEql(anchor_identity, policy.anchor.identity)) {
        current.close(zio);
        return .{ .rejected = .traversal_changed };
    }

    for (policy.traversal_directories) |entry| {
        const component = policy.component(
            policy.anchor.relative_components[entry.component_index],
        );
        const expected_identity = switch (entry.state) {
            .existing => |identity| identity,
            .create => {
                current.close(zio);
                return .{ .rejected = .traversal_changed };
            },
        };
        const next = current.openDir(
            zio,
            component,
            .{ .follow_symlinks = false },
        ) catch |err| {
            current.close(zio);
            return .{
                .rejected = if (pathStateChanged(err)) .traversal_changed else .{ .io_failure = err },
            };
        };
        const actual_identity = pathing.directoryIdentity(next) catch |err| {
            next.close(zio);
            current.close(zio);
            return .{ .rejected = .{ .io_failure = err } };
        };
        if (!identityEql(actual_identity, expected_identity)) {
            next.close(zio);
            current.close(zio);
            return .{ .rejected = .traversal_changed };
        }
        current.close(zio);
        current = next;
    }
    return .{ .parent = current };
}

noinline fn validatePreimage(
    parent: std.Io.Dir,
    target_name: []const u8,
    prepared: PreparedFileMutation,
    expected_permissions: ?std.Io.File.Permissions,
    test_control_ctx: ?*anyopaque,
    after_present_read: ?*const fn (?*anyopaque, std.Io.Dir, []const u8) anyerror!void,
    require_writable: bool,
) PreimageValidation {
    const zio = io_mod.getIo();
    return switch (prepared.preimage) {
        .absent => blk: {
            _ = parent.statFile(
                zio,
                target_name,
                .{ .follow_symlinks = false },
            ) catch |err| switch (err) {
                error.FileNotFound => break :blk .{ .valid = null },
                else => break :blk if (pathStateChanged(err)) .stale else .{ .io_failure = err },
            };
            break :blk .stale;
        },
        .present => |expected| blk: {
            const path_stat = parent.statFile(
                zio,
                target_name,
                .{ .follow_symlinks = false },
            ) catch |err| break :blk if (pathStateChanged(err)) .stale else .{ .io_failure = err };
            if (path_stat.kind != .file) break :blk .stale;

            var file = io_mod.openExistingReadOnlyRegularFile(
                parent,
                target_name,
                .no_follow,
            ) catch |err| break :blk if (err == error.DurablePathUnsafe or pathStateChanged(err))
                .stale
            else
                .{ .io_failure = err };
            defer file.close(zio);

            const stat = file.stat(zio) catch |err| break :blk .{ .io_failure = err };
            if (stat.kind != .file or stat.size != expected.content.len) {
                break :blk .stale;
            }
            const actual_identity = pathing.fileIdentity(
                pathing.descriptorDevice(file.handle) catch |err| break :blk .{ .io_failure = err },
                stat,
            );
            const expected_identity = prepared.policy_targets.items[0].expected_identity orelse
                break :blk .stale;
            if (!identityEql(actual_identity, expected_identity)) break :blk .stale;
            if (require_writable and stat.permissions.toMode() & 0o222 == 0) break :blk .{ .io_failure = error.AccessDenied };
            if (expected_permissions) |permissions| {
                if (stat.permissions.toMode() != permissions.toMode()) break :blk .stale;
            }

            var hasher = std.crypto.hash.sha2.Sha256.init(.{});
            var read_buffer: [8192]u8 = undefined;
            var reader = file.reader(zio, &read_buffer);
            var chunk: [8192]u8 = undefined;
            while (true) {
                const bytes_read = reader.interface.readSliceShort(&chunk) catch |err| break :blk .{ .io_failure = reader.err orelse err };
                hasher.update(chunk[0..bytes_read]);
                if (bytes_read < chunk.len) break;
            }
            if (!std.mem.eql(u8, &hasher.finalResult(), &expected.content_hash)) {
                break :blk .stale;
            }
            if (after_present_read) |after_read| {
                after_read(test_control_ctx, parent, target_name) catch |err| break :blk .{ .io_failure = err };
            }
            switch (validateTargetEntry(parent, target_name, actual_identity)) {
                .valid => {},
                .changed => break :blk .stale,
                .io_failure => |err| break :blk .{ .io_failure = err },
            }
            break :blk .{ .valid = stat.permissions };
        },
    };
}

fn validateTargetEntry(
    parent: std.Io.Dir,
    name: []const u8,
    expected_identity: ?file_mutation_contract.FileIdentity,
) TargetEntryValidation {
    const zio = io_mod.getIo();
    if (expected_identity == null) {
        _ = parent.statFile(
            zio,
            name,
            .{ .follow_symlinks = false },
        ) catch |err| return switch (err) {
            error.FileNotFound => .valid,
            else => if (pathStateChanged(err)) .changed else .{ .io_failure = err },
        };
        return .changed;
    }

    // The helper never waits on a FIFO, and it reports a directory or other non-regular file as
    // DurablePathUnsafe, which is a change here, as before.
    var file = io_mod.openExistingReadOnlyRegularFile(parent, name, .no_follow) catch |err| return switch (err) {
        error.DurablePathUnsafe => .changed,
        else => if (pathStateChanged(err)) .changed else .{ .io_failure = err },
    };
    defer file.close(zio);
    const stat = file.stat(zio) catch |err| return .{ .io_failure = err };
    if (stat.kind != .file) return .changed;
    const actual_identity = pathing.fileIdentity(
        pathing.descriptorDevice(file.handle) catch |err| return .{ .io_failure = err },
        stat,
    );
    return if (identityEql(actual_identity, expected_identity.?))
        .valid
    else
        .changed;
}

fn observedFileIdentity(
    parent: std.Io.Dir,
    name: []const u8,
) ?file_mutation_contract.FileIdentity {
    var file = io_mod.openExistingReadOnlyRegularFile(parent, name, .no_follow) catch return null;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return null;
    if (stat.kind != .file or stat.nlink != 1) return null;
    return pathing.fileIdentity(
        pathing.descriptorDevice(file.handle) catch return null,
        stat,
    );
}

fn cleanupCreatedParent(
    policy: PolicyEvaluatedFileTargets,
    realized: *const [file_mutation_contract.max_file_target_components]file_mutation_contract.FileIdentity,
    created: CreatedParentRecord,
) ?CreatedParentResidue {
    const zio = io_mod.getIo();
    var current = std.Io.Dir.openDirAbsolute(
        zio,
        policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch return createdParentResidue(created, .identity_changed);

    const anchor_identity = pathing.directoryIdentity(current) catch {
        current.close(zio);
        return createdParentResidue(created, .identity_changed);
    };
    if (!identityEql(anchor_identity, policy.anchor.identity)) {
        current.close(zio);
        return createdParentResidue(created, .identity_changed);
    }

    for (policy.traversal_directories[0..created.component_index], 0..) |entry, index| {
        const component = policy.component(
            policy.anchor.relative_components[entry.component_index],
        );
        const next = current.openDir(
            zio,
            component,
            .{ .follow_symlinks = false },
        ) catch {
            current.close(zio);
            return createdParentResidue(created, .identity_changed);
        };
        const actual_identity = pathing.directoryIdentity(next) catch {
            next.close(zio);
            current.close(zio);
            return createdParentResidue(created, .identity_changed);
        };
        if (!identityEql(actual_identity, realized[index])) {
            next.close(zio);
            current.close(zio);
            return createdParentResidue(created, .identity_changed);
        }
        current.close(zio);
        current = next;
    }
    defer current.close(zio);

    const component = policy.component(
        policy.anchor.relative_components[created.component_index],
    );
    const child = current.openDir(
        zio,
        component,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return createdParentResidue(created, .identity_changed),
    };
    const observed = pathing.directoryIdentity(child) catch {
        child.close(zio);
        return createdParentResidue(created, .identity_changed);
    };
    child.close(zio);
    if (!identityEql(observed, created.identity)) {
        return createdParentResidue(created, .identity_changed);
    }

    current.deleteDir(zio, component) catch |err| return createdParentResidue(
        created,
        if (err == error.DirNotEmpty) .not_empty else .remove_failed,
    );
    return null;
}

fn createdParentResidue(
    created: CreatedParentRecord,
    reason: ParentCleanupResidueReason,
) CreatedParentResidue {
    return .{
        .path_end = created.path_end,
        .reason = reason,
    };
}

fn pathStateChanged(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.SymLinkLoop,
        error.PathAlreadyExists,
        error.IsDir,
        => true,
        else => false,
    };
}

fn policyIdentityBindingMismatch(policy: PolicyEvaluatedFileTargets) bool {
    if (policy.items.len < 2) return false;
    const parent_item = policy.items[1];
    if (parent_item.kind != .parent) return false;

    if (policy.traversal_directories.len == 0) {
        if (parent_item.disposition != .existing_parent or
            parent_item.path_end != policy.anchor.path_end)
        {
            return false;
        }
        return !optionalIdentityEql(
            parent_item.expected_identity,
            policy.anchor.identity,
        );
    }

    const parent = policy.traversal_directories[
        policy.traversal_directories.len - 1
    ];
    return switch (parent.state) {
        .existing => |identity| parent_item.disposition == .existing_parent and
            parent_item.path_end == parent.path_end and
            !optionalIdentityEql(parent_item.expected_identity, identity),
        .create => parent_item.disposition == .create_parent and
            parent_item.path_end == parent.path_end and
            parent_item.expected_identity != null,
    };
}

fn checkedCharge(base: usize, count: usize, item_size: usize) ?usize {
    const bytes = std.math.mul(usize, count, item_size) catch return null;
    return std.math.add(usize, base, bytes) catch null;
}

fn resolvedTargetMatches(
    input: file_mutation_contract.FileMutationInput,
    policy: PolicyEvaluatedFileTargets,
) FileMutationPrepareError!bool {
    if (builtin.is_test) target_resolution_check_count += 1;
    var primary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var secondary_path_scratch: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var component_scratch: [file_mutation_contract.max_file_target_components]pathing.BoundedFileTargetComponent =
        undefined;
    const resolved = pathing.resolveFileMutationTargetBounded(
        policy.anchorPath(),
        input.path(),
        switch (input) {
            .write => .create,
            .edit => .existing,
        },
        &primary_path_scratch,
        &secondary_path_scratch,
        &component_scratch,
    ) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return false;
    };

    if (!std.mem.eql(
        u8,
        resolved.canonical_target_path,
        policy.canonical_target_path,
    )) return false;
    if (resolved.anchor_path_end != policy.anchor.path_end) return false;
    if (resolved.relative_components.len != policy.anchor.relative_components.len) {
        return false;
    }
    for (resolved.relative_components, policy.anchor.relative_components) |actual, expected| {
        if (actual.start != expected.start or actual.end != expected.end) return false;
    }
    return true;
}

fn verifyAndReadPreimage(
    alloc: Allocator,
    input: file_mutation_contract.FileMutationInput,
    policy: PolicyEvaluatedFileTargets,
) FileMutationPrepareError!PreimageResult {
    const zio = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(
        zio,
        policy.anchorPath(),
        .{ .follow_symlinks = false },
    ) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    defer current_dir.close(zio);

    const anchor_identity = pathing.directoryIdentity(current_dir) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    if (!identityEql(anchor_identity, policy.anchor.identity)) {
        return .{ .semantic_failure = identity_changed_message };
    }

    var missing_parent_seen = false;
    for (policy.traversal_directories) |entry| {
        const component = policy.component(
            policy.anchor.relative_components[entry.component_index],
        );
        switch (entry.state) {
            .existing => |expected_identity| {
                if (missing_parent_seen) {
                    return .{ .semantic_failure = identity_changed_message };
                }
                const next_dir = current_dir.openDir(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| {
                    if (operationalError(err)) |operational| return operational;
                    return .{ .semantic_failure = identity_changed_message };
                };
                const actual_identity = pathing.directoryIdentity(next_dir) catch |err| {
                    next_dir.close(zio);
                    if (operationalError(err)) |operational| return operational;
                    return .{ .semantic_failure = identity_changed_message };
                };
                if (!identityEql(actual_identity, expected_identity)) {
                    next_dir.close(zio);
                    return .{ .semantic_failure = identity_changed_message };
                }
                current_dir.close(zio);
                current_dir = next_dir;
            },
            .create => {
                if (missing_parent_seen) continue;
                _ = current_dir.statFile(
                    zio,
                    component,
                    .{ .follow_symlinks = false },
                ) catch |err| switch (err) {
                    error.FileNotFound => {
                        missing_parent_seen = true;
                        continue;
                    },
                    else => {
                        if (operationalError(err)) |operational| return operational;
                        return .{ .semantic_failure = identity_changed_message };
                    },
                };
                return .{ .semantic_failure = identity_changed_message };
            },
        }
    }

    const target_span = policy.anchor.relative_components[
        policy.anchor.relative_components.len - 1
    ];
    const target_name = policy.component(target_span);
    const expected_target_identity = policy.items[0].expected_identity;
    if (missing_parent_seen) {
        if (expected_target_identity != null or input != .write) {
            return .{ .semantic_failure = identity_changed_message };
        }
        return .{ .preimage = .absent };
    }

    const path_stat = current_dir.statFile(
        zio,
        target_name,
        .{ .follow_symlinks = false },
    ) catch |err| switch (err) {
        error.FileNotFound => {
            if (expected_target_identity != null or input != .write) {
                return .{ .semantic_failure = identity_changed_message };
            }
            return .{ .preimage = .absent };
        },
        else => {
            if (operationalError(err)) |operational| return operational;
            return .{ .semantic_failure = identity_changed_message };
        },
    };
    if (builtin.is_test) {
        if (after_target_stat_hook_for_test) |hook| hook(current_dir, target_name);
    }
    const expected_identity = expected_target_identity orelse {
        return .{ .semantic_failure = identity_changed_message };
    };
    if (path_stat.kind != .file or expected_identity.kind != .file) {
        return .{ .semantic_failure = "file mutation preparation failed: target is not a regular file" };
    }

    var file = io_mod.openExistingReadOnlyRegularFile(
        current_dir,
        target_name,
        .no_follow,
    ) catch |err| {
        if (err == error.DurablePathUnsafe) {
            return .{ .semantic_failure = identity_changed_message };
        }
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    defer file.close(zio);

    const file_stat = file.stat(zio) catch |err| {
        if (operationalError(err)) |operational| return operational;
        return .{ .semantic_failure = identity_changed_message };
    };
    const actual_identity: file_mutation_contract.FileIdentity = .{
        .device = try pathing.descriptorDevice(file.handle),
        .inode = @intCast(file_stat.inode),
        .kind = file_stat.kind,
    };
    if (!identityEql(actual_identity, expected_identity)) {
        return .{ .semantic_failure = identity_changed_message };
    }

    var reader_err: ?anyerror = null;
    const content = io_mod.readFileToEndWithReaderErr(
        alloc,
        &file,
        max_content_bytes + 1,
        &reader_err,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .semantic_failure = file_too_large_message },
        error.ReadFailed => {
            const root = reader_err orelse return error.Unexpected;
            if (operationalError(root)) |operational| return operational;
            return .{ .semantic_failure = "file mutation preparation failed: unable to read the approved preimage" };
        },
    };

    var content_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    content_hasher.update(content);
    return .{ .preimage = .{ .present = .{
        .content = content,
        .content_hash = content_hasher.finalResult(),
    } } };
}

fn derivePostimage(
    alloc: Allocator,
    input: file_mutation_contract.FileMutationInput,
    canonical_target_path: []const u8,
    preimage: file_mutation_contract.Preimage,
    failure_detail: file_mutation_contract.EditFailureDetail,
) error{OutOfMemory}!PostimageResult {
    return switch (input) {
        .write => |write| .{
            .content = try alloc.dupe(u8, write.content),
        },
        .edit => |edit| deriveEditPostimage(alloc, edit, canonical_target_path, preimage, failure_detail),
    };
}

fn deriveEditPostimage(
    alloc: Allocator,
    edit: file_mutation_contract.EditInput,
    canonical_target_path: []const u8,
    preimage: file_mutation_contract.Preimage,
    failure_detail: file_mutation_contract.EditFailureDetail,
) error{OutOfMemory}!PostimageResult {
    const present = switch (preimage) {
        .absent => return .{ .semantic_failure = identity_changed_message },
        .present => |value| value,
    };
    const before = present.content;
    // A range proves freshness, not intent. It may narrow an exact edit, never select its text.
    const guard = if (edit.edit_range) |raw| blk: {
        const token = edit_range.parse(raw) orelse return .{ .semantic_failure = edit_range.malformed_message };
        if (!edit_range.verify(token, canonical_target_path, present.content_hash)) {
            return .{ .semantic_failure = edit_range_mismatch_message };
        }
        break :blk edit_range.locateLineSpan(before, token.start_line, token.line_count) orelse
            return .{ .semantic_failure = edit_range_bounds_message };
    } else null;
    if (std.mem.eql(u8, edit.old_string, edit.new_string)) {
        return .{ .semantic_failure = edit_failed_label ++ identical_words };
    }
    var old_string: []const u8 = edit.old_string;
    var new_string: []const u8 = edit.new_string;
    var occurrence_count = countOccurrences(before, old_string);
    // Tool output shows a file's carried tags starting `&lt;` (D93), so an
    // edit copied from it that matches only as the file has them
    // means the file's `<`, in the old and the new text alike.
    var shown_old: ?[]u8 = null;
    defer if (shown_old) |text| alloc.free(text);
    var shown_new: ?[]u8 = null;
    defer if (shown_new) |text| alloc.free(text);
    if (occurrence_count == 0) {
        shown_old = try model_context_encoding.unescapeCarried(alloc, old_string);
        if (shown_old) |shown| {
            const shown_count = countOccurrences(before, shown);
            if (shown_count > 0) {
                shown_new = try model_context_encoding.unescapeCarried(alloc, new_string);
                old_string = shown;
                new_string = shown_new orelse new_string;
                occurrence_count = shown_count;
            }
        }
    }
    if (occurrence_count != 1) {
        return .{ .semantic_failure = try matchFailureMessage(alloc, failure_detail, before, old_string, occurrence_count) };
    }

    const match_start = std.mem.find(
        u8,
        before,
        old_string,
    ).?;
    const prefix_len = match_start;
    const suffix_start = match_start + old_string.len;
    if (guard) |span| {
        // countOccurrences skips overlapping matches, such as both copies of "aba" in "ababa".
        const overlap_end = @min(before.len, suffix_start + old_string.len - 1);
        if (std.mem.find(u8, before[match_start + 1 .. overlap_end], old_string) != null) {
            return .{ .semantic_failure = edit_failed_label ++ "old_string is not unique, provide more context" };
        }
        if (match_start < span.start_byte or suffix_start > span.end_byte) {
            return .{ .semantic_failure = edit_failed_label ++ "old_string is outside edit_range. Re-read the intended location and include unique surrounding text." };
        }
    }
    var after_len = std.math.add(
        usize,
        prefix_len,
        new_string.len,
    ) catch return .{ .semantic_failure = edited_file_too_large_message };
    after_len = std.math.add(
        usize,
        after_len,
        before.len - suffix_start,
    ) catch return .{ .semantic_failure = edited_file_too_large_message };
    if (after_len > max_content_bytes) {
        return .{ .semantic_failure = edited_file_too_large_message };
    }

    const after = try alloc.alloc(u8, after_len);
    @memcpy(after[0..prefix_len], before[0..prefix_len]);
    const replacement_end = prefix_len + new_string.len;
    @memcpy(after[prefix_len..replacement_end], new_string);
    @memcpy(after[replacement_end..], before[suffix_start..]);
    return .{ .content = after };
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    var count: usize = 0;
    var index: usize = 0;
    while (std.mem.find(u8, haystack[index..], needle)) |relative| {
        count += 1;
        index += relative + needle.len;
    }
    return count;
}

const edit_failed_label = "edit_file failed: ";
const not_found_words = "old_string not found";
const not_unique_words = "old_string is not unique (found ";
const identical_words = "old_string and new_string are identical";
const edit_range_mismatch_words = "edit_range does not match";
const edit_range_bounds_words = "edit_range is out of bounds";
const not_found_message = edit_failed_label ++ not_found_words ++ " in file. Re-read the file to see its current contents; if the change is already applied, do not retry this edit.";
const edit_range_mismatch_message = edit_failed_label ++ edit_range_mismatch_words ++ " the current file version or path. Re-read the file with for_edit=true and retry with the new edit_range.";
const edit_range_bounds_message = edit_failed_label ++ edit_range_bounds_words ++ " for the current file. Re-read the file with for_edit=true and retry with the new edit_range.";

/// A failed edit in the few words a person reads, such as "text not found"
/// for "edit_file failed: old_string not found in file; ...": the messages
/// here are for the model, which knows what its `old_string` is. `failure`
/// may lack its label, as a status names it. Null for a failure with no
/// short words. The words are static or allocated in `alloc`.
pub fn plainEditFailure(alloc: Allocator, failure: []const u8) error{OutOfMemory}!?[]const u8 {
    const words = withoutFailureLabel(failure);
    if (std.mem.startsWith(u8, words, not_found_words)) return "text not found";
    if (std.mem.startsWith(u8, words, identical_words)) return "no change";
    if (std.mem.startsWith(u8, words, edit_range.malformed_words)) return "invalid line range";
    if (std.mem.startsWith(u8, words, edit_range_mismatch_words)) return "stale line range";
    if (std.mem.startsWith(u8, words, edit_range_bounds_words)) return "line range out of bounds";
    if (std.mem.startsWith(u8, words, not_unique_words)) {
        const count = words[not_unique_words.len..];
        const digits = for (count, 0..) |byte, index| {
            if (!std.ascii.isDigit(byte)) break index;
        } else count.len;
        if (digits == 0) return null;
        return try fmt_rt.allocPrint(alloc, "text found {s} times", .{count[0..digits]});
    }
    // By the limit's clause alone, since a row cuts a long failure inside
    // the advice after it.
    for ([_][]const u8{ file_too_large_message, edited_file_too_large_message, total_content_too_large_message }) |message| {
        if (std.mem.startsWith(u8, words, limitClause(withoutFailureLabel(message)))) return "file too large";
    }
    return null;
}

/// A limit message's first clause, which names the limit: the words before
/// its advice after "; ".
fn limitClause(message: []const u8) []const u8 {
    return message[0 .. std.mem.find(u8, message, "; ") orelse message.len];
}

fn withoutFailureLabel(failure: []const u8) []const u8 {
    for ([_][]const u8{ edit_failed_label, "file mutation preparation failed: " }) |label| {
        if (std.mem.startsWith(u8, failure, label)) return failure[label.len..];
    }
    return failure;
}

test "a failed edit reads in a few plain words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const cases = [_]struct { failure: []const u8, words: ?[]const u8 }{
        .{ .failure = not_found_message, .words = "text not found" },
        .{ .failure = "edit_file failed: old_string not found in file; the closest match is line 2.\nIt currently reads:\nb", .words = "text not found" },
        // A status names the failure without its label.
        .{ .failure = "old_string not found in file", .words = "text not found" },
        .{ .failure = "edit_file failed: old_string is not unique (found 3 occurrences, on lines 1, 2, 3), provide more context", .words = "text found 3 times" },
        .{ .failure = "edit_file failed: old_string is not unique (found 12 occurrences), provide more context", .words = "text found 12 times" },
        .{ .failure = "edit_file failed: " ++ identical_words, .words = "no change" },
        .{ .failure = edited_file_too_large_message, .words = "file too large" },
        .{ .failure = file_too_large_message, .words = "file too large" },
        .{ .failure = total_content_too_large_message, .words = "file too large" },
        // A row's reason is cut to 160 bytes, which ends inside the advice
        // after the limit's clause.
        .{ .failure = total_content_too_large_message[0..157] ++ "…", .words = "file too large" },
        .{ .failure = withoutFailureLabel(file_too_large_message)[0..90] ++ "…", .words = "file too large" },
        .{ .failure = identity_changed_message, .words = null },
        .{ .failure = edit_range.malformed_message, .words = "invalid line range" },
        .{ .failure = edit_range_mismatch_message, .words = "stale line range" },
        .{ .failure = edit_range_bounds_message, .words = "line range out of bounds" },
        .{ .failure = "edit_file failed: old_string is not unique (found many)", .words = null },
    };
    for (cases) |case| {
        const words = try plainEditFailure(arena_state.allocator(), case.failure);
        errdefer std.debug.print("failure: {s}\n", .{case.failure});
        if (case.words) |expected| try std.testing.expectEqualStrings(expected, words orelse "(no words)") else try std.testing.expectEqual(@as(?[]const u8, null), words);
    }
}

/// The closest match is shown only while it stays short enough to copy.
const max_hint_lines = 40;
const max_hint_bytes = 4096;
/// The snippets of a not-unique old_string get half the hint budget; each
/// needs only enough lines for the next call to add context.
const max_snippet_bytes = max_hint_bytes / 2;
/// Lines shorter than this, such as `}` or `end`, recur through most files
/// and cannot place a match.
const min_anchor_bytes = 4;
/// A lone line places a match only when it shares this much of its start or
/// end with a file line, and at least 1/min_shared_divisor of its length.
const min_shared_bytes = 8;
const min_shared_divisor = 2;
const max_listed_lines = 5;
const max_shown_occurrences = 3;
/// Lines shown before and after each occurrence of a not-unique old_string.
const context_lines_before = 2;
const context_lines_after = 2;
/// Maximum distinct differing replacement/control codepoints noted on a near-match (`RULES.md` D8).
const max_noted_codepoints = 4;
/// Bounds the line comparison on large files; a longer old_string still
/// places its window by its first lines.
const max_compared_lines = 256;
/// Finding the closest window compares every file line with old_string's
/// lines, so past this many lines the hint would cost more time and memory
/// than re-reading the file, and the message stays the plain advice.
const max_hint_file_lines = 100_000;

/// The failure for an old_string found zero or several times. `.file_lines`
/// quotes the lines the edit most likely meant; `.plain` keeps the recovery
/// advice alone, for a file the model may not read without approval.
fn matchFailureMessage(
    alloc: Allocator,
    detail: file_mutation_contract.EditFailureDetail,
    content: []const u8,
    old_string: []const u8,
    occurrence_count: usize,
) error{OutOfMemory}![]const u8 {
    if (occurrence_count == 0) return switch (detail) {
        .plain => not_found_message,
        .file_lines => try notFoundMessage(alloc, content, old_string),
    };
    return switch (detail) {
        .plain => try fmt_rt.allocPrint(
            alloc,
            edit_failed_label ++ not_unique_words ++ "{d} occurrences), provide more context",
            .{occurrence_count},
        ),
        .file_lines => try notUniqueMessage(alloc, content, old_string, occurrence_count),
    };
}

/// A failed edit usually copies text the model remembers rather than text the
/// file holds now. Showing the lines it most likely meant lets the next call
/// copy them instead of reading the whole file again. Without a close match
/// the message stays the plain recovery advice.
fn notFoundMessage(alloc: Allocator, content: []const u8, old_string: []const u8) error{OutOfMemory}![]const u8 {
    const span = (try closestLines(alloc, content, old_string)) orelse return not_found_message;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (span.first == span.last) {
        try fmt_rt.appendPrint(&out, alloc, edit_failed_label ++ not_found_words ++ " in file; the closest match is line {d}.\nIt currently reads:\n", .{span.first + 1});
    } else {
        try fmt_rt.appendPrint(&out, alloc, edit_failed_label ++ not_found_words ++ " in file; the closest match is lines {d}-{d}.\nThey currently read:\n", .{ span.first + 1, span.last + 1 });
    }
    const snippet = content[span.start..span.end];
    try out.appendSlice(alloc, snippet);
    try out.appendSlice(alloc, "\nIf the change is already applied, do not retry this edit.");
    try appendHiddenCodepointNote(alloc, &out, snippet, old_string);
    return out.toOwnedSlice(alloc);
}

const Utf8TokenKind = union(enum) {
    codepoint: u21,
    invalid_byte: u8,
};

const Utf8Token = struct {
    len: u8,
    kind: Utf8TokenKind,
};

const NotedCodepoints = struct {
    items: [max_noted_codepoints]Utf8TokenKind = undefined,
    count: usize = 0,
    more: bool = false,

    fn add(self: *NotedCodepoints, kind: Utf8TokenKind) void {
        for (self.items[0..self.count]) |existing| {
            if (std.meta.eql(existing, kind)) return;
        }
        if (self.count == self.items.len) {
            self.more = true;
            return;
        }
        self.items[self.count] = kind;
        self.count += 1;
    }
};

fn nextUtf8Token(text: []const u8, index: usize) Utf8Token {
    const first = text[index];
    const seq_len = std.unicode.utf8ByteSequenceLength(first) catch return .{ .len = 1, .kind = .{ .invalid_byte = first } };
    if (index + seq_len > text.len) return .{ .len = 1, .kind = .{ .invalid_byte = first } };
    const cp = display_width.decodeUtf8Sequence(text[index .. index + seq_len]) catch return .{ .len = 1, .kind = .{ .invalid_byte = first } };
    return .{ .len = @intCast(seq_len), .kind = .{ .codepoint = cp } };
}

fn isFlaggedCodepoint(cp: u21) bool {
    return cp == 0xFFFD or (cp < 0x20 and cp != '\n') or cp == 0x7F or (cp >= 0x80 and cp <= 0x9F);
}

fn recordFlaggedTokens(noted: *NotedCodepoints, text: []const u8) void {
    var i: usize = 0;
    while (i < text.len and !noted.more) {
        const token = nextUtf8Token(text, i);
        i += token.len;
        switch (token.kind) {
            .codepoint => |cp| if (isFlaggedCodepoint(cp)) noted.add(token.kind),
            .invalid_byte => noted.add(token.kind),
        }
    }
}

fn collectLineHiddenDiffs(noted: *NotedCodepoints, file_line: []const u8, old_line: []const u8) void {
    var fi: usize = 0;
    var oi: usize = 0;
    while (fi < file_line.len and oi < old_line.len) {
        const ft = nextUtf8Token(file_line, fi);
        const ot = nextUtf8Token(old_line, oi);
        if (!std.meta.eql(ft, ot)) break;
        fi += ft.len;
        oi += ot.len;
    }
    var file_end = file_line.len;
    var old_end = old_line.len;
    while (file_end > fi and old_end > oi and file_line[file_end - 1] == old_line[old_end - 1]) {
        file_end -= 1;
        old_end -= 1;
    }
    // Keep the trimmed suffix aligned on a UTF-8 lead byte; both suffixes are byte-identical.
    while (file_end < file_line.len and (file_line[file_end] & 0xc0) == 0x80) {
        file_end += 1;
        old_end += 1;
    }
    recordFlaggedTokens(noted, file_line[fi..file_end]);
    recordFlaggedTokens(noted, old_line[oi..old_end]);
}

/// Appends a bounded note listing distinct differing replacement/control
/// codepoints (or invalid UTF-8 bytes) between `snippet` and `old_string`,
/// without mutating the quoted snippet. Trailing `\r` before `\n` is ignored
/// so ordinary CRLF/LF line-ending differences stay quiet.
fn appendHiddenCodepointNote(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    snippet: []const u8,
    old_string: []const u8,
) error{OutOfMemory}!void {
    var noted: NotedCodepoints = .{};
    var file_iter = std.mem.splitScalar(u8, snippet, '\n');
    var old_iter = std.mem.splitScalar(u8, std.mem.trimEnd(u8, old_string, "\n"), '\n');
    var lines_checked: usize = 0;
    while (lines_checked < max_hint_lines and !noted.more) : (lines_checked += 1) {
        const raw_file = file_iter.next();
        const raw_old = old_iter.next();
        if (raw_file == null and raw_old == null) break;
        const file_raw = raw_file orelse "";
        const old_raw = raw_old orelse "";
        const file_line = file_raw[0..withoutCarriageReturn(file_raw, 0, file_raw.len)];
        const old_line = old_raw[0..withoutCarriageReturn(old_raw, 0, old_raw.len)];
        collectLineHiddenDiffs(&noted, file_line, old_line);
    }
    if (noted.count == 0) return;
    try out.appendSlice(alloc, "\nNote: differing replacement or control codepoints: ");
    for (noted.items[0..noted.count], 0..) |item, i| {
        if (i > 0) try out.appendSlice(alloc, ", ");
        switch (item) {
            .codepoint => |cp| try fmt_rt.appendPrint(out, alloc, "U+{X:0>4}", .{cp}),
            .invalid_byte => |byte| try fmt_rt.appendPrint(out, alloc, "0x{X:0>2}", .{byte}),
        }
    }
    if (noted.more) try out.appendSlice(alloc, ", ...");
}

/// Names the lines of the first occurrences and shows each with the lines
/// before it, so the next call can add the context that picks one without
/// reading the file again.
fn notUniqueMessage(alloc: Allocator, content: []const u8, old_string: []const u8, occurrence_count: usize) error{OutOfMemory}![]const u8 {
    const found = occurrenceLines(content, old_string);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try fmt_rt.appendPrint(&out, alloc, edit_failed_label ++ not_unique_words ++ "{d} occurrences, on line{s} ", .{ occurrence_count, if (found.count == 1) "" else "s" });
    for (found.numbers[0..found.count], 0..) |number, i| {
        try fmt_rt.appendPrint(&out, alloc, "{s}{d}", .{ if (i == 0) "" else ", ", number });
    }
    if (found.more) try out.appendSlice(alloc, ", ...");
    try out.appendSlice(alloc, "), provide more context");
    try appendOccurrenceSnippets(alloc, &out, content, old_string);
    return out.toOwnedSlice(alloc);
}

const OccurrenceLines = struct {
    /// One-based; a line that holds several occurrences is listed once.
    numbers: [max_listed_lines]usize = undefined,
    count: usize = 0,
    /// More lines hold an occurrence than `numbers` lists.
    more: bool = false,
};

fn occurrenceLines(content: []const u8, old_string: []const u8) OccurrenceLines {
    var found: OccurrenceLines = .{};
    var line: usize = 1;
    var scanned: usize = 0;
    var index: usize = 0;
    while (std.mem.find(u8, content[index..], old_string)) |relative| {
        const position = index + relative;
        line += std.mem.count(u8, content[scanned..position], "\n");
        scanned = position;
        index = position + old_string.len;
        if (found.count > 0 and found.numbers[found.count - 1] == line) continue;
        if (found.count == found.numbers.len) {
            found.more = true;
            break;
        }
        found.numbers[found.count] = line;
        found.count += 1;
    }
    return found;
}

/// Shows up to `max_shown_occurrences` occurrences, each from
/// `context_lines_before` lines above it through `context_lines_after` lines
/// below its last line, within `max_snippet_bytes` in total.
fn appendOccurrenceSnippets(alloc: Allocator, out: *std.ArrayList(u8), content: []const u8, old_string: []const u8) error{OutOfMemory}!void {
    var shown: usize = 0;
    var shown_bytes: usize = 0;
    var previous_end: usize = 0;
    var search: usize = 0;
    while (shown < max_shown_occurrences) {
        const relative = std.mem.find(u8, content[search..], old_string) orelse return;
        const position = search + relative;
        search = position + old_string.len;
        const match_line_end = if (old_string[old_string.len - 1] == '\n')
            search - 1
        else
            std.mem.findScalarPos(u8, content, search, '\n') orelse content.len;
        // An occurrence whose line already ended inside the last snippet is
        // already shown, and a snippet starts on the line after the previous one.
        if (shown > 0 and match_line_end <= previous_end) continue;
        var begin = contextStart(content, position);
        if (shown > 0) begin = @max(begin, previous_end + 1);
        const line_end = contextEnd(content, match_line_end);
        const end = withoutCarriageReturn(content, begin, line_end);
        if (shown_bytes + (end - begin) > max_snippet_bytes) return;
        const first_line = 1 + std.mem.count(u8, content[0..begin], "\n");
        const last_line = first_line + std.mem.count(u8, content[begin..end], "\n");
        if (first_line == last_line) {
            try fmt_rt.appendPrint(out, alloc, "\nLine {d} reads:\n", .{first_line});
        } else {
            try fmt_rt.appendPrint(out, alloc, "\nLines {d}-{d} read:\n", .{ first_line, last_line });
        }
        try out.appendSlice(alloc, content[begin..end]);
        shown += 1;
        shown_bytes += end - begin;
        previous_end = line_end;
    }
}

/// The start of the line `context_lines_before` lines above the one that
/// holds `position`, or of the file.
fn contextStart(content: []const u8, position: usize) usize {
    var begin = position;
    var lines_back: usize = 0;
    while (begin > 0) : (begin -= 1) {
        if (content[begin - 1] != '\n') continue;
        if (lines_back == context_lines_before) break;
        lines_back += 1;
    }
    return begin;
}

/// The end of the line `context_lines_after` lines below the line ending at
/// `line_end` (the index of its `\n` or `content.len`), stopping before a
/// trailing newline at EOF so no empty line is added.
fn contextEnd(content: []const u8, line_end: usize) usize {
    var end = line_end;
    var lines_after: usize = 0;
    while (lines_after < context_lines_after and end < content.len) : (lines_after += 1) {
        const next_start = end + 1;
        if (next_start >= content.len) break;
        end = std.mem.findScalarPos(u8, content, next_start, '\n') orelse content.len;
    }
    return end;
}

/// A CRLF line ends in `\r\n`, so a quoted range that leaves out its last
/// `\n` leaves out the `\r` before it too.
fn withoutCarriageReturn(content: []const u8, begin: usize, end: usize) usize {
    return if (end > begin and content[end - 1] == '\r') end - 1 else end;
}

const LineSpan = struct {
    /// Zero-based, inclusive.
    first: usize,
    last: usize,
    /// Byte range of those lines, without the final line ending.
    start: usize,
    end: usize,
};

fn trimmedLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

/// Line `index` of `content`, without its `\n` or `\r\n`.
fn lineAt(content: []const u8, starts: []const usize, index: usize) []const u8 {
    const begin = starts[index];
    const finish = if (index + 1 < starts.len) starts[index + 1] - 1 else content.len;
    const line = std.mem.trimEnd(u8, content[begin..finish], "\n");
    return line[0..withoutCarriageReturn(line, 0, line.len)];
}

/// Finds the window of old_string's line count whose lines, ignoring
/// indentation, agree with the most of old_string's distinctive lines. When
/// none agree, its longest line places the window if it shares a long start
/// or end with one file line. Null when nothing in the file is close.
fn closestLines(alloc: Allocator, content: []const u8, old_string: []const u8) error{OutOfMemory}!?LineSpan {
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(alloc);
    var old_iter = std.mem.splitScalar(u8, std.mem.trimEnd(u8, old_string, "\n"), '\n');
    while (old_iter.next()) |line| {
        if (old_lines.items.len == max_compared_lines) break;
        try old_lines.append(alloc, trimmedLine(line));
    }
    if (old_lines.items.len == 0) return null;

    // A final line ending does not start another line.
    const ends_with_newline = content.len > 0 and content[content.len - 1] == '\n';
    const line_count = 1 + std.mem.count(u8, content, "\n") - @intFromBool(ends_with_newline);
    if (line_count > max_hint_file_lines) return null;
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(alloc);
    try starts.ensureTotalCapacityPrecise(alloc, line_count);
    starts.appendAssumeCapacity(0);
    for (content, 0..) |byte, i| {
        if (byte == '\n' and i + 1 < content.len) starts.appendAssumeCapacity(i + 1);
    }
    const first = (try votedWindowStart(alloc, content, starts.items, old_lines.items)) orelse
        loneLineWindowStart(content, starts.items, old_lines.items) orelse
        return null;
    return boundedSpan(content, starts.items, first, old_lines.items.len);
}

/// The first line of the window whose lines agree with the most old lines,
/// counting only file lines long enough to place a match.
fn votedWindowStart(
    alloc: Allocator,
    content: []const u8,
    starts: []const usize,
    old_lines: []const []const u8,
) error{OutOfMemory}!?usize {
    const old_count = old_lines.len;
    // votes[s + old_count - 1] counts the lines agreeing with a window that
    // starts at file line s, which may begin before the file does.
    const votes = try alloc.alloc(u32, starts.len + old_count);
    defer alloc.free(votes);
    @memset(votes, 0);
    var best: ?usize = null;
    for (0..starts.len) |file_index| {
        const file_line = trimmedLine(lineAt(content, starts, file_index));
        if (file_line.len < min_anchor_bytes or (build_options.builtin_tools and !build_options.libfx and !hasWordCodepoint(file_line))) continue;
        for (old_lines, 0..) |old_line, old_index| {
            if (!std.mem.eql(u8, file_line, old_line)) continue;
            const slot = file_index + old_count - 1 - old_index;
            votes[slot] += 1;
            if (best == null or votes[slot] > votes[best.?]) best = slot;
        }
    }
    const slot = best orelse return null;
    return (slot + 1) -| old_count;
}

/// When no line agrees, the longest old line places the window if one file
/// line shares enough of its start or end.
fn loneLineWindowStart(content: []const u8, starts: []const usize, old_lines: []const []const u8) ?usize {
    if (comptime build_options.builtin_tools and !build_options.libfx) return loneLineContiguousWindowStart(content, starts, old_lines);
    var anchor_index: usize = 0;
    for (old_lines, 0..) |line, i| {
        if (line.len > old_lines[anchor_index].len) anchor_index = i;
    }
    const anchor = old_lines[anchor_index];
    if (anchor.len < min_shared_bytes) return null;
    var best_shared: usize = 0;
    var best_line: usize = 0;
    for (0..starts.len) |file_index| {
        const shared = sharedEdgeBytes(trimmedLine(lineAt(content, starts, file_index)), anchor);
        if (shared > best_shared) {
            best_shared = shared;
            best_line = file_index;
        }
    }
    if (best_shared < min_shared_bytes or best_shared * min_shared_divisor < anchor.len) return null;
    return best_line -| anchor_index;
}

/// The longer of the start and the end that `file_line` and `anchor` share.
fn sharedEdgeBytes(file_line: []const u8, anchor: []const u8) usize {
    const limit = @min(file_line.len, anchor.len);
    var prefix: usize = 0;
    while (prefix < limit and file_line[prefix] == anchor[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < limit and file_line[file_line.len - 1 - suffix] == anchor[anchor.len - 1 - suffix]) suffix += 1;
    return @max(prefix, suffix);
}

fn hasWordCodepoint(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += nextUtf8Token(text, i).len) {
        const cp = if (nextUtf8Token(text, i).kind == .codepoint) nextUtf8Token(text, i).kind.codepoint else continue;
        if (if (cp < 0x80) std.ascii.isAlphanumeric(@intCast(cp)) else cp >= 0xC0 and (cp < 0x2000 or cp > 0x206F) and (cp < 0x2500 or cp > 0x259F) and (cp < 0x3000 or cp > 0x303F) and cp != 0xFFFD) return true;
    }
    return false;
}

fn loneLineContiguousWindowStart(content: []const u8, starts: []const usize, old_lines: []const []const u8) ?usize {
    var order: [max_compared_lines]u8, var count: usize, var budget: usize = .{ undefined, 0, 32 * mib };
    outer: for (old_lines[0..@min(old_lines.len, max_compared_lines)], 0..) |line, i| {
        if (line.len < min_shared_bytes or line.len > max_hint_bytes or !hasWordCodepoint(line)) continue;
        for (order[0..count]) |prev| if (std.mem.eql(u8, old_lines[prev], line)) continue :outer;
        var pos = count;
        while (pos > 0 and old_lines[order[pos - 1]].len < line.len) : (pos -= 1) order[pos] = order[pos - 1];
        order[pos], count = .{ @intCast(i), count + 1 };
    }
    for (order[0..count]) |idx| {
        const anchor, var best_len: usize, var best_line: usize = .{ old_lines[idx], 0, 0 };
        const required = @max(min_shared_bytes, @divCeil(anchor.len, min_shared_divisor));
        for (0..starts.len) |fi| {
            const raw, const needed = .{ lineAt(content, starts, fi), @max(required, best_len + 1) };
            if (raw.len < needed) continue;
            const fl = trimmedLine(raw);
            budget -|= raw.len - fl.len;
            const shared = if (fl.len >= needed) sharedContiguousBytes(fl, anchor, needed, &budget) else 0;
            best_len, best_line = if (shared > best_len) .{ shared, fi } else .{ best_len, best_line };
            if (budget == 0 or best_len == anchor.len) break;
        }
        if (best_len >= required) return best_line -| idx;
        if (budget == 0) break;
    }
    return null;
}

noinline fn sharedContiguousBytes(file_line: []const u8, anchor: []const u8, needed: usize, budget: *usize) usize {
    if (needed < min_shared_bytes or needed > anchor.len or needed > file_line.len or budget.* == 0) return 0;
    const plen, var best: usize, var poff: usize = .{ needed / 2, 0, 0 };
    while (poff + plen <= anchor.len and budget.* > 0 and best < anchor.len) : (poff += plen) {
        const probe = anchor[poff .. poff + plen];
        const uniform, var as, var ae, var pos: usize = .{ std.mem.allEqual(u8, probe, probe[0]), poff, poff + plen, 0 };
        while (uniform and as > 0 and anchor[as - 1] == probe[0]) as -= 1;
        while (uniform and ae < anchor.len and anchor[ae] == probe[0]) ae += 1;
        while (pos + plen <= file_line.len and budget.* > 0 and best < anchor.len) {
            const lim = @min(file_line.len, pos +| budget.*);
            const hit = pos + ((if (lim - pos >= plen) std.mem.find(u8, file_line[pos..lim], probe) else null) orelse {
                budget.* -|= lim - pos;
                break;
            });
            var re = hit + plen;
            while (uniform and re < lim and file_line[re] == probe[0]) re += 1;
            budget.* -|= re - pos;
            const h0 = if (uniform and hit + (poff - as) + plen <= re) hit + (poff - as) else hit;
            best = @max(best, expandSharedMatch(file_line, anchor, h0, poff, plen, @max(needed, best + 1), budget));
            if (uniform and re >= hit + (ae - poff) and re - (ae - poff) != h0) best = @max(best, expandSharedMatch(file_line, anchor, re - (ae - poff), poff, plen, @max(needed, best + 1), budget));
            pos = if (uniform) re else hit + 1;
        }
    }
    return best;
}

fn expandSharedMatch(fl: []const u8, an: []const u8, hit: usize, poff: usize, plen: usize, min_len: usize, budget: *usize) usize {
    var l: usize, var r: usize = .{ 0, 0 };
    while (l < hit and l < poff and fl[hit - 1 - l] == an[poff - 1 - l]) l += 1;
    while (hit + plen + r < fl.len and poff + plen + r < an.len and fl[hit + plen + r] == an[poff + plen + r]) r += 1;
    budget.* -|= l + r;
    var s, var e = .{ hit - l, hit + plen + r };
    while (s < e and (fl[s] & 0xc0) == 0x80) s += 1;
    var lead = e -| 1;
    while (lead > s and e - lead < 4 and (fl[lead] & 0xc0) == 0x80) lead -= 1;
    if (e > s and lead + (std.unicode.utf8ByteSequenceLength(fl[lead]) catch 1) > e) e = lead;
    return if (e - s >= min_len and hasWordCodepoint(fl[s..e])) e - s else 0;
}

/// The `old_count` lines from `first`, cut at the file's end and at
/// `max_hint_lines`, then shortened from the end until they fit
/// `max_hint_bytes`. Null when even the first line does not fit.
fn boundedSpan(content: []const u8, starts: []const usize, first: usize, old_count: usize) ?LineSpan {
    var last = @min(first + old_count - 1, starts.len - 1);
    last = @min(last, first + max_hint_lines - 1);
    const start = starts[first];
    while (true) {
        const end = starts[last] + lineAt(content, starts, last).len;
        if (end - start <= max_hint_bytes) return .{ .first = first, .last = last, .start = start, .end = end };
        if (last == first) return null;
        last -= 1;
    }
}

fn buildPreview(
    alloc: Allocator,
    display_path: text_utils.EncodedPathTail,
    preimage: file_mutation_contract.Preimage,
    before_content: []const u8,
    after_content: []const u8,
) error{OutOfMemory}!PreviewResult {
    var projection = diff_mod.buildBoundedPreview(
        alloc,
        before_content,
        after_content,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPreviewOptions,
        error.PreviewBudgetExceeded,
        error.ArithmeticOverflow,
        => return .{ .semantic_failure = preview_too_large_message },
    };

    const lines = if (projection.additions == 0 and projection.deletions == 0) blk: {
        projection.deinit(alloc);
        const notice = switch (preimage) {
            .absent => if (after_content.len == 0) "empty file" else "no content changes",
            .present => "no content changes",
        };
        const notice_text = try alloc.dupe(u8, notice);
        errdefer alloc.free(notice_text);
        const notice_lines = try alloc.alloc(diff_mod.PreviewLine, 1);
        notice_lines[0] = .{ .op = .notice, .text = notice_text };
        break :blk notice_lines;
    } else blk: {
        const preview_lines = alloc.alloc(
            diff_mod.PreviewLine,
            projection.lines.len,
        ) catch |err| {
            projection.deinit(alloc);
            return err;
        };
        for (projection.lines, preview_lines) |source, *destination| {
            destination.* = .{
                .op = switch (source.op) {
                    .context => .context,
                    .addition => .addition,
                    .deletion => .deletion,
                    .elision => .elision,
                    .notice => .notice,
                },
                .old_line = source.old_line,
                .new_line = source.new_line,
                .text = source.text,
            };
        }
        alloc.free(projection.lines);
        break :blk preview_lines;
    };

    const preview: diff_mod.FileChangePreview = .{
        .path = display_path.bytes,
        .path_basename_start = display_path.basename_start,
        .path_source_truncated = display_path.source_truncated,
        .lines = lines,
        .additions = projection.additions,
        .deletions = projection.deletions,
        .truncated = projection.truncated,
    };
    preview.validate() catch return .{ .semantic_failure = preview_too_large_message };

    var projection_charge = display_path.bytes.len;
    projection_charge = checkedCharge(
        projection_charge,
        lines.len,
        @sizeOf(diff_mod.PreviewLine),
    ) orelse return .{ .semantic_failure = preview_too_large_message };
    for (lines) |line| {
        projection_charge = std.math.add(
            usize,
            projection_charge,
            line.text.len,
        ) catch return .{ .semantic_failure = preview_too_large_message };
    }
    if (projection_charge > diff_mod.max_request_projection_bytes) {
        return .{ .semantic_failure = preview_too_large_message };
    }
    return .{ .preview = preview };
}

fn identityEql(
    a: file_mutation_contract.FileIdentity,
    b: file_mutation_contract.FileIdentity,
) bool {
    return a.device == b.device and a.inode == b.inode and a.kind == b.kind;
}

fn optionalIdentityEql(
    a: ?file_mutation_contract.FileIdentity,
    b: ?file_mutation_contract.FileIdentity,
) bool {
    if (a) |actual| {
        const expected = b orelse return false;
        return identityEql(actual, expected);
    }
    return b == null;
}

fn operationalError(err: anyerror) ?FileMutationPrepareError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.Unexpected => error.Unexpected,
        error.SystemResources => error.SystemResources,
        error.ProcessFdQuotaExceeded => error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded => error.SystemFdQuotaExceeded,
        else => null,
    };
}

fn writeArgumentsJson(
    alloc: Allocator,
    path: []const u8,
    content: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"path\":");
    try text_utils.writeJsonCompact(path, &out.writer);
    try out.writer.writeAll(",\"content\":");
    try text_utils.writeJsonCompact(content, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn editArgumentsJson(
    alloc: Allocator,
    path: []const u8,
    old_string: []const u8,
    new_string: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"path\":");
    try text_utils.writeJsonCompact(path, &out.writer);
    try out.writer.writeAll(",\"old_string\":");
    try text_utils.writeJsonCompact(old_string, &out.writer);
    try out.writer.writeAll(",\"new_string\":");
    try text_utils.writeJsonCompact(new_string, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn createFile(
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
    content: []const u8,
) !void {
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, content);
}

fn evaluatePolicy(
    alloc: Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
) !PolicyEvaluatedFileTargets {
    const input = try decodeTestMutationInput(alloc, call);
    const result = try testing_permissions.evaluateFileMutationTargets(
        alloc,
        workspace_root,
        input,
        .ask,
        .{},
        &.{},
        &.{},
    );
    return switch (result) {
        .evaluated => |evaluated| evaluated,
        .target_resolution_failure, .policy_denied => error.UnexpectedPolicyFailure,
    };
}

fn expectPrepared(
    alloc: Allocator,
    call: types.ToolCall,
    policy: PolicyEvaluatedFileTargets,
) !PreparedFileMutation {
    const input = try decodeTestMutationInput(alloc, call);
    return switch (try prepare(alloc, call, input, policy, .plain)) {
        .prepared => |prepared| prepared,
        .semantic_failure => error.UnexpectedSemanticFailure,
    };
}

fn expectSemanticFailure(
    alloc: Allocator,
    call: types.ToolCall,
    policy: PolicyEvaluatedFileTargets,
) ![]const u8 {
    return expectSemanticFailureWithDetail(alloc, call, policy, .plain);
}

fn expectSemanticFailureWithDetail(
    alloc: Allocator,
    call: types.ToolCall,
    policy: PolicyEvaluatedFileTargets,
    failure_detail: file_mutation_contract.EditFailureDetail,
) ![]const u8 {
    const input = try decodeTestMutationInput(alloc, call);
    return switch (try prepare(alloc, call, input, policy, failure_detail)) {
        .prepared => error.UnexpectedPreparedMutation,
        .semantic_failure => |message| message,
    };
}

fn decodeTestMutationInput(
    alloc: Allocator,
    call: types.ToolCall,
) !file_mutation_contract.FileMutationInput {
    const kind: file_mutation_contract.Kind =
        if (std.mem.eql(u8, call.name, "write_file"))
            .write
        else if (std.mem.eql(u8, call.name, "edit_file"))
            .edit
        else
            return error.InvalidToolArguments;
    const tool = switch (kind) {
        .write => &testing_builtin_tools.write_file,
        .edit => &testing_builtin_tools.edit_file,
    };
    const decoded = try tool.decode(.{ .allocator = alloc }, call.arguments_json);
    return switch (decoded) {
        .failure => error.InvalidToolArguments,
        .input => |tool_input| blk: {
            break :blk switch (kind) {
                .write => testing_write_file.takeFileMutationInput(
                    tool_input,
                    alloc,
                ),
                .edit => testing_edit_file.takeFileMutationInput(
                    tool_input,
                    alloc,
                ),
            };
        },
    };
}

fn expectTerminalSafe(text: []const u8) !void {
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, text, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, text, '\r') == null);
}

fn expectNoStageFiles(root: []const u8) !void {
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, root, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var walker = try dir.walk(std.testing.allocator);
    defer walker.deinit();
    while (try walker.next(std.testing.io)) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.path, ".fx-stage-") == null);
    }
}

test "prepare derives a missing write without creating the target" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const arguments = try writeArgumentsJson(
        arena,
        "missing/parents/new.txt",
        "hello\n",
    );
    const call: types.ToolCall = .{
        .id = "write-missing",
        .name = "write_file",
        .arguments_json = arguments,
    };
    const policy = try evaluatePolicy(arena, root, call);

    var input: file_mutation_contract.FileMutationInput = .{ .write = .{
        .path = try arena.dupe(u8, "missing/parents/new.txt"),
        .content = try arena.dupe(u8, "hello\n"),
    } };
    defer input.deinit(arena);
    const prepared = switch (try prepare(arena, call, input, policy, .plain)) {
        .prepared => |value| value,
        .semantic_failure => return error.UnexpectedSemanticFailure,
    };

    try std.testing.expectEqual(file_mutation_contract.Kind.write, prepared.kind);
    try std.testing.expect(prepared.preimage == .absent);
    try std.testing.expectEqualStrings("hello\n", prepared.after_content);
    try std.testing.expectEqualStrings("missing/parents/new.txt", prepared.display_path);
    try std.testing.expect(prepared.target_path.ptr == policy.canonical_target_path.ptr);
    try std.testing.expect(PolicyEvaluatedFileTargets.authorizationEql(policy, prepared.policy_targets));
    try std.testing.expectEqual(@as(usize, 1), prepared.preview.additions);
    try std.testing.expectEqual(@as(usize, 0), prepared.preview.deletions);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "missing", .{}),
    );
}

test "prepare shows the canonical external target when a symlink redirects outside the workspace" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "outside", .default_dir);
    tmp.dir.symLink(io_mod.getIo(), "../outside", "workspace/link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };

    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const misleading_path = try std.Io.Dir.path.join(arena, &.{ workspace, "link/new.txt" });
    const call: types.ToolCall = .{
        .id = "write-symlink-redirect",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, misleading_path, "hello\n"),
    };
    const policy = try evaluatePolicy(arena, workspace, call);
    const prepared = try expectPrepared(arena, call, policy);

    try std.testing.expectEqual(.external, prepared.policy_targets.anchor.scope);
    try std.testing.expectEqualStrings(policy.canonical_target_path, prepared.display_path);
    try std.testing.expectEqualStrings(prepared.display_path, prepared.preview.path);
}

test "prepare retains full review separately from the bounded approval preview" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    for (1..31) |line_number| {
        var line: [32]u8 = undefined;
        try content.appendSlice(
            std.testing.allocator,
            try std.mem.print(&line, "line {d}\n", .{line_number}),
        );
    }

    const call: types.ToolCall = .{
        .id = "write-full-review",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(
            arena,
            "full-review.txt",
            content.items,
        ),
    };
    const policy = try evaluatePolicy(arena, root, call);
    var prepared = try expectPrepared(arena, call, policy);

    try std.testing.expect(prepared.preview.lines.len <= diff_mod.max_preview_lines);
    var viewport = try prepared.review.viewport(arena, 24, 6);
    defer viewport.deinit(arena);
    try std.testing.expectEqual(@as(usize, 30), viewport.total_rows);
    try std.testing.expectEqualStrings("line 25", viewport.lines[0].text);
    try std.testing.expectEqualStrings("line 30", viewport.lines[5].text);
}

test "prepare reads a preimage that grows during the read without panicking" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const initial: [100]u8 = @splat('a');
    try createFile(&tmp, "grow.txt", &initial);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const call: types.ToolCall = .{
        .id = "grow-preimage",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "grow.txt", "new\n"),
    };
    const policy = try evaluatePolicy(arena, root, call);

    const GrowAfterSize = struct {
        const appended: [200]u8 = @splat('b');
        var dir: std.Io.Dir = undefined;
        var fired = false;

        fn run(r: *std.Io.File.Reader) void {
            if (fired) return;
            fired = true;
            _ = r.getSize() catch {};
            var file = dir.openFile(io_mod.getIo(), "grow.txt", .{ .mode = .write_only }) catch return;
            defer file.close(io_mod.getIo());
            const end = file.length(io_mod.getIo()) catch return;
            file.writePositionalAll(io_mod.getIo(), &appended, end) catch return;
        }
    };
    GrowAfterSize.dir = tmp.dir;
    GrowAfterSize.fired = false;
    io_mod.test_after_reader_init = &GrowAfterSize.run;
    defer io_mod.test_after_reader_init = null;

    const prepared = try expectPrepared(arena, call, policy);
    const present = prepared.preimage.present;
    try std.testing.expectEqual(@as(usize, initial.len + GrowAfterSize.appended.len), present.content.len);
    try std.testing.expectEqualSlices(u8, &initial, present.content[0..initial.len]);
}

test "apply hashes the preimage and the staged source at each chunk edge" {
    const sizes = [_]usize{ 0, 8191, 8192, 8193 };
    for (sizes) |size| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer result_arena_state.deinit();
        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();

        const old_content = try call_alloc.alloc(u8, size);
        @memset(old_content, 'o');
        const new_content = try call_alloc.alloc(u8, size);
        @memset(new_content, 'n');
        try createFile(&tmp, "edge.txt", old_content);
        const root = try workspaceRoot(call_alloc, tmp);
        const call: types.ToolCall = .{
            .id = "apply-edge",
            .name = "write_file",
            .arguments_json = try writeArgumentsJson(call_alloc, "edge.txt", new_content),
        };
        const prepared = try prepareForApply(call_alloc, root, call);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const result = try apply(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
        );
        switch (result) {
            .committed => {},
            .rejected => return error.UnexpectedRejectedMutation,
        }

        var file = try tmp.dir.openFile(std.testing.io, "edge.txt", .{});
        defer file.close(std.testing.io);
        const written = try io_mod.readFileToEnd(call_alloc, &file, size + 1);
        try std.testing.expectEqualSlices(u8, new_content, written);
    }
}

test "prepare derives an existing write from the exact reviewed preimage" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try createFile(&tmp, "note.txt", "old\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const arguments = try writeArgumentsJson(arena, "note.txt", "new\n");
    const call: types.ToolCall = .{
        .id = "write-existing",
        .name = "write_file",
        .arguments_json = arguments,
    };
    const policy = try evaluatePolicy(arena, root, call);

    const prepared = try expectPrepared(arena, call, policy);

    const present = prepared.preimage.present;
    try std.testing.expectEqualStrings("old\n", present.content);
    var expected_hasher = std.crypto.hash.sha2.Sha256.init(.{});
    expected_hasher.update("old\n");
    try std.testing.expectEqualSlices(u8, &expected_hasher.finalResult(), &present.content_hash);
    try std.testing.expectEqualStrings("new\n", prepared.after_content);
    try std.testing.expectEqual(@as(usize, 1), prepared.preview.additions);
    try std.testing.expectEqual(@as(usize, 1), prepared.preview.deletions);

    var file = try tmp.dir.openFile(std.testing.io, "note.txt", .{});
    defer file.close(std.testing.io);
    const unchanged = try io_mod.readFileToEnd(arena, &file, 64);
    try std.testing.expectEqualStrings("old\n", unchanged);
}

test "prepare computes one exact edit occurrence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "note.txt", "alpha\nbeta\ngamma\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const arguments = try editArgumentsJson(arena, "note.txt", "beta", "BETA");
    const call: types.ToolCall = .{
        .id = "edit-exact",
        .name = "edit_file",
        .arguments_json = arguments,
    };
    const policy = try evaluatePolicy(arena, root, call);

    const prepared = try expectPrepared(arena, call, policy);

    try std.testing.expectEqual(file_mutation_contract.Kind.edit, prepared.kind);
    try std.testing.expectEqualStrings("alpha\nbeta\ngamma\n", prepared.preimage.present.content);
    try std.testing.expectEqualStrings("alpha\nBETA\ngamma\n", prepared.after_content);
    try std.testing.expectEqual(@as(usize, 1), prepared.preview.additions);
    try std.testing.expectEqual(@as(usize, 1), prepared.preview.deletions);
}

test "prepare preserves exact edit semantic failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "note.txt", "same twice same\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);

    const identical_args = try editArgumentsJson(arena, "note.txt", "same", "same");
    const identical_call: types.ToolCall = .{
        .id = "edit-identical",
        .name = "edit_file",
        .arguments_json = identical_args,
    };
    const identical_policy = try evaluatePolicy(arena, root, identical_call);
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string and new_string are identical",
        try expectSemanticFailure(arena, identical_call, identical_policy),
    );

    const missing_args = try editArgumentsJson(arena, "note.txt", "missing", "new");
    const missing_call: types.ToolCall = .{
        .id = "edit-missing",
        .name = "edit_file",
        .arguments_json = missing_args,
    };
    const missing_policy = try evaluatePolicy(arena, root, missing_call);
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string not found in file. Re-read the file to see its current contents; if the change is already applied, do not retry this edit.",
        try expectSemanticFailure(arena, missing_call, missing_policy),
    );

    const duplicate_args = try editArgumentsJson(arena, "note.txt", "same", "new");
    const duplicate_call: types.ToolCall = .{
        .id = "edit-duplicate",
        .name = "edit_file",
        .arguments_json = duplicate_args,
    };
    const duplicate_policy = try evaluatePolicy(arena, root, duplicate_call);
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 2 occurrences), provide more context",
        try expectSemanticFailure(arena, duplicate_call, duplicate_policy),
    );
    // Lines of the file appear only when the caller allows them.
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 2 occurrences, on line 1), provide more context\nLine 1 reads:\nsame twice same",
        try expectSemanticFailureWithDetail(arena, duplicate_call, duplicate_policy, .file_lines),
    );
}

test "zero-occurrence edit failure explains recovery and leaves the file untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The field is already gone, so a repeated removal must fail with
    // guidance rather than a bare mismatch.
    try createFile(&tmp, "strategy.ts", "export interface RacePlan {\n  laps: number;\n}\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const arguments = try editArgumentsJson(arena, "strategy.ts", "  trajectory?: Trajectory;\n}", "}");
    const call: types.ToolCall = .{
        .id = "edit-already-applied",
        .name = "edit_file",
        .arguments_json = arguments,
    };
    const policy = try evaluatePolicy(arena, root, call);

    const failure = try expectSemanticFailure(arena, call, policy);
    try std.testing.expect(std.mem.find(u8, failure, "old_string not found in file") != null);
    try std.testing.expect(std.mem.find(u8, failure, "Re-read the file") != null);
    try std.testing.expect(std.mem.find(u8, failure, "if the change is already applied, do not retry") != null);

    var file = try tmp.dir.openFile(std.testing.io, "strategy.ts", .{});
    defer file.close(std.testing.io);
    const unchanged = try io_mod.readFileToEnd(arena, &file, 4096);
    try std.testing.expectEqualStrings("export interface RacePlan {\n  laps: number;\n}\n", unchanged);
}

test "a failed edit notes differing replacement and control codepoints after the advice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const replacement_file = "header line\nconst label_text = \"alpha_\xef\xbf\xbd_beta\";\nfooter line\n";
    const replacement_msg = try notFoundMessage(arena, replacement_file, "const label_text = \"alpha_?_beta\";");
    try std.testing.expect(std.mem.find(u8, replacement_msg, "const label_text = \"alpha_\xef\xbf\xbd_beta\";\nIf the change is already applied, do not retry this edit.") != null);
    try std.testing.expect(std.mem.find(u8, replacement_msg, "U+FFFD") != null);

    const control_file = "header line\nconst label_text = \"alpha_\x0b_beta\";\nfooter line\n";
    const control_msg = try notFoundMessage(arena, control_file, "const label_text = \"alpha_ _beta\";");
    try std.testing.expect(std.mem.find(u8, control_msg, "U+000B") != null);

    const many_file = "const sample_prefix = \"\x01\x02\x03\x04\x05\x7f\xc2\x85\";\n";
    const many_msg = try notFoundMessage(arena, many_file, "const sample_prefix = \"_______\";");
    try std.testing.expect(std.mem.find(u8, many_msg, "U+0001") != null);
    try std.testing.expect(std.mem.find(u8, many_msg, "U+0004") != null);
    try std.testing.expect(std.mem.find(u8, many_msg, "U+0005") == null);

    const plain_file = "header line\nconst label_text = \"alpha_one_beta\";\nfooter line\n";
    const plain_msg = try notFoundMessage(arena, plain_file, "const label_text = \"alpha_two_beta\";");
    try std.testing.expect(std.mem.find(u8, plain_msg, "U+") == null);

    // Same replacement character on both sides is not a differing codepoint.
    const shared_file = "header line\nconst label_text = \"\xef\xbf\xbd_alpha_one\";\nfooter line\n";
    const shared_msg = try notFoundMessage(arena, shared_file, "const label_text = \"\xef\xbf\xbd_alpha_two\";");
    try std.testing.expect(std.mem.find(u8, shared_msg, "U+FFFD") == null);

    // DEL, C1, old_string-side control, and invalid raw UTF-8 byte.
    const extra_file = "const sample_prefix = \"\x7f\xc2\x85_\xff\";\n";
    const extra_msg = try notFoundMessage(arena, extra_file, "const sample_prefix = \"__\x07_\";");
    try std.testing.expect(std.mem.find(u8, extra_msg, "U+007F") != null);
    try std.testing.expect(std.mem.find(u8, extra_msg, "U+0085") != null);
    try std.testing.expect(std.mem.find(u8, extra_msg, "0xFF") != null);
    try std.testing.expect(std.mem.find(u8, extra_msg, "U+0007") != null);

    // Plain detail never leaks file bytes or codepoint notes.
    try std.testing.expectEqualStrings(not_found_message, try matchFailureMessage(arena, .plain, replacement_file, "const label_text = \"alpha_?_beta\";", 0));
}

test "a not-unique edit includes two lines after each occurrence" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const content =
        "b3\nb2\nb1\ntarget_line\na1\na2\na3\n" ++
        "mid\n" ++
        "d3\nd2\nd1\ntarget_line\nc1\nc2\nc3\n";
    const msg = try notUniqueMessage(arena, content, "target_line", 2);
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 2 occurrences, on lines 4, 12), provide more context\n" ++
            "Lines 2-6 read:\nb2\nb1\ntarget_line\na1\na2\n" ++
            "Lines 10-14 read:\nd2\nd1\ntarget_line\nc1\nc2",
        msg,
    );
}

test "a failed edit shows the lines it most likely meant" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = "import os\n\ndef load(path):\n    with open(path) as f:\n        data = f.read()\n    return data.strip()\n\nTIMEOUT = 30 # secs\n";

    // One remembered line differs and the indentation is off; the other
    // lines place the window.
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string not found in file; the closest match is lines 3-6.\nThey currently read:\n" ++
            "def load(path):\n    with open(path) as f:\n        data = f.read()\n    return data.strip()\n" ++
            "If the change is already applied, do not retry this edit.",
        try notFoundMessage(arena, content, "def load(path):\n  with open(path) as f:\n    text = f.read()\n  return data.strip()\n"),
    );
    // A lone line is placed by what it shares with one file line.
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string not found in file; the closest match is line 8.\nIt currently reads:\nTIMEOUT = 30 # secs\n" ++
            "If the change is already applied, do not retry this edit.",
        try notFoundMessage(arena, content, "TIMEOUT = 30  # seconds"),
    );
    // Short lines alone, or text that shares too little, keep the plain advice.
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, content, "}\n)\n"));
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, content, "class Loader:"));
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, "", "def load(path):"));
}

test "a failed edit shows at most the lines a hint allows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var content: std.ArrayList(u8) = .empty;
    var old: std.ArrayList(u8) = .empty;
    for (0..60) |i| {
        try content.print(arena, "value_{d} = {d}\n", .{ i, i });
        try old.print(arena, "value_{d} = {d}\n", .{ i, if (i == 30) 0 else i });
    }
    const message = try notFoundMessage(arena, content.items, old.items);
    try std.testing.expect(std.mem.startsWith(u8, message, "edit_file failed: old_string not found in file; the closest match is lines 1-40.\n"));
    try std.testing.expect(std.mem.find(u8, message, "value_39 = 39\nIf the change") != null);
    try std.testing.expect(std.mem.find(u8, message, "value_40") == null);
}

test "a failed edit of a file past the hint's line limit keeps the plain advice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const remembered = "timeout = 25 # seconds\nretries = 2\n";
    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(arena, "timeout = 30 # seconds\nretries = 2\n");
    // The two lines above and these empty lines fill the file to the limit
    // exactly; the final line ending starts no line.
    try content.appendNTimes(arena, '\n', max_hint_file_lines - 2);
    const at_limit = try notFoundMessage(arena, content.items, remembered);
    try std.testing.expect(std.mem.startsWith(u8, at_limit, "edit_file failed: old_string not found in file; the closest match is lines 1-2."));

    try content.append(arena, '\n');
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, content.items, remembered));
}

test "a not-unique edit names the lines of its occurrences" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 3 occurrences, on lines 1, 3), provide more context\n" ++
            "Lines 1-3 read:\na = 1; a = 1\nb = 2\na = 1",
        try notUniqueMessage(arena, "a = 1; a = 1\nb = 2\na = 1\n", "a = 1", 3),
    );
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 7 occurrences, on lines 1, 2, 3, 4, 5, ...), provide more context\n" ++
            "Lines 1-3 read:\nx\nx\nx\nLines 4-6 read:\nx\nx\nx\nLine 7 reads:\nx",
        try notUniqueMessage(arena, "x\nx\nx\nx\nx\nx\nx\n", "x", 7),
    );
    // A bare newline shows the line each occurrence ends plus trailing context without duplicating lines.
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 2 occurrences, on lines 1, 2), provide more context\nLines 1-2 read:\na\nb",
        try notUniqueMessage(arena, "a\nb\n", "\n", 2),
    );
    // Each occurrence shows the two lines before and after it, which name its function and surroundings.
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 2 occurrences, on lines 6, 11), provide more context\n" ++
            "Lines 4-8 read:\ndef invoice_total(items):\n    total = sum(items)\n    return round(total, 2)\n\n\n" ++
            "Lines 9-11 read:\ndef refund_total(items):\n    total = sum(items)\n    return round(total, 2)",
        try notUniqueMessage(arena, "\"\"\"Totals.\"\"\"\n\n\ndef invoice_total(items):\n    total = sum(items)\n    return round(total, 2)\n\n\ndef refund_total(items):\n    total = sum(items)\n    return round(total, 2)\n", "    return round(total, 2)", 2),
    );
}

test "hints for a CRLF file keep its line endings except after the last quoted line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // An old_string with LF endings still places its window; the quote keeps
    // the CRLF between lines, which the next call must copy.
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string not found in file; the closest match is lines 2-3.\nThey currently read:\n" ++
            "port = 8080\r\nhost = \"localhost\"\n" ++
            "If the change is already applied, do not retry this edit.",
        try notFoundMessage(arena, "[server]\r\nport = 8080\r\nhost = \"localhost\"\r\n[client]\r\nretries = 3\r\n", "port = 8080\nhost = \"localhost\"\n"),
    );
    try std.testing.expectEqualStrings(
        "edit_file failed: old_string is not unique (found 2 occurrences, on lines 1, 3), provide more context\n" ++
            "Lines 1-3 read:\na = 1\r\nb = 2\r\na = 1",
        try notUniqueMessage(arena, "a = 1\r\nb = 2\r\na = 1\r\n", "a = 1", 2),
    );
}

test "edit failure hints stay within their bounds for any file and old_string" {
    const fuzz_seed = @import("fuzz_seed");
    // Each file, then a part of it copied: where it starts, its length less one, which byte in it
    // changes, and to what. A byte changed to itself copies a line the file holds twice, and one
    // changed to another byte copies a line the file doesn't hold.
    const seeds = fuzz_seed.slices(.{
        "a = 1\nb = 2\na = 1\n",
        "port = 8080\r\nhost = 1\r\nport = 8080\r\n",
        "\n\n\n\n",
        "\xff\x00\xe2\x82\n\xe2\x82\n",
    }) ++ [_][]const u8{
        fuzz_seed.encode(&.{ .{ .bytes = "a = 1\nb = 2\na = 1\n" }, .{ .int = 0 }, .{ .int = 4 }, .{ .int = 0 }, fuzz_seed.value(u8, 'a') }),
        fuzz_seed.encode(&.{ .{ .bytes = "a = 1\nb = 2\na = 1\n" }, .{ .int = 0 }, .{ .int = 4 }, .{ .int = 4 }, fuzz_seed.value(u8, '2') }),
        fuzz_seed.encode(&.{ .{ .bytes = "port = 8080\r\nhost = 1\r\nport = 8080\r\n" }, .{ .int = 0 }, .{ .int = 10 }, .{ .int = 0 }, fuzz_seed.value(u8, 'p') }),
        fuzz_seed.encode(&.{ .{ .bytes = "port = 8080\r\nhost = 1\r\nport = 8080\r\n" }, .{ .int = 0 }, .{ .int = 10 }, .{ .int = 10 }, fuzz_seed.value(u8, '1') }),
        fuzz_seed.encode(&.{ .{ .bytes = "\n\n\n\n" }, .{ .int = 0 }, .{ .int = 1 }, .{ .int = 0 }, fuzz_seed.value(u8, '\n') }),
        fuzz_seed.encode(&.{ .{ .bytes = "\xff\x00\xe2\x82\n\xe2\x82\n" }, .{ .int = 2 }, .{ .int = 1 }, .{ .int = 1 }, fuzz_seed.value(u8, 0x82) }),
        fuzz_seed.encode(&.{ .{ .bytes = "\xff\x00\xe2\x82\n\xe2\x82\n" }, .{ .int = 5 }, .{ .int = 2 }, .{ .int = 2 }, fuzz_seed.value(u8, '\r') }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzEditFailureHints, &seeds);
    try std.testing.fuzz({}, fuzzEditFailureHints, .{ .corpus = &(seeds ++ @import("fuzz_corpus").edit_failure_hints.*) });
}

test "every saved input of the edit_failure_hints fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").edit_failure_hints, edit_failure_hints_buffer_bytes);
}

/// The most bytes of an input that `fuzzEditFailureHints` reads. A saved input past it
/// reads as empty.
const edit_failure_hints_buffer_bytes = 8192;

/// Edits a copy of a random part of the file, as a model's remembered
/// old_string does, and checks the failure text stays bounded and quotes
/// only lines the file holds.
fn fuzzEditFailureHints(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var content_buffer: [edit_failure_hints_buffer_bytes]u8 = undefined;
    const content = content_buffer[0..smith.slice(&content_buffer)];
    if (content.len == 0) return;
    const start = smith.index(content.len);
    var old_buffer: [512]u8 = undefined;
    const old_string = old_buffer[0 .. 1 + smith.index(@min(old_buffer.len, content.len - start))];
    @memcpy(old_string, content[start..][0..old_string.len]);
    old_string[smith.index(old_string.len)] = smith.value(u8);

    const occurrence_count = countOccurrences(content, old_string);
    if (occurrence_count == 1) return;
    const message = try matchFailureMessage(arena, .file_lines, content, old_string, occurrence_count);
    try std.testing.expect(message.len <= max_hint_bytes + 512);
    if (occurrence_count > 1) return;
    // The plain advice has no quote; a hint's header ends at its first ":\n".
    const quote_start = (std.mem.find(u8, message, ":\n") orelse return) + ":\n".len;
    const quote_end = std.mem.findLast(u8, message, "\nIf the change is already applied") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, content, message[quote_start..quote_end]) != null);
}

test "edit failure hint matching keeps bounds and word invariants for any content and old_string" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        fuzz_seed.encode(&.{ .{ .bytes = "0000,0000,0000,0000,12300004\n" }, .{ .bytes = "Q12300004567WXYZ" } }),
        fuzz_seed.encode(&.{ .{ .bytes = "----------------\n=----------------=\n\xe2\x80\x94\xe2\x80\x94\xe2\x80\x94\xe2\x80\x94\n" }, .{ .bytes = "----------------!" } }),
        fuzz_seed.encode(&.{ .{ .bytes = "const alpha = 1;\nconst betaValue = computeBeta(2);\n" }, .{ .bytes = "ZZZZ_UNRELATED_LONG_LINE_999999999\nlet betaValue = computeBeta(9)," } }),
        fuzz_seed.encode(&.{ .{ .bytes = "abcdefg\xc3\xa9\n\xe2\x80\x94abcdefgh\n\xff\x80\xe2\x80\n" }, .{ .bytes = "abcdefg\xc3\xa8" } }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzEditFailureHintMatching, &seeds);
    try std.testing.fuzz({}, fuzzEditFailureHintMatching, .{ .corpus = &(seeds ++ @import("fuzz_corpus").edit_failure_hint_matching.*) });
}

test "every saved input of the edit_failure_hint_matching fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").edit_failure_hint_matching, edit_failure_hint_matching_buffer_bytes);
}

const edit_failure_hint_matching_buffer_bytes = 4096;

fn fuzzEditFailureHintMatching(_: void, smith: *std.testing.Smith) anyerror!void {
    var content_buf: [edit_failure_hint_matching_buffer_bytes]u8 = undefined;
    const content = content_buf[0..smith.slice(&content_buf)];
    var old_buf: [512]u8 = undefined;
    const old_string = old_buf[0..smith.slice(&old_buf)];
    if (old_string.len == 0 or std.mem.find(u8, content, old_string) != null) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(not_found_message, try matchFailureMessage(arena, .plain, content, old_string, 0));
    const message = try notFoundMessage(arena, content, old_string);
    try std.testing.expect(message.len <= max_hint_bytes + 512);
    if (std.mem.eql(u8, message, not_found_message)) return;
    try std.testing.expect(hasWordCodepoint(old_string));
    try std.testing.expect(hasWordCodepoint(content));
    const span = (try closestLines(arena, content, old_string)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(span.first <= span.last);
    try std.testing.expect(span.last - span.first + 1 <= max_hint_lines);
    try std.testing.expect(span.end - span.start <= max_hint_bytes);
    try std.testing.expect(span.start == 0 or content[span.start - 1] == '\n');
    const quote_start = (std.mem.find(u8, message, ":\n") orelse return error.TestUnexpectedResult) + ":\n".len;
    const quote_end = std.mem.findLast(u8, message, "\nIf the change is already applied") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, content[span.start..span.end], message[quote_start..quote_end]);
}

fn refSharedContiguousBytes(file_line: []const u8, anchor: []const u8, needed: usize) usize {
    var best: usize = 0;
    for (0..file_line.len) |i| {
        for (0..anchor.len) |j| {
            if (i > 0 and j > 0 and file_line[i - 1] == anchor[j - 1]) continue;
            var k: usize = 0;
            while (i + k < file_line.len and j + k < anchor.len and file_line[i + k] == anchor[j + k]) k += 1;
            if (k <= best or k < needed) continue;
            var s = i;
            var e = i + k;
            while (s < e and (file_line[s] & 0xc0) == 0x80) s += 1;
            var lead = e -| 1;
            while (lead > s and e - lead < 4 and (file_line[lead] & 0xc0) == 0x80) lead -= 1;
            if (e > s and lead + (std.unicode.utf8ByteSequenceLength(file_line[lead]) catch 1) > e) e = lead;
            if (e - s >= needed and e - s > best and hasWordCodepoint(file_line[s..e])) best = e - s;
        }
    }
    return best;
}

test "edit_failure_hint word check, contiguous matching, UTF-8 boundaries, and multi-line fallback" {
    try std.testing.expect(!hasWordCodepoint(""));
    try std.testing.expect(!hasWordCodepoint("_-! ~{}[]();:,./\\\x00\x7f"));
    try std.testing.expect(!hasWordCodepoint("\xc2\x80\xc2\xbf"));
    try std.testing.expect(!hasWordCodepoint("\xe2\x80\x80\xe2\x80\x94\xe2\x81\xaf")); // U+2000..U+206F
    try std.testing.expect(!hasWordCodepoint("\xe2\x94\x80\xe2\x96\x9f")); // U+2500..U+259F
    try std.testing.expect(!hasWordCodepoint("\xe3\x80\x80\xe3\x80\xbf")); // U+3000..U+303F
    try std.testing.expect(!hasWordCodepoint("\xef\xbf\xbd")); // U+FFFD
    try std.testing.expect(!hasWordCodepoint("\xff\x80\xe2\x80\xc0\x80")); // invalid UTF-8
    try std.testing.expect(hasWordCodepoint("a"));
    try std.testing.expect(hasWordCodepoint("Z"));
    try std.testing.expect(hasWordCodepoint("7"));
    try std.testing.expect(hasWordCodepoint("\xff\xc3\x80")); // U+00C0 after invalid byte
    try std.testing.expect(hasWordCodepoint("\xe1\xbf\xbf")); // U+1FFF
    try std.testing.expect(hasWordCodepoint("\xe2\x81\xb0")); // U+2070
    try std.testing.expect(hasWordCodepoint("\xe2\x93\xbf")); // U+24FF
    try std.testing.expect(hasWordCodepoint("\xe2\x96\xa0")); // U+25A0
    try std.testing.expect(hasWordCodepoint("\xe2\xbf\xbf")); // U+2FFF
    try std.testing.expect(hasWordCodepoint("\xe3\x81\x80")); // U+3040
    try std.testing.expect(hasWordCodepoint("\xef\xbf\xbc")); // U+FFFC
    try std.testing.expect(hasWordCodepoint("\xef\xbf\xbe")); // U+FFFE

    var budget: usize = 32 * mib;
    // Fifth hit of uniform probe "0000" yields the exact 8-byte interior match.
    try std.testing.expectEqual(@as(usize, 8), sharedContiguousBytes("0000,0000,0000,0000,12300004", "Q12300004567WXYZ", 8, &budget));
    // Uniform-byte 2-endpoint jump aligns left, right, and pure interior runs.
    try std.testing.expectEqual(@as(usize, 11), sharedContiguousBytes("x" ++ text_utils.repeat("a", 10) ++ "z", "x" ++ text_utils.repeat("a", 12) ++ "y", 8, &budget));
    try std.testing.expectEqual(@as(usize, 11), sharedContiguousBytes("z" ++ text_utils.repeat("a", 10) ++ "y", "x" ++ text_utils.repeat("a", 12) ++ "y", 8, &budget));
    try std.testing.expectEqual(@as(usize, 21), sharedContiguousBytes("z" ++ text_utils.repeat("a", 21) ++ "z", text_utils.repeat("a", 42), 21, &budget));
    try std.testing.expectEqual(@as(usize, 2048), sharedContiguousBytes("Z" ++ text_utils.repeat("A", 2048) ++ text_utils.repeat("B", 2046) ++ "W", "X" ++ text_utils.repeat("A", 2048) ++ text_utils.repeat("C", 2046) ++ "Y", 2048, &budget));
    // UTF-8 inward trim drops split trailing and leading multi-byte sequences before checking floors.
    try std.testing.expectEqual(@as(usize, 0), sharedContiguousBytes("abcdefg\xc3\xa9", "abcdefg\xc3\xa8", 8, &budget));
    try std.testing.expectEqual(@as(usize, 8), sharedContiguousBytes("abcdefgh\xc3\xa9", "abcdefgh\xc3\xa8", 8, &budget));
    try std.testing.expectEqual(@as(usize, 0), sharedContiguousBytes("\xe2\x80\x94abcdefg", "\xe3\x80\x94abcdefg", 8, &budget));
    try std.testing.expectEqual(@as(usize, 8), sharedContiguousBytes("\xe2\x80\x94abcdefgh", "\xe3\x80\x94abcdefgh", 8, &budget));
    try std.testing.expectEqual(@as(usize, 0), sharedContiguousBytes("abcdefg\xf0\x9f\x98\x80", "abcdefg\xf0\x9f\x98\x81", 8, &budget));
    try std.testing.expectEqual(@as(usize, 8), sharedContiguousBytes("x" ++ text_utils.repeat("\xc3\x80", 4) ++ "y", "z" ++ text_utils.repeat("\xc3\x80", 4) ++ "w", 8, &budget));
    // Punctuation-only matched run is rejected even when both lines contain a word codepoint.
    try std.testing.expectEqual(@as(usize, 0), sharedContiguousBytes("--------a", "--------b", 8, &budget));
    // Small budget stops cleanly without underflow.
    var tiny: usize = 3;
    try std.testing.expectEqual(@as(usize, 0), sharedContiguousBytes("abcdefghijklmnop", "abcdefghijklmnop", 8, &tiny));
    try std.testing.expectEqual(@as(usize, 0), tiny);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Punctuation-only banners stay hintless across both voting and lone-line paths.
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, "----------------\n----------------\n", "----------------\n----------------!"));
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, "\xe2\x80\x94\xe2\x80\x94\xe2\x80\x94\xe2\x80\x94\n", "\xe2\x80\x94\xe2\x80\x94\xe2\x80\x94\xe2\x80\x94!"));
    // 4097-byte anchor is skipped while 4096-byte interior anchor matches.
    const line4096 = "Z" ++ text_utils.repeat("A", 2048) ++ text_utils.repeat("B", 2046) ++ "W\n";
    try std.testing.expect(std.mem.startsWith(u8, try notFoundMessage(arena, line4096, "X" ++ text_utils.repeat("A", 2048) ++ text_utils.repeat("C", 2046) ++ "Y"), "edit_file failed: old_string not found in file; the closest match is line 1."));
    try std.testing.expectEqualStrings(not_found_message, try notFoundMessage(arena, line4096, "X" ++ text_utils.repeat("A", 2048) ++ text_utils.repeat("C", 2047) ++ "Y"));
    // Multi-line fallback: equal-length ties and duplicates keep the earliest line.
    const tie_file = "header\nalphaUniqueOne\nbetaUniqueTwo!\nfooter\n";
    const tie_span = (try closestLines(arena, tie_file, "alphaUniqueTwo\nbetaUniqueOne!")).?;
    try std.testing.expectEqual(@as(usize, 1), tie_span.first);
    const dedup_span = (try closestLines(arena, "h1\nh2\nconst targetGamma = 1;\n", "UNRELATED_MISS_LINE\nUNRELATED_MISS_LINE\nlet targetGamma = 9,")).?;
    try std.testing.expectEqual(@as(usize, 0), dedup_span.first);
    try std.testing.expectEqual(@as(usize, 2), dedup_span.last);
}

test "edit_failure_hint deterministic seeded oracle matches reference matcher" {
    var prng: std.Random.DefaultPrng = .init(0x5eedb812);
    const rand = prng.random();
    const alphabets = [_][]const u8{
        "ab01-",
        "0a\xc3\xa8\xa9\xe2\x80\x94\xff",
        "abcdefgh01234567_-!",
    };
    var fl_buf: [96]u8 = undefined;
    var an_buf: [64]u8 = undefined;
    for (0..2000) |case_idx| {
        const alpha = alphabets[case_idx % alphabets.len];
        const an_len = rand.intRangeAtMost(usize, 8, an_buf.len);
        const fl_len = rand.intRangeAtMost(usize, 0, fl_buf.len);
        for (an_buf[0..an_len]) |*b| b.* = alpha[rand.uintLessThan(usize, alpha.len)];
        for (fl_buf[0..fl_len]) |*b| b.* = alpha[rand.uintLessThan(usize, alpha.len)];
        if (fl_len >= 8 and rand.boolean()) {
            const copy_len = rand.intRangeAtMost(usize, 4, @min(an_len, fl_len));
            const src = rand.uintLessThan(usize, an_len - copy_len + 1);
            const dst = rand.uintLessThan(usize, fl_len - copy_len + 1);
            @memcpy(fl_buf[dst..][0..copy_len], an_buf[src..][0..copy_len]);
        }
        const required = @max(min_shared_bytes, @divCeil(an_len, min_shared_divisor));
        const needed = rand.intRangeAtMost(usize, required, an_len);
        var budget: usize = 32 * mib;
        const got = sharedContiguousBytes(fl_buf[0..fl_len], an_buf[0..an_len], needed, &budget);
        const expected = refSharedContiguousBytes(fl_buf[0..fl_len], an_buf[0..an_len], needed);
        try std.testing.expectEqual(expected, got);
    }
}

test "an edit copied from tool output that escaped a carried tag edits the file's tag (D93)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "doc.md", "intro\n<scoped-rules from=\"a\">old rule</scoped-rules>\nend\n");
    try createFile(&tmp, "html.md", "&lt;scoped-rules> as text\n<scoped-rules> as tag\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);

    // What read_file showed, copied into both strings.
    const copied_call: types.ToolCall = .{
        .id = "edit-copied",
        .name = "edit_file",
        .arguments_json = try editArgumentsJson(
            arena,
            "doc.md",
            "&lt;scoped-rules from=\"a\">old rule&lt;/scoped-rules>",
            "&lt;scoped-rules from=\"a\">new rule&lt;/scoped-rules>",
        ),
    };
    const copied = try expectPrepared(arena, copied_call, try evaluatePolicy(arena, root, copied_call));
    try std.testing.expectEqualStrings("intro\n<scoped-rules from=\"a\">new rule</scoped-rules>\nend\n", copied.after_content);

    // Text the file really holds escaped is matched as it is first.
    const literal_call: types.ToolCall = .{
        .id = "edit-literal",
        .name = "edit_file",
        .arguments_json = try editArgumentsJson(arena, "html.md", "&lt;scoped-rules> as text", "&lt;scoped-rules> kept as text"),
    };
    const literal = try expectPrepared(arena, literal_call, try evaluatePolicy(arena, root, literal_call));
    try std.testing.expectEqualStrings("&lt;scoped-rules> kept as text\n<scoped-rules> as tag\n", literal.after_content);

    // Neither form matching still fails as before.
    const missing_call: types.ToolCall = .{
        .id = "edit-missing-tag",
        .name = "edit_file",
        .arguments_json = try editArgumentsJson(arena, "doc.md", "&lt;scoped-rules from=\"b\">", "x"),
    };
    const failure = try expectSemanticFailure(arena, missing_call, try evaluatePolicy(arena, root, missing_call));
    try std.testing.expect(std.mem.find(u8, failure, "old_string not found in file") != null);
}

test "prepare emits explicit empty and no-change notices" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "same.txt", "same\n");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);

    const empty_args = try writeArgumentsJson(arena, "empty.txt", "");
    const empty_call: types.ToolCall = .{
        .id = "write-empty",
        .name = "write_file",
        .arguments_json = empty_args,
    };
    const empty_policy = try evaluatePolicy(arena, root, empty_call);
    const empty = try expectPrepared(arena, empty_call, empty_policy);
    try std.testing.expectEqual(@as(usize, 0), empty.preview.additions);
    try std.testing.expectEqual(@as(usize, 0), empty.preview.deletions);
    try std.testing.expectEqual(@as(usize, 1), empty.preview.lines.len);
    try std.testing.expectEqual(diff_mod.PreviewOp.notice, empty.preview.lines[0].op);
    try std.testing.expectEqualStrings("empty file", empty.preview.lines[0].text);

    const same_args = try writeArgumentsJson(arena, "same.txt", "same\n");
    const same_call: types.ToolCall = .{
        .id = "write-same",
        .name = "write_file",
        .arguments_json = same_args,
    };
    const same_policy = try evaluatePolicy(arena, root, same_call);
    const same = try expectPrepared(arena, same_call, same_policy);
    try std.testing.expectEqual(@as(usize, 0), same.preview.additions);
    try std.testing.expectEqual(@as(usize, 0), same.preview.deletions);
    try std.testing.expectEqualStrings("no content changes", same.preview.lines[0].text);
}

test "prepare terminal-encodes hostile path and preview content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const hostile_path = "name\x1b[31m\nfile.txt";
    const hostile_content = "line\x1b[31mred\x1b[0m\n";
    const arguments = try writeArgumentsJson(arena, hostile_path, hostile_content);
    const call: types.ToolCall = .{
        .id = "write-hostile",
        .name = "write_file",
        .arguments_json = arguments,
    };
    const policy = try evaluatePolicy(arena, root, call);

    const prepared = try expectPrepared(arena, call, policy);

    try expectTerminalSafe(prepared.display_path);
    try std.testing.expect(!std.mem.eql(u8, hostile_path, prepared.display_path));
    for (prepared.preview.lines) |line| try expectTerminalSafe(line.text);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, hostile_path, .{}),
    );
}

test "prepare enforces independent preimage and postimage caps" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);

    const oversized_preimage = try arena.alloc(u8, max_content_bytes + 1);
    @memset(oversized_preimage, 'x');
    try createFile(&tmp, "oversized.txt", oversized_preimage);
    const preimage_call: types.ToolCall = .{
        .id = "oversized-preimage",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "oversized.txt", "new"),
    };
    const preimage_policy = try evaluatePolicy(arena, root, preimage_call);
    try std.testing.expectEqualStrings(
        file_too_large_message,
        try expectSemanticFailure(arena, preimage_call, preimage_policy),
    );

    const maximum_preimage = try arena.alloc(u8, max_content_bytes);
    @memset(maximum_preimage, 'x');
    maximum_preimage[0] = 'a';
    try createFile(&tmp, "maximum.txt", maximum_preimage);
    const postimage_call: types.ToolCall = .{
        .id = "oversized-postimage",
        .name = "edit_file",
        .arguments_json = try editArgumentsJson(arena, "maximum.txt", "a", "aa"),
    };
    const postimage_policy = try evaluatePolicy(arena, root, postimage_call);
    try std.testing.expectEqualStrings(
        edited_file_too_large_message,
        try expectSemanticFailure(arena, postimage_call, postimage_policy),
    );
    var buf: [edit_range.max_token_bytes]u8 = undefined;
    const canonical = try io_mod.dirRealpathAlloc(arena, tmp.dir, "maximum.txt");
    const token = testRangeToken(canonical, maximum_preimage, 1, 1, &buf);
    const guarded: types.ToolCall = .{
        .id = "oversized-guarded-postimage",
        .name = "edit_file",
        .arguments_json = try editRangeArgumentsJson(arena, "maximum.txt", token, "a", "aa"),
    };
    try std.testing.expectEqualStrings(edited_file_too_large_message, try expectSemanticFailure(arena, guarded, try evaluatePolicy(arena, root, guarded)));
}

test "prepare hashes exact raw JSON bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const call_a: types.ToolCall = .{
        .id = "hash-a",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"same\"}",
    };
    const call_b: types.ToolCall = .{
        .id = "hash-b",
        .name = "write_file",
        .arguments_json = "{ \"content\": \"same\", \"path\": \"note.txt\" }",
    };
    const policy_a = try evaluatePolicy(arena, root, call_a);
    const policy_b = try evaluatePolicy(arena, root, call_b);
    const prepared_a = try expectPrepared(arena, call_a, policy_a);
    const prepared_b = try expectPrepared(arena, call_b, policy_b);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(call_a.arguments_json);
    try std.testing.expectEqualSlices(u8, &hasher.finalResult(), &prepared_a.arguments_hash);
    try std.testing.expect(!std.mem.eql(
        u8,
        &prepared_a.arguments_hash,
        &prepared_b.arguments_hash,
    ));
}

test "prepare rejects call target and authority identity mismatches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "a.txt", "a");
    try createFile(&tmp, "b.txt", "b");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const call_a: types.ToolCall = .{
        .id = "target-a",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "a.txt", "new"),
    };
    const policy_a = try evaluatePolicy(arena, root, call_a);
    const call_b: types.ToolCall = .{
        .id = "target-b",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "b.txt", "new"),
    };
    try std.testing.expectEqualStrings(
        "file mutation preparation failed: approved target no longer matches the call",
        try expectSemanticFailure(arena, call_b, policy_a),
    );

    var changed_anchor = policy_a;
    changed_anchor.anchor.identity.inode +%= 1;
    try std.testing.expectEqualStrings(
        "file mutation preparation failed: approved filesystem identity changed",
        try expectSemanticFailure(arena, call_a, changed_anchor),
    );

    try createFile(&tmp, "replacement.txt", "replacement");
    try tmp.dir.rename("replacement.txt", tmp.dir, "a.txt", std.testing.io);
    try std.testing.expectEqualStrings(
        "file mutation preparation failed: approved filesystem identity changed",
        try expectSemanticFailure(arena, call_a, policy_a),
    );
}

test "prepare rejects an intermediate-directory retarget" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "approved", .default_dir);
    try tmp.dir.createDir(std.testing.io, "other", .default_dir);
    {
        var approved = try tmp.dir.openDir(std.testing.io, "approved", .{});
        defer approved.close(std.testing.io);
        var file = try approved.createFile(std.testing.io, "note.txt", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "approved");
    }
    {
        var other = try tmp.dir.openDir(std.testing.io, "other", .{});
        defer other.close(std.testing.io);
        var file = try other.createFile(std.testing.io, "note.txt", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "other");
    }

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const call: types.ToolCall = .{
        .id = "retarget",
        .name = "edit_file",
        .arguments_json = try editArgumentsJson(arena, "approved/note.txt", "approved", "new"),
    };
    const policy = try evaluatePolicy(arena, root, call);

    try tmp.dir.rename("approved", tmp.dir, "approved-old", std.testing.io);
    try tmp.dir.symLink(std.testing.io, "other", "approved", .{ .is_directory = true });

    try std.testing.expectEqualStrings(
        "file mutation preparation failed: approved target no longer matches the call",
        try expectSemanticFailure(arena, call, policy),
    );
}

test "preimage read of a target swapped for a FIFO after the stat fails as changed without hanging" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const fifo_c = struct {
        extern "c" fn mkfifoat(dirfd: c_int, path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const SwapForFifo = struct {
        fn run(dir: std.Io.Dir, name: []const u8) void {
            dir.deleteFile(std.testing.io, name) catch @panic("deleting the target failed");
            var name_z: [256:0]u8 = undefined;
            @memcpy(name_z[0..name.len], name);
            name_z[name.len] = 0;
            if (fifo_c.mkfifoat(dir.handle, &name_z, 0o600) != 0) {
                @panic("creating the FIFO failed");
            }
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "target.txt",
        .data = "same\n",
    });
    const root = try workspaceRoot(alloc, tmp);
    defer alloc.free(root);
    const target_path = try std.Io.Dir.path.join(alloc, &.{ root, "target.txt" });
    defer alloc.free(target_path);
    const target_z = try alloc.allocSentinel(u8, target_path.len, 0);
    defer alloc.free(target_z);
    @memcpy(target_z, target_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: types.ToolCall = .{
        .id = "tst2288-u1",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "target.txt", "same\n"),
    };
    const policy = try evaluatePolicy(arena, root, call);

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

    after_target_stat_hook_for_test = &SwapForFifo.run;
    defer after_target_stat_hook_for_test = null;

    try std.testing.expectEqualStrings(
        identity_changed_message,
        try expectSemanticFailure(arena, call, policy),
    );
    try std.testing.expect(!released_by_helper.load(.seq_cst));
}

/// Replaces the file `name` in `tmp` with a FIFO. Returns its absolute path,
/// owned by `alloc`.
fn replaceWithFifo(alloc: Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![:0]u8 {
    try tmp.dir.deleteFile(io_mod.getIo(), name);
    const root = try workspaceRoot(alloc, tmp.*);
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, name });
    defer alloc.free(path);
    const path_z = try alloc.allocSentinel(u8, path.len, 0);
    errdefer alloc.free(path_z);
    @memcpy(path_z, path);
    try testing_fifo.makeFifo(path_z.ptr);
    return path_z;
}

test "validateTargetEntry refuses a target swapped for a FIFO without hanging" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "target.txt", .data = "same\n" });
    const identity = observedFileIdentity(tmp.dir, "target.txt") orelse return error.TestUnexpectedResult;

    const fifo_z = try replaceWithFifo(alloc, &tmp, "target.txt");
    defer alloc.free(fifo_z);
    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo_z.ptr);
    defer guard.finish();

    try std.testing.expectEqual(
        TargetEntryValidation.changed,
        validateTargetEntry(tmp.dir, "target.txt", identity),
    );
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
}

test "observedFileIdentity reads a target swapped for a FIFO as absent without hanging" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "target.txt", .data = "same\n" });

    const fifo_z = try replaceWithFifo(alloc, &tmp, "target.txt");
    defer alloc.free(fifo_z);
    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo_z.ptr);
    defer guard.finish();

    try std.testing.expect(observedFileIdentity(tmp.dir, "target.txt") == null);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
}

test "prepare rejects a corrupted permission target proof" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const call: types.ToolCall = .{
        .id = "corrupted-proof-prepare",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "new.txt", "new"),
    };
    const policy = try evaluatePolicy(arena, root, call);

    var corrupted_components = try arena.dupe(
        file_mutation_contract.PathSpan,
        policy.anchor.relative_components,
    );
    corrupted_components[0].start = policy.anchor.path_end;
    var corrupted_policy = policy;
    corrupted_policy.anchor.relative_components = corrupted_components;

    try std.testing.expectEqualStrings(
        target_mismatch_message,
        try expectSemanticFailure(arena, call, corrupted_policy),
    );
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "new.txt", .{}),
    );
}

const TestPreparedMutation = struct {
    input: file_mutation_contract.FileMutationInput,
    policy: PolicyEvaluatedFileTargets,
    prepared: PreparedFileMutation,
};

fn prepareForApply(
    alloc: Allocator,
    workspace_root: []const u8,
    call: types.ToolCall,
) !TestPreparedMutation {
    const input = try decodeTestMutationInput(alloc, call);
    const result = try testing_permissions.evaluateFileMutationTargets(
        alloc,
        workspace_root,
        input,
        .ask,
        .{},
        &.{},
        &.{},
    );
    const policy = switch (result) {
        .evaluated => |evaluated| evaluated,
        .target_resolution_failure, .policy_denied => return error.UnexpectedPolicyFailure,
    };
    return .{
        .input = input,
        .policy = policy,
        .prepared = switch (try prepare(alloc, call, input, policy, .plain)) {
            .prepared => |prepared| prepared,
            .semantic_failure => return error.UnexpectedSemanticFailure,
        },
    };
}

fn executionAuthorization(
    prepared: TestPreparedMutation,
) file_mutation_contract.FileExecutionAuthorization {
    return .{
        .input = prepared.input,
        .policy_targets = prepared.policy,
        .prepared = prepared.prepared,
    };
}

fn expectApplyRejected(
    result: ApplyResult,
    reason: ApplyRejectionReason,
) !ApplyRejection {
    return switch (result) {
        .rejected => |rejected| blk: {
            try std.testing.expectEqual(reason, rejected.reason);
            break :blk rejected;
        },
        .committed => error.UnexpectedCommittedMutation,
    };
}

fn readTestFile(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    sub_path: []const u8,
) ![]u8 {
    var file = try tmp.dir.openFile(std.testing.io, sub_path, .{});
    defer file.close(std.testing.io);
    return io_mod.readFileToEnd(alloc, &file, max_content_bytes + 1);
}

test "apply atomically installs reviewed bytes and returns typed commit metadata" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "apply-write",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "nested/new.txt", "reviewed\n"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const result = try apply(
        call_alloc,
        result_alloc,
        call,
        executionAuthorization(prepared),
        &cancel_flag,
    );

    const committed_handoff = switch (result) {
        .committed => |handoff| handoff,
        .rejected => return error.UnexpectedRejectedMutation,
    };
    try std.testing.expectEqualStrings(
        prepared.prepared.target_path,
        committed_handoff.tracker.raw_path,
    );
    try std.testing.expectEqual(
        file_mutation_contract.Kind.write,
        committed_handoff.tracker.kind,
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        committed_handoff.tracker.previous_content,
    );
    try std.testing.expectEqual(
        prepared.prepared.preview.additions,
        committed_handoff.preview.additions,
    );

    const installed = try readTestFile(call_alloc, &tmp, "nested/new.txt");
    try std.testing.expectEqualStrings("reviewed\n", installed);
}

test "apply installs reviewed bytes beneath an authorized external anchor" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "external", .default_dir);
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(
        call_alloc,
        tmp.dir,
        "workspace",
    );
    const external = try io_mod.dirRealpathAlloc(
        call_alloc,
        tmp.dir,
        "external",
    );
    const target_path = try std.Io.Dir.path.join(
        call_alloc,
        &.{ external, "nested/new.txt" },
    );
    const call: types.ToolCall = .{
        .id = "apply-external",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(
            call_alloc,
            target_path,
            "reviewed\n",
        ),
    };
    const prepared = try prepareForApply(call_alloc, workspace, call);
    try std.testing.expectEqual(
        .external,
        prepared.policy.anchor.scope,
    );
    var cancel_flag = std.atomic.Value(bool).init(false);

    const result = try apply(
        call_alloc,
        result_alloc,
        call,
        executionAuthorization(prepared),
        &cancel_flag,
    );

    try std.testing.expect(result == .committed);
    const installed = try readTestFile(
        call_alloc,
        &tmp,
        "external/nested/new.txt",
    );
    try std.testing.expectEqualStrings("reviewed\n", installed);
}

test "apply rejects binding mismatches before allocation or filesystem access" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owner.deinit();
    const owner_alloc = owner.allocator();
    const root = try workspaceRoot(owner_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "binding",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(owner_alloc, "new.txt", "new"),
    };
    const prepared = try prepareForApply(owner_alloc, root, call);

    var failing_call = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    var failing_result = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    const call_alloc = failing_call.allocator();
    const result_alloc = failing_result.allocator();
    var cancel_flag = std.atomic.Value(bool).init(false);
    const authorization: file_mutation_contract.FileExecutionAuthorization = .{
        .input = prepared.input,
        .policy_targets = prepared.policy,
        .prepared = null,
    };

    const rejected = try expectApplyRejected(
        try apply(
            call_alloc,
            result_alloc,
            call,
            authorization,
            &cancel_flag,
        ),
        .binding_mismatch,
    );
    try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
    try std.testing.expectEqual(@as(usize, 0), failing_call.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 0), failing_result.allocated_bytes);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "new.txt", .{}),
    );
}

test "apply rejects a corrupted prepared policy proof before mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "corrupted-proof-apply",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "new.txt", "new"),
    };
    var prepared = try prepareForApply(call_alloc, root, call);
    var corrupted_components = try call_alloc.dupe(
        file_mutation_contract.PathSpan,
        prepared.policy.anchor.relative_components,
    );
    corrupted_components[0].start = prepared.policy.anchor.path_end;
    var corrupted_policy = prepared.policy;
    corrupted_policy.anchor.relative_components = corrupted_components;
    prepared.policy = corrupted_policy;
    prepared.prepared.policy_targets = corrupted_policy;

    var cancel_flag = std.atomic.Value(bool).init(false);
    const rejected = try expectApplyRejected(
        try apply(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
        ),
        .binding_mismatch,
    );
    try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "new.txt", .{}),
    );
}

test "apply allocation failure before rename leaves target unchanged" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try createFile(&tmp, "note.txt", "old");
    var owner = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer owner.deinit();
    const call_alloc = owner.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "allocation-failure",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "note.txt", "new"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 3 },
    );
    var test_state = StageTestState{};
    var cancel_flag = std.atomic.Value(bool).init(false);

    try std.testing.expectError(
        error.OutOfMemory,
        applyWithTestControls(
            call_alloc,
            failing.allocator(),
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .ctx = &test_state, .after_stage = mutateAfterStage },
        ),
    );
    try std.testing.expect(!test_state.reached);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    const unchanged = try readTestFile(call_alloc, &tmp, "note.txt");
    try std.testing.expectEqualStrings("old", unchanged);
    try expectNoStageFiles(root);
}

test "apply rejects stale absent targets and stale existing preimages" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "existing.txt", "old");
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);

    const missing_call: types.ToolCall = .{
        .id = "stale-absent",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "missing.txt", "new"),
    };
    const missing_prepared = try prepareForApply(call_alloc, root, missing_call);
    try createFile(&tmp, "missing.txt", "raced");
    var cancel_flag = std.atomic.Value(bool).init(false);
    _ = try expectApplyRejected(
        try apply(
            call_alloc,
            result_alloc,
            missing_call,
            executionAuthorization(missing_prepared),
            &cancel_flag,
        ),
        .stale_preimage,
    );
    const raced = try readTestFile(call_alloc, &tmp, "missing.txt");
    try std.testing.expectEqualStrings("raced", raced);

    const existing_call: types.ToolCall = .{
        .id = "stale-existing",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "existing.txt", "new"),
    };
    const existing_prepared = try prepareForApply(call_alloc, root, existing_call);
    {
        var file = try tmp.dir.openFile(std.testing.io, "existing.txt", .{ .mode = .write_only });
        defer file.close(std.testing.io);
        try file.setLength(std.testing.io, 0);
        try file.writeStreamingAll(std.testing.io, "changed");
    }
    _ = try expectApplyRejected(
        try apply(
            call_alloc,
            result_alloc,
            existing_call,
            executionAuthorization(existing_prepared),
            &cancel_flag,
        ),
        .stale_preimage,
    );
    const changed = try readTestFile(call_alloc, &tmp, "existing.txt");
    try std.testing.expectEqualStrings("changed", changed);
}

test "apply rejects replaced anchors and existing parents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "workspace/parent", .default_dir);
    try createFile(&tmp, "workspace/parent/note.txt", "old");
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(call_alloc, tmp.dir, "workspace");
    const call: types.ToolCall = .{
        .id = "replace-anchor",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "parent/note.txt", "new"),
    };
    const prepared = try prepareForApply(call_alloc, workspace, call);

    try tmp.dir.rename("workspace", tmp.dir, "workspace-old", std.testing.io);
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    var cancel_flag = std.atomic.Value(bool).init(false);
    _ = try expectApplyRejected(
        try apply(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
        ),
        .traversal_changed,
    );
    const anchor_unchanged = try readTestFile(call_alloc, &tmp, "workspace-old/parent/note.txt");
    try std.testing.expectEqualStrings("old", anchor_unchanged);

    try tmp.dir.rename("workspace", tmp.dir, "workspace-empty", std.testing.io);
    try tmp.dir.rename("workspace-old", tmp.dir, "workspace", std.testing.io);
    const parent_call: types.ToolCall = .{
        .id = "replace-parent",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "parent/note.txt", "new"),
    };
    const parent_prepared = try prepareForApply(call_alloc, workspace, parent_call);
    try tmp.dir.rename("workspace/parent", tmp.dir, "workspace/parent-old", std.testing.io);
    try tmp.dir.createDir(std.testing.io, "workspace/parent", .default_dir);
    _ = try expectApplyRejected(
        try apply(
            call_alloc,
            result_alloc,
            parent_call,
            executionAuthorization(parent_prepared),
            &cancel_flag,
        ),
        .traversal_changed,
    );
    const parent_unchanged = try readTestFile(call_alloc, &tmp, "workspace/parent-old/note.txt");
    try std.testing.expectEqualStrings("old", parent_unchanged);
}

const CreatedParentReplacement = enum {
    none,
    shallow,
    deep,
};

const StageTestState = struct {
    reached: bool = false,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    workspace_root: ?[]const u8 = null,
    replace_created_parent: CreatedParentReplacement = .none,
    replace_temp: bool = false,
    mutate_temp: bool = false,
    add_blocker: bool = false,
};

fn mutateAfterStage(
    ctx: ?*anyopaque,
    parent: std.Io.Dir,
    temp_name: []const u8,
) anyerror!void {
    const state: *StageTestState = @ptrCast(@alignCast(ctx.?));
    state.reached = true;
    if (state.replace_created_parent != .none) {
        var root = std.Io.Dir.openDirAbsolute(
            std.testing.io,
            state.workspace_root.?,
            .{},
        ) catch return error.TestControlFailed;
        defer root.close(std.testing.io);
        switch (state.replace_created_parent) {
            .none => unreachable,
            .shallow => {
                root.rename("one", root, "one-original", std.testing.io) catch
                    return error.TestControlFailed;
                root.createDir(std.testing.io, "one", .default_dir) catch
                    return error.TestControlFailed;
            },
            .deep => {
                root.rename("one/two", root, "one/two-original", std.testing.io) catch
                    return error.TestControlFailed;
                root.createDir(std.testing.io, "one/two", .default_dir) catch
                    return error.TestControlFailed;
            },
        }
    }
    if (state.replace_temp) {
        parent.rename(temp_name, parent, ".removed-stage", std.testing.io) catch return error.TestControlFailed;
        parent.deleteFile(std.testing.io, ".removed-stage") catch return error.TestControlFailed;
        var replacement = parent.createFile(std.testing.io, temp_name, .{
            .truncate = false,
            .exclusive = true,
        }) catch return error.TestControlFailed;
        defer replacement.close(std.testing.io);
        replacement.writeStreamingAll(std.testing.io, "foreign") catch return error.TestControlFailed;
    }
    if (state.mutate_temp) {
        var staged = parent.openFile(std.testing.io, temp_name, .{
            .mode = .write_only,
            .follow_symlinks = false,
            .resolve_beneath = true,
        }) catch return error.TestControlFailed;
        defer staged.close(std.testing.io);
        staged.writeStreamingAll(std.testing.io, "tampered") catch return error.TestControlFailed;
        staged.sync(std.testing.io) catch return error.TestControlFailed;
    }
    if (state.add_blocker) {
        var blocker = parent.createFile(std.testing.io, "blocker", .{
            .truncate = false,
            .exclusive = true,
        }) catch return error.TestControlFailed;
        blocker.close(std.testing.io);
    }
    if (state.cancel_flag) |cancel_flag| cancel_flag.store(true, .seq_cst);
}

const StageChunkTestState = struct {
    cancel_flag: *std.atomic.Value(bool),
    chunk_count: usize = 0,
};

fn cancelAfterFirstStageChunk(
    ctx: ?*anyopaque,
    _: usize,
) anyerror!void {
    const state: *StageChunkTestState = @ptrCast(@alignCast(ctx.?));
    state.chunk_count += 1;
    if (state.chunk_count == 1) state.cancel_flag.store(true, .seq_cst);
}

fn replaceTargetAfterFinalPreimageRead(
    _: ?*anyopaque,
    parent: std.Io.Dir,
    target_name: []const u8,
) anyerror!void {
    parent.rename(
        target_name,
        parent,
        "reviewed-target",
        std.testing.io,
    ) catch return error.TestControlFailed;
    var replacement = parent.createFile(std.testing.io, target_name, .{
        .truncate = false,
        .exclusive = true,
    }) catch return error.TestControlFailed;
    defer replacement.close(std.testing.io);
    replacement.writeStreamingAll(std.testing.io, "old") catch
        return error.TestControlFailed;
}

const MoveParentTestState = struct {
    tmp: *std.testing.TmpDir,
    reached: bool = false,
};

fn moveParentForTest(state: *MoveParentTestState) !void {
    state.reached = true;
    state.tmp.dir.rename(
        "parent",
        state.tmp.dir,
        "moved-parent",
        std.testing.io,
    ) catch return error.TestControlFailed;
    state.tmp.dir.createDir(std.testing.io, "parent", .default_dir) catch
        return error.TestControlFailed;
    createFile(state.tmp, "parent/existing.txt", "replacement") catch
        return error.TestControlFailed;
}

fn moveParentAfterFinalPreimageRead(
    ctx: ?*anyopaque,
    _: std.Io.Dir,
    _: []const u8,
) anyerror!void {
    const state: *MoveParentTestState = @ptrCast(@alignCast(ctx.?));
    try moveParentForTest(state);
}

fn moveParentAfterFinalValidation(ctx: ?*anyopaque) anyerror!void {
    const state: *MoveParentTestState = @ptrCast(@alignCast(ctx.?));
    try moveParentForTest(state);
}

test "apply rejects replaced staged sources without deleting foreign replacements" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "replace-stage",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "new.txt", "reviewed"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = StageTestState{ .replace_temp = true };

    _ = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .ctx = &test_state, .after_stage = mutateAfterStage },
        ),
        .staged_source_changed,
    );
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "new.txt", .{}),
    );

    var root_dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer root_dir.close(std.testing.io);
    var iterator = root_dir.iterate();
    var found_foreign = false;
    while (try iterator.next(std.testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".fx-stage-")) {
            const foreign = try readTestFile(call_alloc, &tmp, entry.name);
            try std.testing.expectEqualStrings("foreign", foreign);
            found_foreign = true;
        }
    }
    try std.testing.expect(found_foreign);
}

test "apply rejects in-place staged content changes before rename" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "mutate-stage",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "new.txt", "reviewed"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = StageTestState{ .mutate_temp = true };

    _ = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .ctx = &test_state, .after_stage = mutateAfterStage },
        ),
        .staged_source_changed,
    );
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "new.txt", .{}),
    );

    var root_dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
    defer root_dir.close(std.testing.io);
    var iterator = root_dir.iterate();
    while (try iterator.next(std.testing.io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".fx-stage-"));
    }
}

test "apply rejects a target pathname replaced during final preimage validation" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try createFile(&tmp, "existing.txt", "old");
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "replace-target-during-read",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(
            call_alloc,
            "existing.txt",
            "new",
        ),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);

    _ = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .after_final_preimage_read = replaceTargetAfterFinalPreimageRead },
        ),
        .stale_preimage,
    );

    const replacement = try readTestFile(call_alloc, &tmp, "existing.txt");
    try std.testing.expectEqualStrings("old", replacement);
    const reviewed = try readTestFile(call_alloc, &tmp, "reviewed-target");
    try std.testing.expectEqualStrings("old", reviewed);
    try expectNoStageFiles(root);
}

test "apply rejects a parent moved during final preimage validation" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "parent", .default_dir);
    try createFile(&tmp, "parent/existing.txt", "old");
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "move-parent-during-final-read",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(
            call_alloc,
            "parent/existing.txt",
            "new",
        ),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = MoveParentTestState{ .tmp = &tmp };

    _ = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{
                .ctx = &test_state,
                .after_final_preimage_read = moveParentAfterFinalPreimageRead,
            },
        ),
        .traversal_changed,
    );

    try std.testing.expect(test_state.reached);
    const canonical = try readTestFile(
        call_alloc,
        &tmp,
        "parent/existing.txt",
    );
    try std.testing.expectEqualStrings("replacement", canonical);
    const moved = try readTestFile(
        call_alloc,
        &tmp,
        "moved-parent/existing.txt",
    );
    try std.testing.expectEqualStrings("old", moved);
    try expectNoStageFiles(root);
}

test "apply commits through a parent moved after final validation" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "parent", .default_dir);
    try createFile(&tmp, "parent/existing.txt", "old");
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "move-parent-after-final-validation",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(
            call_alloc,
            "parent/existing.txt",
            "new",
        ),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = MoveParentTestState{ .tmp = &tmp };

    const result = try applyWithTestControls(
        call_alloc,
        result_alloc,
        call,
        executionAuthorization(prepared),
        &cancel_flag,
        .{
            .ctx = &test_state,
            .after_final_validation = moveParentAfterFinalValidation,
        },
    );

    const committed = switch (result) {
        .committed => |handoff| handoff,
        .rejected => return error.UnexpectedRejectedMutation,
    };
    try std.testing.expect(test_state.reached);
    try std.testing.expectEqualStrings(
        "parent/existing.txt",
        committed.preview.path,
    );
    const canonical = try readTestFile(
        call_alloc,
        &tmp,
        "parent/existing.txt",
    );
    try std.testing.expectEqualStrings("replacement", canonical);
    const moved = try readTestFile(
        call_alloc,
        &tmp,
        "moved-parent/existing.txt",
    );
    try std.testing.expectEqualStrings("new", moved);
    try expectNoStageFiles(root);
}

test "apply observes cancellation between bounded stage writes" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const content = try call_alloc.alloc(u8, 128 * 1024);
    @memset(content, 'x');
    const call: types.ToolCall = .{
        .id = "cancel-stage-chunk",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(
            call_alloc,
            "one/two/new.txt",
            content,
        ),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = StageChunkTestState{ .cancel_flag = &cancel_flag };

    const rejected = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{
                .ctx = &test_state,
                .after_write_chunk = cancelAfterFirstStageChunk,
            },
        ),
        .cancelled,
    );

    try std.testing.expectEqual(@as(usize, 1), test_state.chunk_count);
    try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "one", .{}),
    );
    try expectNoStageFiles(root);
}

test "apply rejects replacement of transaction-created parent directories" {
    inline for ([_]CreatedParentReplacement{ .shallow, .deep }) |replacement| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer result_arena_state.deinit();
        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();
        const root = try workspaceRoot(call_alloc, tmp);
        const call: types.ToolCall = .{
            .id = switch (replacement) {
                .none => unreachable,
                .shallow => "replace-created-shallow",
                .deep => "replace-created-deep",
            },
            .name = "write_file",
            .arguments_json = try writeArgumentsJson(
                call_alloc,
                "one/two/new.txt",
                "reviewed",
            ),
        };
        const prepared = try prepareForApply(call_alloc, root, call);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var test_state = StageTestState{
            .workspace_root = root,
            .replace_created_parent = replacement,
        };

        const rejected = try expectApplyRejected(
            try applyWithTestControls(
                call_alloc,
                result_alloc,
                call,
                executionAuthorization(prepared),
                &cancel_flag,
                .{ .ctx = &test_state, .after_stage = mutateAfterStage },
            ),
            .traversal_changed,
        );

        try std.testing.expectEqual(@as(usize, 2), rejected.created_parent_residue.len);
        try std.testing.expect(
            rejected.created_parent_residue[0].path_end >
                rejected.created_parent_residue[1].path_end,
        );
        try std.testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(std.testing.io, "one/two/new.txt", .{}),
        );
        const moved_target = switch (replacement) {
            .none => unreachable,
            .shallow => "one-original/two/new.txt",
            .deep => "one/two-original/new.txt",
        };
        try std.testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(std.testing.io, moved_target, .{}),
        );
        try expectNoStageFiles(root);
    }
}

test "apply cancellation removes its temp and newly created parents" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try createFile(&tmp, "keep.txt", "keep");
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "cancel-clean",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "one/two/new.txt", "reviewed"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = StageTestState{ .cancel_flag = &cancel_flag };

    const rejected = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .ctx = &test_state, .after_stage = mutateAfterStage },
        ),
        .cancelled,
    );
    try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
    const keep = try readTestFile(call_alloc, &tmp, "keep.txt");
    try std.testing.expectEqualStrings("keep", keep);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "one", .{}),
    );
    try expectNoStageFiles(root);
}

test "apply returns deepest-first bounded residue when created parents are not empty" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "cancel-residue",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "one/two/new.txt", "reviewed"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var test_state = StageTestState{
        .cancel_flag = &cancel_flag,
        .add_blocker = true,
    };

    const rejected = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .ctx = &test_state, .after_stage = mutateAfterStage },
        ),
        .cancelled,
    );
    try std.testing.expectEqual(@as(usize, 2), rejected.created_parent_residue.len);
    try std.testing.expect(
        rejected.created_parent_residue[0].path_end >
            rejected.created_parent_residue[1].path_end,
    );
    for (rejected.created_parent_residue) |residue| {
        try std.testing.expectEqual(
            ParentCleanupResidueReason.not_empty,
            residue.reason,
        );
    }
    const blocker = try readTestFile(call_alloc, &tmp, "one/two/blocker");
    try std.testing.expectEqualStrings("", blocker);
}

test "apply preserves the existing destination mode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "mode.txt", "old");
    {
        var file = try tmp.dir.openFile(std.testing.io, "mode.txt", .{});
        defer file.close(std.testing.io);
        try file.setPermissions(
            std.testing.io,
            std.Io.File.Permissions.fromMode(0o640),
        );
    }
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "mode",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "mode.txt", "new"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const result = try apply(
        call_alloc,
        result_alloc,
        call,
        executionAuthorization(prepared),
        &cancel_flag,
    );
    try std.testing.expect(result == .committed);
    const stat = try tmp.dir.statFile(
        std.testing.io,
        "mode.txt",
        .{ .follow_symlinks = false },
    );
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o640),
        stat.permissions.toMode() & 0o777,
    );
}

test "approved mutation cannot apply twice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "single-use-proof",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "new.txt", "reviewed"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);

    const first = try apply(
        call_alloc,
        result_alloc,
        call,
        executionAuthorization(prepared),
        &cancel_flag,
    );
    try std.testing.expect(first == .committed);
    try std.testing.expectError(
        error.ResultContractViolation,
        apply(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
        ),
    );
    const installed = try readTestFile(call_alloc, &tmp, "new.txt");
    try std.testing.expectEqualStrings("reviewed", installed);
}

test "apply commit handoff remains valid after the call owner is destroyed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer result_arena_state.deinit();
    const result_alloc = result_arena_state.allocator();
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    const call_alloc = call_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "result-lifetime",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "new.txt", "reviewed"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    const result = try apply(
        call_alloc,
        result_alloc,
        call,
        executionAuthorization(prepared),
        &cancel_flag,
    );
    const committed_handoff = switch (result) {
        .committed => |handoff| handoff,
        .rejected => return error.UnexpectedRejectedMutation,
    };

    call_arena_state.deinit();

    try std.testing.expectEqualStrings("new.txt", committed_handoff.preview.path);
    try std.testing.expect(
        std.mem.endsWith(u8, committed_handoff.tracker.raw_path, "new.txt"),
    );
    try std.testing.expectEqual(
        file_mutation_contract.Kind.write,
        committed_handoff.tracker.kind,
    );
}

test "2090_U4: verifyFreshness on absent target creates no parent directories and leaks nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const call: types.ToolCall = .{
        .id = "2090-u4",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "missing/sub/new.txt", "hello"),
    };
    const prepared = try prepareForApply(arena, root, call);
    try std.testing.expect(std.meta.activeTag(prepared.prepared.preimage) == .absent);

    const rejection = verifyFreshness(call, executionAuthorization(prepared));
    try std.testing.expect(rejection != null);
    try std.testing.expectEqual(ApplyRejectionReason.traversal_changed, rejection.?.reason);
    try std.testing.expectError(error.FileNotFound, tmp.dir.openDir(std.testing.io, "missing", .{}));
}

fn editRangeArgumentsJson(
    alloc: Allocator,
    path: []const u8,
    range_token: []const u8,
    old_string: []const u8,
    new_string: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"path\":");
    try text_utils.writeJsonCompact(path, &out.writer);
    try out.writer.writeAll(",\"edit_range\":");
    try text_utils.writeJsonCompact(range_token, &out.writer);
    try out.writer.writeAll(",\"old_string\":");
    try text_utils.writeJsonCompact(old_string, &out.writer);
    try out.writer.writeAll(",\"new_string\":");
    try text_utils.writeJsonCompact(new_string, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn testRangeToken(
    canonical_path: []const u8,
    content: []const u8,
    start_line: usize,
    line_count: usize,
    buf: *[edit_range.max_token_bytes]u8,
) []const u8 {
    var hash: edit_range.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &hash, .{});
    const token = edit_range.create(canonical_path, hash, start_line, line_count).?;
    return edit_range.format(token, buf);
}

test "edit_range guards the exact text only, including line endings and deletion" {
    const path = "/workspace/note";
    const Case = struct { content: []const u8, old: []const u8, new: []const u8, want: []const u8 };
    const lf = "one\ntwo\nthree\n";
    const crlf = "one\r\ntwo\r\nthree\r\n";
    for ([_]Case{
        .{ .content = lf, .old = "two", .new = "TWO", .want = "one\nTWO\nthree\n" },
        .{ .content = lf, .old = "two\n", .new = "TWO\n", .want = "one\nTWO\nthree\n" },
        .{ .content = lf, .old = "two\n", .new = "\n", .want = "one\n\nthree\n" },
        .{ .content = lf, .old = "two\n", .new = "", .want = "one\nthree\n" },
        .{ .content = crlf, .old = "two", .new = "TWO", .want = "one\r\nTWO\r\nthree\r\n" },
        .{ .content = crlf, .old = "two\r\n", .new = "TWO\n", .want = "one\r\nTWO\nthree\r\n" },
        .{ .content = crlf, .old = "two\r\n", .new = "TWO\r\n", .want = "one\r\nTWO\r\nthree\r\n" },
        .{ .content = crlf, .old = "two\r\n", .new = "", .want = "one\r\nthree\r\n" },
        .{ .content = "one\ntwo", .old = "two", .new = "TWO", .want = "one\nTWO" },
        .{ .content = "one\ntwo", .old = "two", .new = "", .want = "one\n" },
    }) |case| {
        var hash: types.ContentHash = undefined;
        std.crypto.hash.sha2.Sha256.hash(case.content, &hash, .{});
        var buf: [edit_range.max_token_bytes]u8 = undefined;
        const result = try deriveEditPostimage(std.testing.allocator, .{
            .path = @constCast(path),
            .old_string = @constCast(case.old),
            .new_string = @constCast(case.new),
            .edit_range = @constCast(testRangeToken(path, case.content, 2, 1, &buf)),
        }, path, .{ .present = .{ .content = case.content, .content_hash = hash } }, .plain);
        const after = switch (result) {
            .content => |bytes| bytes,
            .semantic_failure => return error.UnexpectedSemanticFailure,
        };
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(case.want, after);
    }
}

test "edit_range rejects overlapping matches even within one verified line" {
    const content = "ababa";
    const path = "/workspace/note";
    var hash: types.ContentHash = undefined;
    std.crypto.hash.sha2.Sha256.hash(content, &hash, .{});
    var buf: [edit_range.max_token_bytes]u8 = undefined;
    const result = try deriveEditPostimage(std.testing.allocator, .{
        .path = @constCast(path),
        .old_string = @constCast("aba"),
        .new_string = @constCast("x"),
        .edit_range = @constCast(testRangeToken(path, content, 1, 1, &buf)),
    }, path, .{ .present = .{ .content = content, .content_hash = hash } }, .plain);
    switch (result) {
        .content => |after| {
            std.testing.allocator.free(after);
            return error.AmbiguousEditApplied;
        },
        .semantic_failure => |reason| try std.testing.expect(std.mem.find(u8, reason, "not unique") != null),
    }
}

test "edit_range prepare and apply guard unique text, preserve separators, delete on empty, and reject stale or wrong-path tokens without disclosure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try workspaceRoot(alloc, tmp);
    defer alloc.free(root);

    const dup_lf = "dup();\nsecond: dup();\ndup();\n";
    const crlf_content = "first\r\nsecond\r\nthird\r\n";
    const no_eof_content = "head\ntail";
    const secret_content = "api_key = TOP_SECRET_RANGE_TOKEN\n";
    try createFile(&tmp, "dup.txt", dup_lf);
    try createFile(&tmp, "copy.txt", dup_lf);
    try createFile(&tmp, "crlf.txt", crlf_content);
    try createFile(&tmp, "noeof.txt", no_eof_content);
    try createFile(&tmp, "secret.txt", secret_content);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dup_canonical = try io_mod.dirRealpathAlloc(arena, tmp.dir, "dup.txt");
    const crlf_canonical = try io_mod.dirRealpathAlloc(arena, tmp.dir, "crlf.txt");
    const noeof_canonical = try io_mod.dirRealpathAlloc(arena, tmp.dir, "noeof.txt");

    // The token cannot make repeated text unique or move a match into its span.
    var dup_buf: [edit_range.max_token_bytes]u8 = undefined;
    const dup_token = testRangeToken(dup_canonical, dup_lf, 2, 1, &dup_buf);
    for ([_][]const u8{ "dup();", "second: dup();\ndup();", "dup();\nsecond:" }) |old| {
        const rejected: types.ToolCall = .{
            .id = "range-ambiguous-or-crossing",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "dup.txt", dup_token, old, "changed();"),
        };
        const policy = try evaluatePolicy(arena, root, rejected);
        const failure = try expectSemanticFailure(arena, rejected, policy);
        const reason = if (std.mem.eql(u8, old, "dup();")) "not unique" else "outside edit_range";
        try std.testing.expect(std.mem.find(u8, failure, reason) != null);
    }
    {
        const call: types.ToolCall = .{
            .id = "range-dup",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "dup.txt", dup_token, "second: dup();", "changed();"),
        };
        const prepared = try prepareForApply(arena, root, call);
        try std.testing.expectEqualStrings("dup();\nchanged();\ndup();\n", prepared.prepared.after_content);
        var cancel_flag = std.atomic.Value(bool).init(false);
        const applied = try apply(arena, arena, call, executionAuthorization(prepared), &cancel_flag);
        try std.testing.expect(applied == .committed);
        const disk = try readTestFile(alloc, &tmp, "dup.txt");
        defer alloc.free(disk);
        try std.testing.expectEqualStrings("dup();\nchanged();\ndup();\n", disk);
    }

    // 2. Stale token (same file after commit) is refused without writing.
    {
        const call: types.ToolCall = .{
            .id = "range-stale",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "dup.txt", dup_token, "changed();", "stale();"),
        };
        const policy = try evaluatePolicy(arena, root, call);
        const failure = try expectSemanticFailureWithDetail(arena, call, policy, .file_lines);
        try std.testing.expectEqualStrings(edit_range_mismatch_message, failure);
        try std.testing.expect(std.mem.find(u8, failure, "changed();") == null);
    }

    // 3. Wrong-path token (even when copy.txt has identical content) is refused.
    {
        const call: types.ToolCall = .{
            .id = "range-wrong-path",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "copy.txt", dup_token, "second: dup();", "hijack();"),
        };
        const policy = try evaluatePolicy(arena, root, call);
        const failure = try expectSemanticFailureWithDetail(arena, call, policy, .file_lines);
        try std.testing.expectEqualStrings(edit_range_mismatch_message, failure);
    }

    // 4. Failed range edit never discloses target contents even with .file_lines detail.
    {
        const call: types.ToolCall = .{
            .id = "range-no-leak",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "secret.txt", dup_token, "second: dup();", "x"),
        };
        const policy = try evaluatePolicy(arena, root, call);
        const failure = try expectSemanticFailureWithDetail(arena, call, policy, .file_lines);
        try std.testing.expectEqualStrings(edit_range_mismatch_message, failure);
        try std.testing.expect(std.mem.find(u8, failure, "TOP_SECRET_RANGE_TOKEN") == null);
    }

    // 5. CRLF preservation and empty-string deletion.
    var crlf_buf: [edit_range.max_token_bytes]u8 = undefined;
    const crlf_token = testRangeToken(crlf_canonical, crlf_content, 2, 1, &crlf_buf);
    {
        const call: types.ToolCall = .{
            .id = "range-crlf",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "crlf.txt", crlf_token, "second", "SECOND"),
        };
        const policy = try evaluatePolicy(arena, root, call);
        const prepared = try expectPrepared(arena, call, policy);
        try std.testing.expectEqualStrings("first\r\nSECOND\r\nthird\r\n", prepared.after_content);
    }
    {
        const call: types.ToolCall = .{
            .id = "range-delete",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "crlf.txt", crlf_token, "second\r\n", ""),
        };
        const policy = try evaluatePolicy(arena, root, call);
        const prepared = try expectPrepared(arena, call, policy);
        try std.testing.expectEqualStrings("first\r\nthird\r\n", prepared.after_content);
    }

    // 6. EOF without trailing newline is preserved.
    var noeof_buf: [edit_range.max_token_bytes]u8 = undefined;
    const noeof_token = testRangeToken(noeof_canonical, no_eof_content, 2, 1, &noeof_buf);
    {
        const call: types.ToolCall = .{
            .id = "range-noeof",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "noeof.txt", noeof_token, "tail", "TAIL"),
        };
        const policy = try evaluatePolicy(arena, root, call);
        const prepared = try expectPrepared(arena, call, policy);
        try std.testing.expectEqualStrings("head\nTAIL", prepared.after_content);
    }

    // 7. Mid-flight disk modification between prepare and apply is caught by preimage revalidation.
    {
        const call: types.ToolCall = .{
            .id = "range-racy-apply",
            .name = "edit_file",
            .arguments_json = try editRangeArgumentsJson(arena, "noeof.txt", noeof_token, "tail", "TAIL"),
        };
        const prepared = try prepareForApply(arena, root, call);
        try createFile(&tmp, "noeof.txt", "head\nconcurrent_change");
        var cancel_flag = std.atomic.Value(bool).init(false);
        const applied = try apply(arena, arena, call, executionAuthorization(prepared), &cancel_flag);
        try std.testing.expect(applied == .rejected);
        try std.testing.expectEqual(ApplyRejectionReason.stale_preimage, applied.rejected.reason);
        const disk = try readTestFile(alloc, &tmp, "noeof.txt");
        defer alloc.free(disk);
        try std.testing.expectEqualStrings("head\nconcurrent_change", disk);
    }
}
fn prepareUnreadableWrite(alloc: Allocator, tmp: *std.testing.TmpDir) !void {
    try createFile(tmp, "cloud.txt", "old\n");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: types.ToolCall = .{ .id = "unreadable", .name = "write_file", .arguments_json = try writeArgumentsJson(arena, "cloud.txt", "new\n") };
    const policy = try evaluatePolicy(arena, try workspaceRoot(arena, tmp.*), call);
    const input = try decodeTestMutationInput(arena, call);
    io_mod.stat_check_for_test = &@import("../shared/dataless_policy_probe.zig").failCloudStat;
    defer io_mod.stat_check_for_test = null;
    if (prepare(arena, call, input, policy, .plain)) |result| switch (result) {
        .prepared => return error.TestUnexpectedResult,
        .semantic_failure => {},
    } else |_| {}
}
test "a write never replaces a target whose preimage could not be read" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try prepareUnreadableWrite(std.testing.allocator, &tmp);
    const old = try readTestFile(std.testing.allocator, &tmp, "cloud.txt");
    defer std.testing.allocator.free(old);
    try std.testing.expectEqualStrings("old\n", old);
}

test "apply surfaces AccessDenied for read-only 0444 file and 0555 parent directory" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();

    inline for (.{ "edit_file", "write_file" }) |tool_name| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try createFile(&tmp, "readonly.txt", "before\n");
        try tmp.dir.setFilePermissions(zio, "readonly.txt", .fromMode(0o444), .{});
        defer tmp.dir.setFilePermissions(zio, "readonly.txt", .fromMode(0o644), .{}) catch {};

        var call_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer result_arena_state.deinit();
        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();
        const root = try workspaceRoot(call_alloc, tmp);
        const args = if (comptime std.mem.eql(u8, tool_name, "edit_file"))
            try editArgumentsJson(call_alloc, "readonly.txt", "before", "after")
        else
            try writeArgumentsJson(call_alloc, "readonly.txt", "after\n");
        const call: types.ToolCall = .{
            .id = "ro-file-" ++ tool_name,
            .name = tool_name,
            .arguments_json = args,
        };
        const prepared = try prepareForApply(call_alloc, root, call);
        var cancel_flag = std.atomic.Value(bool).init(false);

        const rejected = try expectApplyRejected(
            try apply(call_alloc, result_alloc, call, executionAuthorization(prepared), &cancel_flag),
            .{ .io_failure = error.AccessDenied },
        );
        try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
        try expectNoStageFiles(root);
        const disk = try readTestFile(alloc, &tmp, "readonly.txt");
        defer alloc.free(disk);
        try std.testing.expectEqualStrings("before\n", disk);
    }

    const euid = if (comptime builtin.target.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
    if (euid != 0) {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(zio, "locked");
        try createFile(&tmp, "locked/target.txt", "before\n");
        try tmp.dir.setFilePermissions(zio, "locked", .fromMode(0o555), .{});
        defer tmp.dir.setFilePermissions(zio, "locked", .fromMode(0o755), .{}) catch {};

        var call_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer call_arena_state.deinit();
        var result_arena_state = std.heap.ArenaAllocator.init(alloc);
        defer result_arena_state.deinit();
        const call_alloc = call_arena_state.allocator();
        const result_alloc = result_arena_state.allocator();
        const root = try workspaceRoot(call_alloc, tmp);
        const call: types.ToolCall = .{
            .id = "ro-dir-write",
            .name = "write_file",
            .arguments_json = try writeArgumentsJson(call_alloc, "locked/target.txt", "after\n"),
        };
        const prepared = try prepareForApply(call_alloc, root, call);
        var cancel_flag = std.atomic.Value(bool).init(false);

        const rejected = try expectApplyRejected(
            try apply(call_alloc, result_alloc, call, executionAuthorization(prepared), &cancel_flag),
            .{ .io_failure = error.AccessDenied },
        );
        try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
        try expectNoStageFiles(root);
        const disk = try readTestFile(alloc, &tmp, "locked/target.txt");
        defer alloc.free(disk);
        try std.testing.expectEqualStrings("before\n", disk);
    }
}

test "applyWithTestControls threads exact injected error across hooks and keeps error.Canceled distinct from cancel_flag" {
    const alloc = std.testing.allocator;
    const Hook = enum {
        after_write_chunk,
        after_stage,
        after_final_preimage_read,
        after_final_validation,
    };
    const Injected = struct {
        err: anyerror,

        fn failChunk(ctx: ?*anyopaque, _: usize) anyerror!void {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return self.err;
        }

        fn failDir(ctx: ?*anyopaque, _: std.Io.Dir, _: []const u8) anyerror!void {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return self.err;
        }

        fn failFinal(ctx: ?*anyopaque) anyerror!void {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return self.err;
        }
    };
    const errors = [_]anyerror{
        error.NoSpaceLeft,
        error.ReadOnlyFileSystem,
        error.InputOutput,
    };
    inline for (@typeInfo(Hook).@"enum".field_names) |hook_name| {
        const hook: Hook = @field(Hook, hook_name);
        for (errors) |injected_err| {
            var tmp = std.testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            try createFile(&tmp, "target.txt", "initial\n");

            var call_arena_state = std.heap.ArenaAllocator.init(alloc);
            defer call_arena_state.deinit();
            var result_arena_state = std.heap.ArenaAllocator.init(alloc);
            defer result_arena_state.deinit();
            const call_alloc = call_arena_state.allocator();
            const result_alloc = result_arena_state.allocator();
            const root = try workspaceRoot(call_alloc, tmp);
            const call: types.ToolCall = .{
                .id = "inject-" ++ hook_name,
                .name = "write_file",
                .arguments_json = try writeArgumentsJson(call_alloc, "target.txt", "updated\n"),
            };
            const prepared = try prepareForApply(call_alloc, root, call);
            var cancel_flag = std.atomic.Value(bool).init(false);
            var injected: Injected = .{ .err = injected_err };
            var controls: ApplyTestControls = .{ .ctx = &injected };
            switch (hook) {
                .after_write_chunk => controls.after_write_chunk = Injected.failChunk,
                .after_stage => controls.after_stage = Injected.failDir,
                .after_final_preimage_read => controls.after_final_preimage_read = Injected.failDir,
                .after_final_validation => controls.after_final_validation = Injected.failFinal,
            }

            const rejected = try expectApplyRejected(
                try applyWithTestControls(
                    call_alloc,
                    result_alloc,
                    call,
                    executionAuthorization(prepared),
                    &cancel_flag,
                    controls,
                ),
                .{ .io_failure = injected_err },
            );
            try std.testing.expectEqual(@as(usize, 0), rejected.created_parent_residue.len);
            try expectNoStageFiles(root);
            const disk = try readTestFile(alloc, &tmp, "target.txt");
            defer alloc.free(disk);
            try std.testing.expectEqualStrings("initial\n", disk);
        }
    }

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try createFile(&tmp, "target.txt", "initial\n");

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer call_arena_state.deinit();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const result_alloc = result_arena_state.allocator();
    const root = try workspaceRoot(call_alloc, tmp);
    const call: types.ToolCall = .{
        .id = "inject-io-canceled",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(call_alloc, "target.txt", "updated\n"),
    };
    const prepared = try prepareForApply(call_alloc, root, call);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var injected: Injected = .{ .err = error.Canceled };

    const rejected = try expectApplyRejected(
        try applyWithTestControls(
            call_alloc,
            result_alloc,
            call,
            executionAuthorization(prepared),
            &cancel_flag,
            .{ .ctx = &injected, .after_write_chunk = Injected.failChunk },
        ),
        .{ .io_failure = error.Canceled },
    );
    try std.testing.expect(std.meta.activeTag(rejected.reason) != .cancelled);
    try expectNoStageFiles(root);
}

test "verifyFreshness allows unchanged no-op write on 0444 read-only file" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const zio = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try createFile(&tmp, "readonly.txt", "same\n");
    try tmp.dir.setFilePermissions(zio, "readonly.txt", .fromMode(0o444), .{});
    defer tmp.dir.setFilePermissions(zio, "readonly.txt", .fromMode(0o644), .{}) catch {};

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try workspaceRoot(arena, tmp);
    const call: types.ToolCall = .{
        .id = "ro-noop-freshness",
        .name = "write_file",
        .arguments_json = try writeArgumentsJson(arena, "readonly.txt", "same\n"),
    };
    const prepared = try prepareForApply(arena, root, call);
    try std.testing.expect(file_mutation_contract.preparedMutationIsNoop(prepared.prepared));
    try std.testing.expect(verifyFreshness(call, executionAuthorization(prepared)) == null);
}
