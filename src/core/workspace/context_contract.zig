const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const io_mod = @import("../shared/io.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const types = @import("../shared/types.zig");
const context_limits = @import("../config/context_limits.zig");
const pathing = @import("pathing.zig");
const workspace_access = @import("workspace_access.zig");

const Allocator = std.mem.Allocator;

pub const ContentSha256 = [std.crypto.hash.sha2.Sha256.digest_length]u8;

pub const RootReference = union(enum) {
    none,
    active: ContentSha256,
    unverified,
    stale,
};

pub const ActiveRootRule = struct {
    path: []const u8,
    content_sha256: ContentSha256,
    stamp: u64 = 0,
};

pub const OwnedActiveRootRule = struct {
    path: []u8,
    content_sha256: ContentSha256,
    stamp: u64 = 0,

    pub fn view(self: OwnedActiveRootRule) ActiveRootRule {
        return .{
            .path = self.path,
            .content_sha256 = self.content_sha256,
            .stamp = self.stamp,
        };
    }

    pub fn dupe(self: OwnedActiveRootRule, alloc: Allocator) Allocator.Error!OwnedActiveRootRule {
        const path = try alloc.dupe(u8, self.path);
        return .{
            .path = path,
            .content_sha256 = self.content_sha256,
            .stamp = self.stamp,
        };
    }

    pub fn deinit(self: *OwnedActiveRootRule, alloc: Allocator) void {
        alloc.free(self.path);
        self.* = undefined;
    }
};

const reused_rule_marker_prefix = "\" same-as=\"";
const elided_read_rule_text = "Already read in full above; these rules apply to this scope.";

fn writeScopedRulePrefix(
    writer: *std.Io.Writer,
    workspace_root: []const u8,
    source: []const u8,
    scope: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("<" ++ model_context_encoding.scoped_rules_tag ++ " from=\"");
    try model_context_encoding.writeScalar(writer, pathing.workspaceRelative(workspace_root, source));
    try writer.writeAll("\" scope=\"");
    try model_context_encoding.writeScalar(writer, pathing.workspaceRelative(workspace_root, scope));
}

pub fn writeReusedRuleHeader(
    writer: *std.Io.Writer,
    workspace_root: []const u8,
    source: []const u8,
    scope: []const u8,
    target_rel: []const u8,
) std.Io.Writer.Error!void {
    try writeScopedRulePrefix(writer, workspace_root, source, scope);
    try writer.writeAll(reused_rule_marker_prefix);
    try model_context_encoding.writeScalar(writer, target_rel);
    try writer.writeAll("\">");
}

/// Returns the borrowed `same-as` target attribute for `source` inside
/// `note_text`, or null when `note_text` does not carry a reused-rule header
/// for `source`.
pub fn noteReusedTargetForSource(
    arena: Allocator,
    workspace_root: []const u8,
    note_text: []const u8,
    source: []const u8,
) Allocator.Error!?[]const u8 {
    if (std.mem.find(u8, note_text, reused_rule_marker_prefix) == null) return null;
    const scope = std.Io.Dir.path.dirname(source) orelse return null;
    var prefix: std.Io.Writer.Allocating = .init(arena);
    writeScopedRulePrefix(&prefix.writer, workspace_root, source, scope) catch return error.OutOfMemory;
    prefix.writer.writeAll(reused_rule_marker_prefix) catch return error.OutOfMemory;
    const start = std.mem.find(u8, note_text, prefix.written()) orelse return null;
    const value_start = start + prefix.written().len;
    const value_end = std.mem.findScalarPos(u8, note_text, value_start, '"') orelse return null;
    if (value_end + 1 >= note_text.len or note_text[value_end + 1] != '>') return null;
    return note_text[value_start..value_end];
}

/// Replaces the body of a full scoped-rules block for `source` in `note_text`
/// with a one-line pointer when the same step already read that file in full.
/// `same-as=` headers are unaffected, and rule bodies cannot spoof tags because
/// writers escape them via `model_context_encoding.writeCarriedEscaped`.
/// Returns `note_text` unchanged if no matching full block exists; otherwise an
/// owned slice allocated in `arena`.
pub fn elideScopedRuleBody(
    arena: Allocator,
    workspace_root: []const u8,
    note_text: []const u8,
    source: []const u8,
) Allocator.Error![]const u8 {
    const scope = std.Io.Dir.path.dirname(source) orelse return note_text;
    var open: std.Io.Writer.Allocating = .init(arena);
    writeScopedRulePrefix(&open.writer, workspace_root, source, scope) catch return error.OutOfMemory;
    open.writer.writeAll("\">\n") catch return error.OutOfMemory;
    const open_tag = open.written();
    const close_tag = "\n</" ++ model_context_encoding.scoped_rules_tag ++ ">";
    const start = std.mem.find(u8, note_text, open_tag) orelse return note_text;
    const body_start = start + open_tag.len;
    const body_end = std.mem.findPos(u8, note_text, body_start, close_tag) orelse return note_text;
    return std.mem.concat(arena, u8, &.{
        note_text[0..body_start],
        elided_read_rule_text,
        note_text[body_end..],
    });
}

pub const Limits = struct {
    pub const scoped_rules: usize = 32;
    pub const project_omission_records: usize = 32;
    pub const git_read_budget_ns: i128 = 50 * std.time.ns_per_ms;
    pub const git_metadata_file_bytes: usize = 4096;
    pub const git_config_file_bytes: usize = 16 * 1024;
    pub const git_index_file_bytes: u64 = 16 * 1024;
    pub const git_index_entries: u32 = 32;
};

pub const ProviderError = Allocator.Error || error{
    NoSpaceLeft,
    WriteFailed,
};

const GatheredContribution = struct {
    provider_id: []u8,
    content: []u8,
};

pub const TargetKind = enum {
    file,
    directory,
};

pub const ApplicableTarget = struct {
    path: []const u8,
    kind: TargetKind,
};

/// Returns owned target storage whose paths remain owned by `images`.
pub fn applicableTargetsForImages(
    alloc: Allocator,
    images: []const types.ImageAttachment,
) Allocator.Error![]ApplicableTarget {
    if (images.len == 0) return &.{};
    const targets = try alloc.alloc(ApplicableTarget, images.len);
    for (images, targets) |image, *target| {
        target.* = .{ .path = image.path, .kind = .file };
    }
    return targets;
}

/// What a host's attachments bring to a turn's project context: the files the
/// user named by absolute path, and the sources the host could not use as
/// files, such as a remote URI. The runtime delivers them as a note on the
/// turn's own message, not in the instructions, so the instructions stay as
/// the provider cached them. The turn borrows the storage; the host owns it.
pub const AttachedFiles = struct {
    targets: []const ApplicableTarget = &.{},
    omissions: []const ContextOmissionInput = &.{},
    omission_summary: ?ContextOmissionSummary = null,

    pub fn isEmpty(self: AttachedFiles) bool {
        return self.targets.len == 0 and self.omissions.len == 0 and self.omission_summary == null;
    }
};

pub const OmissionReason = enum {
    home_unavailable,
    home_outside_workspace,
    unsafe_target,
    unreadable,
    oversized,
    non_regular,
    symlink,
    selection_cap,
    host_unreadable,
    /// The caller's instruction filter left the file out. Last, so the backing
    /// integers of the earlier reasons stay as they are.
    hook_denied,

    pub fn label(self: OmissionReason) []const u8 {
        return switch (self) {
            .home_unavailable => "home unavailable",
            .home_outside_workspace => "workspace is not below home",
            .unsafe_target => "unsafe target",
            .unreadable => "unreadable rule file",
            .oversized => "oversized rule file",
            .non_regular => "non-regular rule file",
            .symlink => "symlinked rule file",
            .selection_cap => "selection cap",
            .host_unreadable => "host cannot read instruction files",
            .hook_denied => "a hook left it out",
        };
    }
};

/// One project instruction file read through a host. `bytes` is owned by the
/// allocator passed to `InstructionFileReader.read` and holds the first
/// `@min(total_bytes, max_bytes)` bytes.
pub const InstructionFile = struct {
    bytes: []u8,
    total_bytes: u64,
};

pub const InstructionFileError = Allocator.Error || error{
    /// The host has no instruction file access.
    HostUnreadable,
    /// The host failed, timed out, or returned malformed or non-UTF-8 content.
    Unreadable,
    /// The path is outside what the host allows fx to read.
    UnsafePath,
};

/// Reads project instruction files (AGENTS.md) through an embedding host.
pub const InstructionFileReader = struct {
    read_fn: *const fn (Allocator, path: []const u8, max_bytes: usize) InstructionFileError!?InstructionFile,
    /// Largest prefix one read copies; callers never request more.
    max_read_bytes: usize,

    /// Returns null when the file does not exist. The read may block on the host.
    pub fn read(self: InstructionFileReader, alloc: Allocator, path: []const u8, max_bytes: usize) InstructionFileError!?InstructionFile {
        return self.read_fn(alloc, path, max_bytes);
    }
};

/// Where the default provider finds project instruction files.
pub const InstructionFiles = union(enum) {
    /// The local filesystem, with HOME taken from the environment.
    filesystem,
    /// A host workspace. `home` is an absolute host path borrowed from the
    /// composing host for the lifetime of the registry that carries it.
    host: struct {
        home: []const u8,
        reader: InstructionFileReader,
    },
    /// A host workspace exists but cannot read instruction files. The provider
    /// reports the omission instead of silently skipping AGENTS.md.
    host_unreadable,
    /// No workspace exists, so there are no instruction files to read.
    none,

    /// A stamp of the instruction file at `path` as this source reads it, so
    /// a later turn can tell whether the file changed since a context note
    /// delivered it (D93). A local file is stamped by the metadata of the file
    /// the rules come from, through a symlink too, as the indexer stamps its
    /// sources: inode, size, and modification and change times. A host file
    /// has no metadata here, so it is stamped by the bytes the host returns.
    /// Never 0; returns 0 when the file cannot be read.
    pub fn sourceStamp(self: InstructionFiles, alloc: Allocator, path: []const u8) u64 {
        return self.sourceStampChecked(alloc, path) catch 0;
    }

    pub const StampError = Allocator.Error || error{Unreadable};

    /// `sourceStamp`, but 0 only when the file does not exist. A file fx
    /// cannot stamp, such as a link loop or a host read that failed, is
    /// `error.Unreadable`, so a caller does not take it for a deleted one.
    pub fn sourceStampChecked(self: InstructionFiles, alloc: Allocator, path: []const u8) StampError!u64 {
        var hasher = std.hash.Wyhash.init(0);
        switch (self) {
            .filesystem => {
                const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = true }) catch |err| return switch (err) {
                    error.FileNotFound, error.NotDir => 0,
                    else => error.Unreadable,
                };
                const fields = [_]u64{
                    stat.size,
                    @bitCast(@as(i64, @truncate(stat.mtime.nanoseconds))),
                    @bitCast(@as(i64, @truncate(stat.ctime.nanoseconds))),
                    @intCast(stat.inode),
                };
                hasher.update(std.mem.sliceAsBytes(&fields));
            },
            .host => |host_files| {
                const read = host_files.reader.read(alloc, path, host_files.reader.max_read_bytes) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Unreadable,
                };
                const file = read orelse return 0;
                defer alloc.free(file.bytes);
                hasher.update(std.mem.asBytes(&file.total_bytes));
                hasher.update(file.bytes);
            },
            // A host that cannot read files cannot say that one is gone.
            .host_unreadable => return error.Unreadable,
            .none => return 0,
        }
        // 53 bits stay exact for any JSON reader of the saved session.
        return (hasher.final() & ((@as(u64, 1) << 53) - 1)) | 1;
    }
};

test "a host whose files cannot be read stamps no file as missing" {
    const files: InstructionFiles = .host_unreadable;
    try std.testing.expectError(error.Unreadable, files.sourceStampChecked(std.testing.allocator, "/workspace/AGENTS.md"));
    try std.testing.expectEqual(@as(u64, 0), files.sourceStamp(std.testing.allocator, "/workspace/AGENTS.md"));
}

/// Whether the folder holding `path` still resolves to itself, so no folder
/// on the path is a symlink now. A folder that is gone counts as unchanged:
/// the read then finds the file missing.
pub fn folderStillCanonical(arena: Allocator, path: []const u8) Allocator.Error!bool {
    const folder = std.Io.Dir.path.dirname(path) orelse return false;
    const resolved = io_mod.realpathAlloc(arena, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return true,
        else => return false,
    };
    return std.mem.eql(u8, resolved, folder);
}

pub const ContextOmissionInput = struct {
    source: []const u8,
    reason: OmissionReason,
};

pub const ContextOmissionSummary = struct {
    omitted_count: usize,
    reason_counts: [@typeInfo(OmissionReason).@"enum".field_names.len]usize,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
};

pub const ContextOmissionSummaryBuilder = struct {
    omitted_count: usize = 0,
    reason_counts: [@typeInfo(OmissionReason).@"enum".field_names.len]usize = @splat(0),
    hasher: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),

    pub fn add(self: *ContextOmissionSummaryBuilder, source: []const u8, reason: OmissionReason) void {
        self.omitted_count += 1;
        self.reason_counts[@backingInt(reason)] += 1;
        self.hasher.update("fx.context.omission-record\x00");
        self.hasher.update(&.{@backingInt(reason)});
        hashUsize(&self.hasher, source.len);
        self.hasher.update(source);
    }

    pub fn merge(self: *ContextOmissionSummaryBuilder, summary: ContextOmissionSummary) void {
        if (summary.omitted_count == 0) return;
        self.omitted_count += summary.omitted_count;
        for (&self.reason_counts, summary.reason_counts) |*count, additional| count.* += additional;
        self.hasher.update("fx.context.omission-summary\x00");
        hashUsize(&self.hasher, summary.omitted_count);
        for (summary.reason_counts) |count| hashUsize(&self.hasher, count);
        self.hasher.update(&summary.digest);
    }

    pub fn finish(self: *const ContextOmissionSummaryBuilder) ?ContextOmissionSummary {
        if (self.omitted_count == 0) return null;
        var hasher = self.hasher;
        return .{
            .omitted_count = self.omitted_count,
            .reason_counts = self.reason_counts,
            .digest = hasher.finalResult(),
        };
    }
};

fn hashUsize(hasher: *std.crypto.hash.sha2.Sha256, value: usize) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, @intCast(value), .big);
    hasher.update(&bytes);
}

/// Why fx is about to load an instruction file, as hooks name it.
pub const InstructionLoadReason = enum {
    /// The profile, project, or launch-ancestor file, loaded when the context gathers.
    session_start,
    /// A folder file that a tool call's target or an attachment reaches.
    nested_traversal,
};

/// Asks whether an instruction file may load. fx leaves the file out, and records a
/// `hook_denied` omission, when `allow` returns false. `stamp` is the file's `sourceStamp`.
pub const InstructionFilter = struct {
    context: *anyopaque,
    allow: *const fn (context: *anyopaque, path: []const u8, reason: InstructionLoadReason, stamp: u64) bool,
};

/// Asks whether the permission policy lets fx read an instruction file
/// outside the workspace, as it would judge a `read_file` of it with no
/// prompt and no review. Without one, no file outside the workspace loads.
pub const InstructionReadPolicy = struct {
    context: *anyopaque,
    allows: *const fn (context: *anyopaque, path: []const u8) bool,
};

/// The context of a session's instructions. It names no file a turn attaches,
/// since those would change the instructions the provider cached: a turn's
/// attachments reach the model as a note, through `LaterContextInput`
/// (`AttachedFiles`).
pub const InitialContextInput = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    context_limits: context_limits.Values = .{},
    /// Assigned by `Registry` from its composition when routed through it.
    instruction_files: InstructionFiles = .filesystem,
    /// Asked before each instruction file loads. Null loads every file.
    instruction_filter: ?InstructionFilter = null,
};

pub const LaterContextInput = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    targets: []const ApplicableTarget,
    delivered_sources: []const []const u8,
    evaluated_endpoints: []const []const u8,
    /// Delivered sources that may get a reminder when a target reaches them:
    /// rules an earlier turn's note delivered and this turn has not reminded.
    remind_sources: []const []const u8 = &.{},
    /// Attachments the host could not use as files, which the selection
    /// reports with the rules it delivers.
    omissions: []const ContextOmissionInput = &.{},
    omission_summary: ?ContextOmissionSummary = null,
    context_limits: context_limits.Values = .{},
    /// Assigned by `Registry` from its composition when routed through it.
    instruction_files: InstructionFiles = .filesystem,
    /// Asked before each instruction file loads. Null loads every file.
    instruction_filter: ?InstructionFilter = null,
    /// Asked before each instruction file outside the workspace loads.
    outside_read_policy: ?InstructionReadPolicy = null,
    /// Active workspace root `<project-rules>` file currently in context when
    /// unambiguously active and permitted. Null falls back to full delivery.
    active_root: ?ActiveRootRule = null,
    /// Previously delivered full-body in-workspace scoped rule files eligible
    /// for non-chained `same-as=` reuse (checked after `active_root`).
    reusable_rules: []const ActiveRootRule = &.{},
    /// Sources being replaced after an earlier saved note went stale; they
    /// send their full body instead of referencing the active root.
    replaced_sources: []const []const u8 = &.{},
};

/// The stamp (`InstructionFiles.sourceStamp`) of a rule file a selection
/// delivered, taken before fx read it, so an edit made during the read still
/// shows as a change later. A host file's stamp is a read of its own, so the
/// gather keeps the text it sent instead, with stamp 0. Owns `path` and `text`.
pub const RuleStamp = struct {
    path: []u8,
    stamp: u64,
    text: ?[]u8 = null,
};

/// The copy of a rule file that a conversation holds. Borrowed.
pub const HeldRule = struct {
    path: []const u8,
    /// The file's stamp when fx read the copy, or 0 when the file did not exist.
    stamp: u64,
    /// The text fx sent, or null when fx knows only the stamp or root reference.
    text: ?[]const u8,
    content_sha256: ?ContentSha256 = null,
    root_ref: RootReference = .none,
    reused_from: ?[]const u8 = null,
};

/// The rule files a turn checks against the copies the conversation holds.
pub const RuleUpdateInput = struct {
    workspace_root: []const u8,
    held: []const HeldRule,
    active_root_digest: ?ContentSha256 = null,
    context_limits: context_limits.Values = .{},
    /// Assigned by `Registry` from its composition when routed through it.
    instruction_files: InstructionFiles = .filesystem,
    /// Asked before each changed file loads. Null loads every file.
    instruction_filter: ?InstructionFilter = null,
    /// Asked before each changed folder file outside the workspace loads.
    outside_read_policy: ?InstructionReadPolicy = null,
};

/// A rule file's text as fx read it now. Owns `path`, `text`, and `reused_from`.
pub const RuleCopy = struct {
    path: []u8,
    stamp: u64,
    text: ?[]u8 = null,
    content_sha256: ?ContentSha256 = null,
    root_ref: RootReference = .none,
    reused_from: ?[]u8 = null,
};

/// What a turn tells the model about changed rule files. The caller must call
/// deinit with the allocator passed to the provider.
pub const RuleUpdates = struct {
    /// The notes for the turn's message, or null when no file changed.
    content: ?[]u8 = null,
    /// Each file `content` covers, with the stamp of the text it sends.
    note_sources: []RuleStamp = &.{},
    /// The copy the conversation holds from now on, for each file fx read.
    copies: []RuleCopy = &.{},
    /// Files that are gone; the conversation holds no copy of them now.
    removed: [][]u8 = &.{},
    notices: [][]u8 = &.{},

    pub fn deinit(self: *RuleUpdates, alloc: Allocator) void {
        if (self.content) |content| alloc.free(content);
        freeRuleStamps(alloc, self.note_sources);
        freeRuleCopies(alloc, self.copies);
        freeOwnedStrings(alloc, self.removed);
        freeOwnedStrings(alloc, self.notices);
        self.* = .{};
    }
};

/// Owns provider-produced context bytes and delivery-state additions. The
/// caller must call deinit with the allocator passed to the provider.
pub const ProviderContext = struct {
    content: ?[]u8 = null,
    /// One stamp per delivered source, sorted by path.
    rule_stamps: []RuleStamp = &.{},
    /// The text and stamp of each file a later selection delivered, which
    /// becomes the model's copy of it.
    delivered_rules: []RuleCopy = &.{},
    delivered_sources: [][]u8 = &.{},
    evaluated_endpoints: [][]u8 = &.{},
    notices: [][]u8 = &.{},
    /// One reminder line per `reminded_sources` entry: the targets reached
    /// rules from `LaterContextInput.remind_sources` again.
    reminders: ?[]u8 = null,
    reminded_sources: [][]u8 = &.{},
    /// Active workspace root `<project-rules>` file delivered by an initial
    /// gather when its full file was validated and rendered in context.
    active_root: ?OwnedActiveRootRule = null,
    /// True only when a non-initial selection emitted exclusively `same-as=`
    /// references to already-delivered rules with zero omissions or drops.
    /// Defaults to false so mock providers setting `content` stay fail-closed.
    reused_only: bool = false,

    pub fn deinit(self: *ProviderContext, alloc: Allocator) void {
        if (self.content) |content| {
            if (content.len > 0) alloc.free(content);
        }
        if (self.reminders) |reminders| {
            if (reminders.len > 0) alloc.free(reminders);
        }
        freeRuleStamps(alloc, self.rule_stamps);
        freeRuleCopies(alloc, self.delivered_rules);
        freeOwnedStrings(alloc, self.delivered_sources);
        freeOwnedStrings(alloc, self.evaluated_endpoints);
        freeOwnedStrings(alloc, self.notices);
        freeOwnedStrings(alloc, self.reminded_sources);
        if (self.active_root) |*root| root.deinit(alloc);
        self.* = .{};
    }

    pub fn modelVisibleBytes(self: ProviderContext) []const u8 {
        return self.content orelse "";
    }

    pub fn hasUnseenRules(self: ProviderContext) bool {
        return self.content != null and !self.reused_only;
    }
};

/// Owns gathered contribution bytes and provenance. The caller must call
/// deinit with the allocator passed to gatherDefaultSnapshot or dupe.
pub const GatheredContextSnapshot = struct {
    contribution: ?GatheredContribution = null,
    /// The stamp of each rule file the contribution holds, sorted by path.
    rule_stamps: []RuleStamp = &.{},
    delivered_sources: [][]u8 = &.{},
    evaluated_endpoints: [][]u8 = &.{},
    notices: [][]u8 = &.{},
    active_root: ?OwnedActiveRootRule = null,

    pub fn deinit(self: *GatheredContextSnapshot, alloc: Allocator) void {
        if (self.contribution) |contribution| {
            if (contribution.provider_id.len > 0) alloc.free(contribution.provider_id);
            if (contribution.content.len > 0) alloc.free(contribution.content);
        }
        freeRuleStamps(alloc, self.rule_stamps);
        freeOwnedStrings(alloc, self.delivered_sources);
        freeOwnedStrings(alloc, self.evaluated_endpoints);
        freeOwnedStrings(alloc, self.notices);
        if (self.active_root) |*root| root.deinit(alloc);
        self.* = .{};
    }

    pub fn dupe(self: GatheredContextSnapshot, alloc: Allocator) Allocator.Error!GatheredContextSnapshot {
        var result: GatheredContextSnapshot = .{};
        errdefer result.deinit(alloc);
        if (self.contribution) |contribution| {
            result.contribution = try dupeContribution(alloc, contribution);
        }
        result.rule_stamps = try dupeRuleStamps(alloc, self.rule_stamps);
        result.delivered_sources = try dupeOwnedStrings(alloc, self.delivered_sources);
        result.evaluated_endpoints = try dupeOwnedStrings(alloc, self.evaluated_endpoints);
        result.notices = try dupeOwnedStrings(alloc, self.notices);
        if (self.active_root) |root| {
            result.active_root = try root.dupe(alloc);
        }
        return result;
    }

    pub fn modelVisibleBytes(self: GatheredContextSnapshot) []const u8 {
        return if (self.contribution) |contribution| contribution.content else "";
    }
};

pub const DeliveryState = struct {
    delivered_sources: std.ArrayList([]u8) = .empty,
    evaluated_endpoints: std.ArrayList([]u8) = .empty,

    pub fn initFromSnapshot(alloc: Allocator, snapshot: GatheredContextSnapshot) Allocator.Error!DeliveryState {
        var state: DeliveryState = .{};
        errdefer state.deinit(alloc);
        try appendDupedStrings(alloc, &state.delivered_sources, snapshot.delivered_sources);
        try appendDupedStrings(alloc, &state.evaluated_endpoints, snapshot.evaluated_endpoints);
        return state;
    }

    pub fn deinit(self: *DeliveryState, alloc: Allocator) void {
        for (self.delivered_sources.items) |source| alloc.free(source);
        self.delivered_sources.deinit(alloc);
        for (self.evaluated_endpoints.items) |endpoint| alloc.free(endpoint);
        self.evaluated_endpoints.deinit(alloc);
        self.* = .{};
    }

    pub fn clearEvaluatedEndpoints(self: *DeliveryState, alloc: Allocator) void {
        for (self.evaluated_endpoints.items) |endpoint| alloc.free(endpoint);
        self.evaluated_endpoints.clearRetainingCapacity();
    }

    pub fn commit(self: *DeliveryState, alloc: Allocator, selected: *ProviderContext) Allocator.Error!void {
        try self.delivered_sources.ensureUnusedCapacity(alloc, selected.delivered_sources.len);
        try self.evaluated_endpoints.ensureUnusedCapacity(alloc, selected.evaluated_endpoints.len);
        for (selected.delivered_sources) |source| self.delivered_sources.appendAssumeCapacity(source);
        for (selected.evaluated_endpoints) |endpoint| self.evaluated_endpoints.appendAssumeCapacity(endpoint);
        if (selected.delivered_sources.len > 0) alloc.free(selected.delivered_sources);
        if (selected.evaluated_endpoints.len > 0) alloc.free(selected.evaluated_endpoints);
        selected.delivered_sources = &.{};
        selected.evaluated_endpoints = &.{};
    }
};

pub const StaticContextInput = struct {
    project_context: []const u8,
};

pub const HostWorkspaceContext = struct {
    root: []const u8,
    cwd: []const u8,
    home: []const u8,
};

/// How this turn's requests run, beside the model that the turn context already
/// names. Names and switches only: a provider's name, never its binding,
/// endpoint, or credential.
pub const TurnSelectionNames = struct {
    provider: []const u8,
    effort: []const u8,
    fast_mode: bool,
    ultrafast_mode: bool,
};

pub const TransientContextInput = struct {
    workspace_root: []const u8,
    host_workspace: ?HostWorkspaceContext = null,
    access_scope: ?workspace_access.AccessScope = null,
    interactive: bool,
    permission_mode: types.PermissionMode,
    model: []const u8 = "",
    /// The agent's subagents as one runtime note, written by its subagent
    /// host (`Runtime.teamNote` in src/core/subagent/tool_host.zig); null
    /// when it has none.
    subagents: ?[]const u8 = null,
    /// Provider, effort, and speed for the turn context's `model:` line. Null
    /// when the host does not track them, and then only the model is written.
    turn_selection: ?TurnSelectionNames = null,
};

pub const Provider = struct {
    id: []const u8,
    gather_project_context_fn: *const fn (Allocator, InitialContextInput) ProviderError!ProviderContext,
    select_applicable_project_context_fn: *const fn (Allocator, LaterContextInput) ProviderError!ProviderContext,
    append_static_fn: *const fn (StaticContextInput, Allocator, *std.ArrayList(types.ChatMessage)) ProviderError!void,
    append_transient_fn: *const fn (TransientContextInput, Allocator, *std.ArrayList(types.ChatMessage)) ProviderError!void,
    select_rule_updates_fn: *const fn (Allocator, RuleUpdateInput) ProviderError!RuleUpdates = selectNoRuleUpdates,

    pub fn gatherProjectContext(self: Provider, alloc: Allocator, input: InitialContextInput) ProviderError!ProviderContext {
        return self.gather_project_context_fn(alloc, input);
    }

    pub fn selectApplicableProjectContext(self: Provider, alloc: Allocator, input: LaterContextInput) ProviderError!ProviderContext {
        return self.select_applicable_project_context_fn(alloc, input);
    }

    pub fn appendStatic(self: Provider, input: StaticContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.append_static_fn(input, alloc, messages);
    }

    pub fn appendTransient(self: Provider, input: TransientContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.append_transient_fn(input, alloc, messages);
    }
};

fn gather_empty_context(_: Allocator, _: InitialContextInput) ProviderError!ProviderContext {
    return .{};
}

fn append_no_context(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

fn append_no_transient_context(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

pub const empty_provider = Provider{
    .id = "core.empty_context",
    .gather_project_context_fn = gather_empty_context,
    .select_applicable_project_context_fn = selectNoApplicableProjectContext,
    .append_static_fn = append_no_context,
    .append_transient_fn = append_no_transient_context,
};

pub fn selectNoApplicableProjectContext(_: Allocator, _: LaterContextInput) ProviderError!ProviderContext {
    return .{};
}

fn selectNoRuleUpdates(_: Allocator, _: RuleUpdateInput) ProviderError!RuleUpdates {
    return .{};
}

pub const Registry = struct {
    default_provider: Provider,
    /// Every gather and selection routed through this registry reads project
    /// instruction files from this source, so later context matches startup.
    instruction_files: InstructionFiles = .filesystem,

    pub fn defaultProvider(self: Registry) Provider {
        return self.default_provider;
    }

    pub fn gatherDefaultSnapshot(self: Registry, alloc: Allocator, input: InitialContextInput) ProviderError!GatheredContextSnapshot {
        const provider = self.defaultProvider();
        var routed = input;
        routed.instruction_files = self.instruction_files;
        var gathered = try provider.gatherProjectContext(alloc, routed);
        errdefer gathered.deinit(alloc);

        var snapshot: GatheredContextSnapshot = .{
            .rule_stamps = gathered.rule_stamps,
            .delivered_sources = gathered.delivered_sources,
            .evaluated_endpoints = gathered.evaluated_endpoints,
            .notices = gathered.notices,
            .active_root = gathered.active_root,
        };
        gathered.rule_stamps = &.{};
        gathered.delivered_sources = &.{};
        gathered.evaluated_endpoints = &.{};
        gathered.notices = &.{};
        gathered.active_root = null;
        errdefer snapshot.deinit(alloc);

        if (gathered.content) |content| {
            if (content.len > 0) {
                const provider_id = try alloc.dupe(u8, provider.id);
                snapshot.contribution = .{
                    .provider_id = provider_id,
                    .content = content,
                };
                gathered.content = null;
            } else {
                alloc.free(content);
                gathered.content = null;
            }
        }
        return snapshot;
    }

    pub fn selectDefaultApplicableContext(self: Registry, alloc: Allocator, input: LaterContextInput) ProviderError!ProviderContext {
        var routed = input;
        routed.instruction_files = self.instruction_files;
        return self.defaultProvider().selectApplicableProjectContext(alloc, routed);
    }

    pub fn selectDefaultRuleUpdates(self: Registry, alloc: Allocator, input: RuleUpdateInput) ProviderError!RuleUpdates {
        var routed = input;
        routed.instruction_files = self.instruction_files;
        return self.defaultProvider().select_rule_updates_fn(alloc, routed);
    }

    pub fn appendDefaultStatic(self: Registry, input: StaticContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.defaultProvider().appendStatic(input, alloc, messages);
    }

    pub fn appendDefaultTransient(self: Registry, input: TransientContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
        return self.defaultProvider().appendTransient(input, alloc, messages);
    }
};

fn freeOwnedStrings(alloc: Allocator, strings: [][]u8) void {
    for (strings) |string| alloc.free(string);
    if (strings.len > 0) alloc.free(strings);
}

fn freeRuleCopies(alloc: Allocator, copies: []RuleCopy) void {
    for (copies) |copy| {
        alloc.free(copy.path);
        if (copy.text) |text| alloc.free(text);
        if (copy.reused_from) |reused_from| alloc.free(reused_from);
    }
    if (copies.len > 0) alloc.free(copies);
}

fn freeRuleStamps(alloc: Allocator, stamps: []RuleStamp) void {
    for (stamps) |entry| {
        alloc.free(entry.path);
        if (entry.text) |text| alloc.free(text);
    }
    if (stamps.len > 0) alloc.free(stamps);
}

fn dupeRuleStamps(alloc: Allocator, stamps: []const RuleStamp) Allocator.Error![]RuleStamp {
    if (stamps.len == 0) return &.{};
    const result = try alloc.alloc(RuleStamp, stamps.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |entry| {
            alloc.free(entry.path);
            if (entry.text) |text| alloc.free(text);
        }
        alloc.free(result);
    }
    for (stamps, result) |entry, *copy| {
        const path = try alloc.dupe(u8, entry.path);
        errdefer alloc.free(path);
        copy.* = .{ .path = path, .stamp = entry.stamp, .text = if (entry.text) |text| try alloc.dupe(u8, text) else null };
        initialized += 1;
    }
    return result;
}

fn dupeContribution(alloc: Allocator, contribution: GatheredContribution) Allocator.Error!GatheredContribution {
    const provider_id = try alloc.dupe(u8, contribution.provider_id);
    errdefer if (provider_id.len > 0) alloc.free(provider_id);
    const content = try alloc.dupe(u8, contribution.content);
    return .{ .provider_id = provider_id, .content = content };
}

fn dupeOwnedStrings(alloc: Allocator, strings: []const []const u8) Allocator.Error![][]u8 {
    if (strings.len == 0) return &.{};
    const result = try alloc.alloc([]u8, strings.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |string| alloc.free(string);
        alloc.free(result);
    }
    for (strings, 0..) |string, index| {
        result[index] = try alloc.dupe(u8, string);
        initialized += 1;
    }
    return result;
}

fn appendDupedStrings(alloc: Allocator, destination: *std.ArrayList([]u8), strings: []const []const u8) Allocator.Error!void {
    try destination.ensureUnusedCapacity(alloc, strings.len);
    for (strings) |string| {
        destination.appendAssumeCapacity(try alloc.dupe(u8, string));
    }
}

const contract_name = "fx.shared_model_context.v1";

pub const Fragment = enum {
    workspace_identity,
    repo_identity,
    scoped_instructions,
    available_tools,
    permission_mode,
    environment_metadata,
    session_metadata,

    fn label(self: Fragment) []const u8 {
        return switch (self) {
            .workspace_identity => "workspace_identity",
            .repo_identity => "repo_identity",
            .scoped_instructions => "scoped_instructions",
            .available_tools => "available_tools",
            .permission_mode => "permission_mode",
            .environment_metadata => "environment_metadata",
            .session_metadata => "session_metadata",
        };
    }

    fn contractText(self: Fragment) []const u8 {
        return switch (self) {
            .workspace_identity => "workspace root and current directory",
            .repo_identity => "git branch, worktree state, and sanitized GitHub origin when known",
            .scoped_instructions => "bounded global, workspace, and nested scoped rules plus the bounded visible skill catalog",
            .available_tools => "gateway-advertised tool schemas after permission, deferred MCP discovery, and entrypoint filtering",
            .permission_mode => "captured ask, auto, or yolo baseline for the active turn without rule or grant contents",
            .environment_metadata => "OS, shell, date, home directory, and live/non-live background runtime hints",
            .session_metadata => "model, step budget, max tool-result bytes, conversation history, grants, loaded skills, and persisted session id when present",
        };
    }
};

const EntryPoint = enum {
    interactive,
    ask,
    acp,
    subagent,

    fn label(self: EntryPoint) []const u8 {
        return switch (self) {
            .interactive => "interactive",
            .ask => "fx ask",
            .acp => "ACP",
            .subagent => "subagent",
        };
    }
};

const DriftStatus = enum {
    intentional,
    temporary,

    fn label(self: DriftStatus) []const u8 {
        return switch (self) {
            .intentional => "intentional",
            .temporary => "temporary",
        };
    }
};

const EntrypointInventory = struct {
    entrypoint: EntryPoint,
    assembly_path: []const u8,
    static_context: []const u8,
    transient_context: []const u8,
    tools: []const u8,
    permission: []const u8,
    session: []const u8,
    drift_status: DriftStatus,
    drift: []const u8,
};

const required_fragments = [_]Fragment{
    .workspace_identity,
    .repo_identity,
    .scoped_instructions,
    .available_tools,
    .permission_mode,
    .environment_metadata,
    .session_metadata,
};

const current_inventory = [_]EntrypointInventory{
    .{
        .entrypoint = .interactive,
        .assembly_path = "main.App.enqueuePrompt -> app_agent_runtime.processQueuedPrompt -> agent_runtime dependencies",
        .static_context = "builtins/context captures one global/root/ancestor/applicable AGENTS.md snapshot before enqueue, then adds scoped deltas from effective structured tool targets",
        .transient_context = "tool_runtime transient context each model step: env_context, captured permission mode, background runtime, non-live background history",
        .tools = "App.snapshotModelToolProjection pairs full tool advertisement with included custom-provider guidance after permission and deferred MCP discovery",
        .permission = "PermissionEngine mode, persistent rules, and session grants are enforced by interactive permission prompts",
        .session = "live SessionRuntime history plus persisted session/log/artifact stores when enabled",
        .drift_status = .intentional,
        .drift = "live terminal approvals, clarification UI, and full interactive tool surface differ from headless entrypoints by design",
    },
    .{
        .entrypoint = .ask,
        .assembly_path = "cli_ask.runPromptInternal -> agent_runtime dependencies",
        .static_context = "builtins/context captures one global/root/ancestor/applicable AGENTS.md snapshot before the prompt, then adds scoped deltas from effective structured tool targets",
        .transient_context = "tool_runtime transient context each model step with captured permission mode, noninteractive output callbacks, and no live user question path",
        .tools = "mode-filtered paired tool advertisement and included custom-provider guidance with permission rules and deferred MCP discovery",
        .permission = "ask, --auto, or --yolo mode; approval-required actions fail with a noninteractive blocker instead of prompting unless yolo bypasses fx policy",
        .session = "fresh headless SessionRuntime, optional persisted session id, empty prior history, no local approval grants",
        .drift_status = .intentional,
        .drift = "noninteractive permission blockers and absent live clarification UI differ from interactive by design",
    },
    .{
        .entrypoint = .acp,
        .assembly_path = "acp.prompt.handlePrompt -> agent_runtime dependencies",
        .static_context = "builtins/context captures one global/root/ancestor/applicable AGENTS.md snapshot from accepted local resources before each ACP prompt, then adds scoped tool-target deltas",
        .transient_context = "tool_runtime transient context each model step using the prompt-captured permission mode, ACP session state, and noninteractive tool/update callbacks",
        .tools = "mode-filtered paired tool advertisement and included custom-provider guidance with ACP session permission rules, deferred MCP discovery",
        .permission = "ACP session mode ask/auto; approval-required actions map to refusal or policy decisions instead of terminal prompts",
        .session = "active ACP session id, selected model, mode, persisted history on load, and session runtime history",
        .drift_status = .intentional,
        .drift = "ACP JSON-RPC session updates and refusal mapping differ from terminal output by protocol contract",
    },
    .{
        .entrypoint = .subagent,
        .assembly_path = "subagent.agent_adapter.run -> execution.runNormalAgentTurn -> agent_runtime dependencies",
        .static_context = "reuses the launching surface's project-context snapshot bytes and its system and skill prompt sections; child delivery state starts empty so scoped tool-target deltas are re-evaluated for the child",
        .transient_context = "tool_runtime transient context each model step over the child SessionRuntime with noninteractive output callbacks and no live user question path",
        .tools = "identical to the launching surface's own gateway tool advertisement: permission-filtered builtins, deferred MCP discovery tools, and the subagent tool for nested children",
        .permission = "per-child ask/auto/yolo mode (new children default to yolo) resolves live host authority per action for tools, roots, integrations, rules, and grants, revalidating the retained action identity whenever the authority generation advances before the effect",
        .session = "internal child session resumed for write by its saved parent, canonical child history restored from and committed back to that session, and persistent agent instructions plus model and effort from the parent's immutable profile snapshot",
        .drift_status = .intentional,
        .drift = "separate child session and history, noninteractive child callbacks, approvals projected to the parent and human surfaces, and bounded parent/child delivery instead of transcript merging",
    },
};

fn requiredFragments() []const Fragment {
    return required_fragments[0..];
}

pub fn inventory() []const EntrypointInventory {
    return current_inventory[0..];
}

fn writeMinimumContractSnapshot(writer: *std.Io.Writer) !void {
    try fmt_rt.print(writer, "contract: {s}\n", .{contract_name});
    try writer.writeAll("required_fragments:\n");
    for (requiredFragments()) |fragment| {
        try fmt_rt.print(writer, "- {s}: {s}\n", .{ fragment.label(), fragment.contractText() });
    }
}

fn writeEntrypointInventorySnapshot(writer: *std.Io.Writer) !void {
    try fmt_rt.print(writer, "contract: {s}\n", .{contract_name});
    try writer.writeAll("entrypoints:\n");
    for (inventory()) |item| {
        try fmt_rt.print(writer, "- entrypoint: {s}\n", .{item.entrypoint.label()});
        try fmt_rt.print(writer, "  assembly_path: {s}\n", .{item.assembly_path});
        try fmt_rt.print(writer, "  static_context: {s}\n", .{item.static_context});
        try fmt_rt.print(writer, "  transient_context: {s}\n", .{item.transient_context});
        try fmt_rt.print(writer, "  tools: {s}\n", .{item.tools});
        try fmt_rt.print(writer, "  permission: {s}\n", .{item.permission});
        try fmt_rt.print(writer, "  session: {s}\n", .{item.session});
        try fmt_rt.print(writer, "  drift_status: {s}\n", .{item.drift_status.label()});
        try fmt_rt.print(writer, "  drift: {s}\n", .{item.drift});
    }
}

fn writeEntrypointLayoutSnapshot(writer: *std.Io.Writer) !void {
    try fmt_rt.print(writer, "contract: {s}\n", .{contract_name});
    try writer.writeAll(
        \\model_visible_layout:
        \\- entrypoint: interactive
        \\  static_context_refresh: one applicable snapshot before enqueue; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and history
        \\  intentional_difference: live terminal approvals and clarification UI
        \\- entrypoint: fx ask
        \\  static_context_refresh: one applicable snapshot before the prompt; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and empty or saved history
        \\  intentional_difference: approval-required actions become noninteractive blockers
        \\- entrypoint: ACP
        \\  static_context_refresh: one applicable snapshot per ACP prompt including accepted local resource targets; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and ACP session history
        \\  intentional_difference: ACP protocol maps prompts, refusals, and updates to JSON-RPC session messages
        \\- entrypoint: subagent
        \\  static_context_refresh: the launching surface's snapshot with empty child delivery state; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and canonical child session history
        \\  intentional_difference: separate child session history, parent-projected approvals, and bounded parent/child delivery
        \\
    );
}

fn snapshotMinimumContract(alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeMinimumContractSnapshot(&out.writer);
    return try alloc.dupe(u8, out.written());
}

fn snapshotEntrypointInventory(alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeEntrypointInventorySnapshot(&out.writer);
    return try alloc.dupe(u8, out.written());
}

fn snapshotEntrypointLayout(alloc: Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeEntrypointLayoutSnapshot(&out.writer);
    return try alloc.dupe(u8, out.written());
}

test "context limits preserve the established provider policy" {
    try std.testing.expectEqual(@as(usize, 32), Limits.scoped_rules);
    try std.testing.expectEqual(@as(i128, 50 * std.time.ns_per_ms), Limits.git_read_budget_ns);
    try std.testing.expectEqual(@as(usize, 4096), Limits.git_metadata_file_bytes);
    try std.testing.expectEqual(@as(usize, 16 * 1024), Limits.git_config_file_bytes);
    try std.testing.expectEqual(@as(u64, 16 * 1024), Limits.git_index_file_bytes);
    try std.testing.expectEqual(@as(u32, 32), Limits.git_index_entries);
}

test "image attachments project to borrowed file context targets" {
    const images = [_]types.ImageAttachment{
        .{ .id = 1, .path = @constCast("/workspace/a.png"), .media_type = @constCast("image/png") },
        .{ .id = 2, .path = @constCast("/workspace/b.jpg"), .media_type = @constCast("image/jpeg") },
    };
    const targets = try applicableTargetsForImages(std.testing.allocator, &images);
    defer std.testing.allocator.free(targets);

    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqual(TargetKind.file, targets[0].kind);
    try std.testing.expectEqualStrings(images[0].path, targets[0].path);
    try std.testing.expect(targets[0].path.ptr == images[0].path.ptr);
    try std.testing.expectEqual(TargetKind.file, targets[1].kind);
    try std.testing.expectEqualStrings(images[1].path, targets[1].path);
    try std.testing.expectEqual(
        @as(usize, 0),
        (try applicableTargetsForImages(std.testing.allocator, &.{})).len,
    );
}

test "the instructions' context cannot name a file a turn attaches" {
    // A file named there would change the instructions the provider cached;
    // attachments reach the model as a note through LaterContextInput.
    try std.testing.expect(!@hasField(InitialContextInput, "targets"));
    try std.testing.expect(!@hasField(InitialContextInput, "omissions"));
    try std.testing.expect(!@hasField(InitialContextInput, "omission_summary"));
    try std.testing.expect(@hasField(LaterContextInput, "targets"));
    try std.testing.expect(@hasField(LaterContextInput, "omissions"));
}

test "minimum shared model context contract snapshot" {
    const snapshot = try snapshotMinimumContract(std.testing.allocator);
    defer std.testing.allocator.free(snapshot);

    try std.testing.expectEqualStrings(
        \\contract: fx.shared_model_context.v1
        \\required_fragments:
        \\- workspace_identity: workspace root and current directory
        \\- repo_identity: git branch, worktree state, and sanitized GitHub origin when known
        \\- scoped_instructions: bounded global, workspace, and nested scoped rules plus the bounded visible skill catalog
        \\- available_tools: gateway-advertised tool schemas after permission, deferred MCP discovery, and entrypoint filtering
        \\- permission_mode: captured ask, auto, or yolo baseline for the active turn without rule or grant contents
        \\- environment_metadata: OS, shell, date, home directory, and live/non-live background runtime hints
        \\- session_metadata: model, step budget, max tool-result bytes, conversation history, grants, loaded skills, and persisted session id when present
        \\
    ,
        snapshot,
    );
}

test "entrypoint context inventory snapshot documents current deltas" {
    const snapshot = try snapshotEntrypointInventory(std.testing.allocator);
    defer std.testing.allocator.free(snapshot);

    try std.testing.expectEqualStrings(
        \\contract: fx.shared_model_context.v1
        \\entrypoints:
        \\- entrypoint: interactive
        \\  assembly_path: main.App.enqueuePrompt -> app_agent_runtime.processQueuedPrompt -> agent_runtime dependencies
        \\  static_context: builtins/context captures one global/root/ancestor/applicable AGENTS.md snapshot before enqueue, then adds scoped deltas from effective structured tool targets
        \\  transient_context: tool_runtime transient context each model step: env_context, captured permission mode, background runtime, non-live background history
        \\  tools: App.snapshotModelToolProjection pairs full tool advertisement with included custom-provider guidance after permission and deferred MCP discovery
        \\  permission: PermissionEngine mode, persistent rules, and session grants are enforced by interactive permission prompts
        \\  session: live SessionRuntime history plus persisted session/log/artifact stores when enabled
        \\  drift_status: intentional
        \\  drift: live terminal approvals, clarification UI, and full interactive tool surface differ from headless entrypoints by design
        \\- entrypoint: fx ask
        \\  assembly_path: cli_ask.runPromptInternal -> agent_runtime dependencies
        \\  static_context: builtins/context captures one global/root/ancestor/applicable AGENTS.md snapshot before the prompt, then adds scoped deltas from effective structured tool targets
        \\  transient_context: tool_runtime transient context each model step with captured permission mode, noninteractive output callbacks, and no live user question path
        \\  tools: mode-filtered paired tool advertisement and included custom-provider guidance with permission rules and deferred MCP discovery
        \\  permission: ask, --auto, or --yolo mode; approval-required actions fail with a noninteractive blocker instead of prompting unless yolo bypasses fx policy
        \\  session: fresh headless SessionRuntime, optional persisted session id, empty prior history, no local approval grants
        \\  drift_status: intentional
        \\  drift: noninteractive permission blockers and absent live clarification UI differ from interactive by design
        \\- entrypoint: ACP
        \\  assembly_path: acp.prompt.handlePrompt -> agent_runtime dependencies
        \\  static_context: builtins/context captures one global/root/ancestor/applicable AGENTS.md snapshot from accepted local resources before each ACP prompt, then adds scoped tool-target deltas
        \\  transient_context: tool_runtime transient context each model step using the prompt-captured permission mode, ACP session state, and noninteractive tool/update callbacks
        \\  tools: mode-filtered paired tool advertisement and included custom-provider guidance with ACP session permission rules, deferred MCP discovery
        \\  permission: ACP session mode ask/auto; approval-required actions map to refusal or policy decisions instead of terminal prompts
        \\  session: active ACP session id, selected model, mode, persisted history on load, and session runtime history
        \\  drift_status: intentional
        \\  drift: ACP JSON-RPC session updates and refusal mapping differ from terminal output by protocol contract
        \\- entrypoint: subagent
        \\  assembly_path: subagent.agent_adapter.run -> execution.runNormalAgentTurn -> agent_runtime dependencies
        \\  static_context: reuses the launching surface's project-context snapshot bytes and its system and skill prompt sections; child delivery state starts empty so scoped tool-target deltas are re-evaluated for the child
        \\  transient_context: tool_runtime transient context each model step over the child SessionRuntime with noninteractive output callbacks and no live user question path
        \\  tools: identical to the launching surface's own gateway tool advertisement: permission-filtered builtins, deferred MCP discovery tools, and the subagent tool for nested children
        \\  permission: per-child ask/auto/yolo mode (new children default to yolo) resolves live host authority per action for tools, roots, integrations, rules, and grants, revalidating the retained action identity whenever the authority generation advances before the effect
        \\  session: internal child session resumed for write by its saved parent, canonical child history restored from and committed back to that session, and persistent agent instructions plus model and effort from the parent's immutable profile snapshot
        \\  drift_status: intentional
        \\  drift: separate child session and history, noninteractive child callbacks, approvals projected to the parent and human surfaces, and bounded parent/child delivery instead of transcript merging
        \\
    ,
        snapshot,
    );
}

test "entrypoint model-visible layout snapshot covers major entrypoints" {
    const snapshot = try snapshotEntrypointLayout(std.testing.allocator);
    defer std.testing.allocator.free(snapshot);

    try std.testing.expectEqualStrings(
        \\contract: fx.shared_model_context.v1
        \\model_visible_layout:
        \\- entrypoint: interactive
        \\  static_context_refresh: one applicable snapshot before enqueue; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and history
        \\  intentional_difference: live terminal approvals and clarification UI
        \\- entrypoint: fx ask
        \\  static_context_refresh: one applicable snapshot before the prompt; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and empty or saved history
        \\  intentional_difference: approval-required actions become noninteractive blockers
        \\- entrypoint: ACP
        \\  static_context_refresh: one applicable snapshot per ACP prompt including accepted local resource targets; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and ACP session history
        \\  intentional_difference: ACP protocol maps prompts, refusals, and updates to JSON-RPC session messages
        \\- entrypoint: subagent
        \\  static_context_refresh: the launching surface's snapshot with empty child delivery state; scoped deltas attach before affected tool execution
        \\  stable_prefix_initial_order: system_prompt, effective_custom_tool_guidance, visible_skills, optional_model_prompt_overlay, optional_interruption_or_resume_intent_context, shared_project_context, mcp_server_catalog, optional_prepared_parent_turn_delivery_context
        \\  stable_prefix_later_additions: applicable_project_context_deltas committed mid-turn when a tool batch has applicable targets
        \\  per_step_overlay_order: explicit_skill_chunks, transient_runtime_context
        \\  user_prompt_position: after stable system context and canonical child session history
        \\  intentional_difference: separate child session history, parent-projected approvals, and bounded parent/child delivery
        \\
    ,
        snapshot,
    );
}

test "context registry routes the default provider" {
    const Fixture = struct {
        fn gather(alloc: Allocator, input: InitialContextInput) ProviderError!ProviderContext {
            return .{ .content = try alloc.print("project:{s}", .{input.workspace_root}) };
        }

        fn appendStatic(input: StaticContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
            try messages.append(alloc, .{ .role = .system, .content = input.project_context });
        }

        fn appendTransient(input: TransientContextInput, alloc: Allocator, messages: *std.ArrayList(types.ChatMessage)) ProviderError!void {
            const content = try alloc.print("runtime:{s}", .{input.workspace_root});
            try messages.append(alloc, .{ .role = .system, .content = content });
        }
    };

    const provider = Provider{
        .id = "test.default_context",
        .gather_project_context_fn = Fixture.gather,
        .select_applicable_project_context_fn = selectNoApplicableProjectContext,
        .append_static_fn = Fixture.appendStatic,
        .append_transient_fn = Fixture.appendTransient,
    };
    const registry = Registry{ .default_provider = provider };
    const alloc = std.testing.allocator;
    var snapshot = try registry.gatherDefaultSnapshot(alloc, .{ .workspace_root = "/workspace" });
    defer snapshot.deinit(alloc);
    const contribution = snapshot.contribution orelse return error.TestExpectedEqual;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(arena);

    try registry.appendDefaultStatic(.{ .project_context = snapshot.modelVisibleBytes() }, arena, &messages);
    try registry.appendDefaultTransient(.{
        .workspace_root = "/workspace",
        .interactive = true,
        .permission_mode = .ask,
    }, arena, &messages);

    try std.testing.expectEqual(@as(usize, 2), messages.items.len);
    try std.testing.expectEqualStrings("test.default_context", contribution.provider_id);
    try std.testing.expectEqualStrings("project:/workspace", messages.items[0].content.?);
    try std.testing.expectEqualStrings("runtime:/workspace", messages.items[1].content.?);
}

test "registry routes its instruction file source to gathers and later selections" {
    const Fixture = struct {
        var gathered: ?std.meta.Tag(InstructionFiles) = null;
        var selected: ?std.meta.Tag(InstructionFiles) = null;

        fn gather(_: Allocator, input: InitialContextInput) ProviderError!ProviderContext {
            gathered = std.meta.activeTag(input.instruction_files);
            return .{};
        }

        fn select(_: Allocator, input: LaterContextInput) ProviderError!ProviderContext {
            selected = std.meta.activeTag(input.instruction_files);
            return .{};
        }

        fn appendStatic(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

        fn appendTransient(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}
    };

    const registry = Registry{
        .default_provider = .{
            .id = "test.instruction_files",
            .gather_project_context_fn = Fixture.gather,
            .select_applicable_project_context_fn = Fixture.select,
            .append_static_fn = Fixture.appendStatic,
            .append_transient_fn = Fixture.appendTransient,
        },
        .instruction_files = .host_unreadable,
    };
    const alloc = std.testing.allocator;
    var snapshot = try registry.gatherDefaultSnapshot(alloc, .{ .workspace_root = "/workspace", .instruction_files = .filesystem });
    defer snapshot.deinit(alloc);
    var later = try registry.selectDefaultApplicableContext(alloc, .{
        .workspace_root = "/workspace",
        .targets = &.{},
        .delivered_sources = &.{},
        .evaluated_endpoints = &.{},
    });
    defer later.deinit(alloc);

    try std.testing.expectEqual(@as(?std.meta.Tag(InstructionFiles), .host_unreadable), Fixture.gathered);
    try std.testing.expectEqual(@as(?std.meta.Tag(InstructionFiles), .host_unreadable), Fixture.selected);
}

test "gathered context snapshot duplicates provenance and content ownership" {
    const Fixture = struct {
        fn gather(alloc: Allocator, _: InitialContextInput) ProviderError!ProviderContext {
            var context: ProviderContext = .{};
            errdefer context.deinit(alloc);
            context.content = try alloc.dupe(u8, "queued context");
            context.delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/AGENTS.md"});
            context.evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src"});
            return context;
        }

        fn appendStatic(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

        fn appendTransient(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}
    };

    const registry = Registry{ .default_provider = .{
        .id = "test.queue_context",
        .gather_project_context_fn = Fixture.gather,
        .select_applicable_project_context_fn = selectNoApplicableProjectContext,
        .append_static_fn = Fixture.appendStatic,
        .append_transient_fn = Fixture.appendTransient,
    } };
    const alloc = std.testing.allocator;
    var live = try registry.gatherDefaultSnapshot(alloc, .{ .workspace_root = "/workspace" });
    var queued = try live.dupe(alloc);
    defer queued.deinit(alloc);
    live.deinit(alloc);

    const contribution = queued.contribution orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("test.queue_context", contribution.provider_id);
    try std.testing.expectEqualStrings("queued context", contribution.content);
    try std.testing.expectEqualStrings("queued context", queued.modelVisibleBytes());
    try std.testing.expectEqualStrings("/workspace/AGENTS.md", queued.delivered_sources[0]);
    try std.testing.expectEqualStrings("/workspace/src", queued.evaluated_endpoints[0]);
}

test "delivery state copies snapshot seeds and atomically takes selection identities" {
    const alloc = std.testing.allocator;
    var snapshot: GatheredContextSnapshot = .{
        .delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/AGENTS.md"}),
        .evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src"}),
    };
    var state = try DeliveryState.initFromSnapshot(alloc, snapshot);
    defer state.deinit(alloc);
    snapshot.deinit(alloc);

    try std.testing.expectEqualStrings("/workspace/AGENTS.md", state.delivered_sources.items[0]);
    try std.testing.expectEqualStrings("/workspace/src", state.evaluated_endpoints.items[0]);

    var selected: ProviderContext = .{
        .content = try alloc.dupe(u8, "later context"),
        .delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/src/AGENTS.md"}),
        .evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src/nested"}),
    };
    defer selected.deinit(alloc);
    try state.commit(alloc, &selected);

    try std.testing.expectEqual(@as(usize, 0), selected.delivered_sources.len);
    try std.testing.expectEqual(@as(usize, 0), selected.evaluated_endpoints.len);
    try std.testing.expectEqual(@as(usize, 2), state.delivered_sources.items.len);
    try std.testing.expectEqual(@as(usize, 2), state.evaluated_endpoints.items.len);
    try std.testing.expectEqualStrings("/workspace/src/AGENTS.md", state.delivered_sources.items[1]);
    try std.testing.expectEqualStrings("/workspace/src/nested", state.evaluated_endpoints.items[1]);
}

test "delivery state commit leaves selection identities owned on reserve failure" {
    const alloc = testing_allocator.no_resize;
    var selected: ProviderContext = .{
        .delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/src/AGENTS.md"}),
        .evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src/nested"}),
    };
    defer selected.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    var state: DeliveryState = .{};
    defer state.deinit(failing.allocator());
    try std.testing.expectError(error.OutOfMemory, state.commit(failing.allocator(), &selected));

    try std.testing.expectEqual(@as(usize, 0), state.delivered_sources.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.evaluated_endpoints.items.len);
    try std.testing.expectEqual(@as(usize, 1), selected.delivered_sources.len);
    try std.testing.expectEqual(@as(usize, 1), selected.evaluated_endpoints.len);
}

test "gathered context snapshot cleans partial allocation failures" {
    const Fixture = struct {
        fn gather(alloc: Allocator, _: InitialContextInput) ProviderError!ProviderContext {
            var context: ProviderContext = .{};
            errdefer context.deinit(alloc);
            context.content = try alloc.dupe(u8, "project context");
            context.delivered_sources = try dupeOwnedStrings(alloc, &.{"/workspace/AGENTS.md"});
            context.evaluated_endpoints = try dupeOwnedStrings(alloc, &.{"/workspace/src"});
            return context;
        }

        fn appendStatic(_: StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}

        fn appendTransient(_: TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) ProviderError!void {}
    };

    const registry = Registry{ .default_provider = .{
        .id = "test.failure_context",
        .gather_project_context_fn = Fixture.gather,
        .select_applicable_project_context_fn = selectNoApplicableProjectContext,
        .append_static_fn = Fixture.appendStatic,
        .append_transient_fn = Fixture.appendTransient,
    } };
    const backing = testing_allocator.no_resize;

    var gather_probe = std.testing.FailingAllocator.init(backing, .{});
    var gathered = try registry.gatherDefaultSnapshot(gather_probe.allocator(), .{ .workspace_root = "/workspace" });
    gathered.deinit(gather_probe.allocator());
    try std.testing.expectEqual(gather_probe.allocated_bytes, gather_probe.freed_bytes);

    for (0..gather_probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (registry.gatherDefaultSnapshot(failing.allocator(), .{ .workspace_root = "/workspace" })) |snapshot| {
            var owned = snapshot;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }

    var live = try registry.gatherDefaultSnapshot(backing, .{ .workspace_root = "/workspace" });
    defer live.deinit(backing);
    var dupe_probe = std.testing.FailingAllocator.init(backing, .{});
    var duplicated = try live.dupe(dupe_probe.allocator());
    duplicated.deinit(dupe_probe.allocator());
    try std.testing.expectEqual(dupe_probe.allocated_bytes, dupe_probe.freed_bytes);

    for (0..dupe_probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (live.dupe(failing.allocator())) |snapshot| {
            var owned = snapshot;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "an instruction file's stamp follows a symlink to its rules and reads a host's bytes (D93)" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "CLAUDE.md", .data = "V1" });
    tmp.dir.symLink(std.testing.io, "CLAUDE.md", "AGENTS.md", .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "AGENTS.md" });
    defer alloc.free(link);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "AGENTS.md" });
    defer alloc.free(missing);

    const local: InstructionFiles = .filesystem;
    const first = local.sourceStamp(alloc, link);
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(first, local.sourceStamp(alloc, link));
    // Editing the file the link names changes the stamp, though the link
    // itself is untouched.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "CLAUDE.md", .data = "V2 edited" });
    try std.testing.expect(local.sourceStamp(alloc, link) != first);
    try std.testing.expectEqual(@as(u64, 0), local.sourceStamp(alloc, missing));

    // A host path need not exist on this disk: the host's bytes stamp it.
    const Host = struct {
        var text: []const u8 = "H1";
        fn read(read_alloc: Allocator, path: []const u8, max_bytes: usize) InstructionFileError!?InstructionFile {
            if (!std.mem.eql(u8, path, "/host/work/AGENTS.md")) return null;
            return .{ .bytes = try read_alloc.dupe(u8, text[0..@min(text.len, max_bytes)]), .total_bytes = text.len };
        }
    };
    const host: InstructionFiles = .{ .host = .{
        .home = "/host",
        .reader = .{ .read_fn = Host.read, .max_read_bytes = 1024 },
    } };
    const host_first = host.sourceStamp(alloc, "/host/work/AGENTS.md");
    try std.testing.expect(host_first != 0);
    try std.testing.expectEqual(host_first, host.sourceStamp(alloc, "/host/work/AGENTS.md"));
    Host.text = "H2";
    try std.testing.expect(host.sourceStamp(alloc, "/host/work/AGENTS.md") != host_first);
    try std.testing.expectEqual(@as(u64, 0), host.sourceStamp(alloc, "/host/work/sub/AGENTS.md"));
    try std.testing.expectEqual(@as(u64, 0), (InstructionFiles{ .host_unreadable = {} }).sourceStamp(alloc, link));
}

test "scoped rules gate: reused rule header, elideScopedRuleBody, hasUnseenRules, and clearEvaluatedEndpoints" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var header: std.Io.Writer.Allocating = .init(arena);
    try writeReusedRuleHeader(&header.writer, "/w", "/w/pkg2/AGENTS.md", "/w/pkg2", "pkg/AGENTS.md");
    try std.testing.expectEqualStrings(
        "<" ++ model_context_encoding.scoped_rules_tag ++ " from=\"pkg2/AGENTS.md\" scope=\"pkg2\" same-as=\"pkg/AGENTS.md\">",
        header.written(),
    );
    try std.testing.expectEqualStrings(
        "pkg/AGENTS.md",
        (try noteReusedTargetForSource(arena, "/w", header.written(), "/w/pkg2/AGENTS.md")).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), try noteReusedTargetForSource(arena, "/w", header.written(), "/w/other/AGENTS.md"));

    const full_note = "Preface.\n\n<" ++ model_context_encoding.scoped_rules_tag ++ " from=\"sub/AGENTS.md\" scope=\"sub\">\nSECRET_LINE\n</" ++ model_context_encoding.scoped_rules_tag ++ ">\nfooter note";
    const elided = try elideScopedRuleBody(arena, "/w", full_note, "/w/sub/AGENTS.md");
    try std.testing.expect(std.mem.find(u8, elided, "SECRET_LINE") == null);
    try std.testing.expect(std.mem.find(u8, elided, elided_read_rule_text) != null);
    try std.testing.expect(std.mem.find(u8, elided, "Preface.") != null);
    try std.testing.expect(std.mem.find(u8, elided, "footer note") != null);

    const same_as_note = "<" ++ model_context_encoding.scoped_rules_tag ++ " from=\"sub/AGENTS.md\" scope=\"sub\" same-as=\"AGENTS.md\">\nKeep.\n</" ++ model_context_encoding.scoped_rules_tag ++ ">";
    const untouched = try elideScopedRuleBody(arena, "/w", same_as_note, "/w/sub/AGENTS.md");
    try std.testing.expectEqualStrings(same_as_note, untouched);

    var dummy = "x".*;
    try std.testing.expect(!(ProviderContext{}).hasUnseenRules());
    try std.testing.expect((ProviderContext{ .content = &dummy }).hasUnseenRules());
    try std.testing.expect(!(ProviderContext{ .content = &dummy, .reused_only = true }).hasUnseenRules());

    var state: DeliveryState = .{};
    defer state.deinit(alloc);
    try state.delivered_sources.append(alloc, try alloc.dupe(u8, "/w/sub/AGENTS.md"));
    try state.evaluated_endpoints.append(alloc, try alloc.dupe(u8, "/w/sub"));
    state.clearEvaluatedEndpoints(alloc);
    try std.testing.expectEqual(@as(usize, 0), state.evaluated_endpoints.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.delivered_sources.items.len);
}
