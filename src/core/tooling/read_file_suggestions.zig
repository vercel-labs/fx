const std = @import("std");
const builtin = @import("builtin");
const indexer = @import("../indexer/indexer.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("../workspace/pathing.zig");
const permissions = @import("../permissions/permissions.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const types = @import("../shared/types.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};

const Allocator = std.mem.Allocator;

const max_suggestions: usize = 5;
const max_suggestion_path_bytes: usize = 256;
const max_total_suggestion_bytes: usize = 512;
const max_immediate_entries: usize = 2048;
const min_substring_stem_bytes: usize = 3;
const min_boundary_short_stem_bytes: usize = 2;
const path_whitespace = " \t\r\n";

/// Owner-supplied saved-session deny check so `read_file_suggestions` never
/// decodes opaque `session_permission_state` key bytes itself.
pub const SavedDenyChecker = struct {
    state: *const session_permission_state.State,
    denies_target_fn: *const fn (
        state: session_permission_state.State,
        tool_name: []const u8,
        target_abs: []const u8,
    ) bool,

    fn denies(self: SavedDenyChecker, tool_name: []const u8, target_abs: []const u8) bool {
        return self.denies_target_fn(self.state.*, tool_name, target_abs);
    }
};

/// Borrowed permission and workspace context for `read_file` sibling suggestions.
pub const Context = struct {
    workspace_root: []const u8,
    permission_rules: types.PermissionRuleSet,
    permission_mode: types.PermissionMode,
    local_grants: []const types.PermissionGrant,
    saved_deny: ?SavedDenyChecker = null,
    tool_registry: tool_dispatch.Registry,
    scratch_allocator: Allocator = tool_dispatch.presentation_scratch_allocator,
};

const ParsedTarget = struct {
    /// Workspace-relative directory without leading or trailing slash, or empty for workspace root.
    parent_rel: []const u8,
    /// Missing leaf filename without path separators.
    leaf: []const u8,
};

/// Returns up to `max_suggestions` deterministic, workspace-relative sibling
/// file paths in the same immediate directory as a missing built-in `read_file`
/// target, or an empty slice whenever any permission, policy, containment,
/// symlink, ignore, or bound check is unsatisfied or uncertain.
/// Scratch memory is freed before return; only returned slices belong to `arena`.
pub fn suggestPermittedSiblings(
    ctx: Context,
    arena: Allocator,
    raw_path: []const u8,
) Allocator.Error![]const []const u8 {
    if (ctx.workspace_root.len == 0 or raw_path.len == 0) return &.{};
    const read_tool = ctx.tool_registry.lookup("read_file") orelse return &.{};
    if (read_tool.executor_kind != .read_file or read_tool.permission_target_kind != .path_existing) return &.{};
    const glob_tool = ctx.tool_registry.lookup("glob_files") orelse return &.{};
    if (glob_tool.executor_kind != .glob_files) return &.{};

    if (ctx.permission_mode != .yolo) {
        if (permissions.rulesHideTool(ctx.permission_rules, "read_file")) return &.{};
        if (permissions.rulesHideTool(ctx.permission_rules, "glob_files")) return &.{};
    }

    var scratch_arena = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const canonical_workspace = io_mod.realpathAlloc(scratch, ctx.workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const parsed = (try parseAbsentLeafRequest(scratch, ctx.workspace_root, canonical_workspace, raw_path)) orelse return &.{};
    const parent_abs = (try verifyAbsentLeafWithoutSymlinks(scratch, canonical_workspace, parsed)) orelse return &.{};
    const requested_abs = try std.Io.Dir.path.join(scratch, &.{ parent_abs, parsed.leaf });

    if (!try pathToolAllowedUnattended(ctx, scratch, canonical_workspace, glob_tool, parent_abs)) return &.{};
    if (!try pathToolAllowedUnattended(ctx, scratch, canonical_workspace, read_tool, parent_abs)) return &.{};
    if (!try pathToolAllowedUnattended(ctx, scratch, canonical_workspace, read_tool, requested_abs)) return &.{};
    if (ctx.permission_mode != .yolo) {
        if (ctx.saved_deny) |checker| {
            if (checker.denies("glob_files", parent_abs) or
                checker.denies("read_file", parent_abs) or
                checker.denies("read_file", requested_abs))
            {
                return &.{};
            }
        }
    }

    const listed = try indexer.listImmediateFiles(scratch, ctx.scratch_allocator, canonical_workspace, parsed.parent_rel, .{
        .max_entries = max_immediate_entries,
        .include_hidden = false,
    });
    if (listed.incomplete or listed.directory_excluded or listed.names.len == 0) return &.{};

    const ranked = try rankCandidates(scratch, parsed.leaf, listed.names);
    if (ranked.len == 0) return &.{};

    var selected: std.ArrayList([]const u8) = .empty;
    var total_bytes: usize = 0;
    for (ranked) |item| {
        const rel_len = if (parsed.parent_rel.len == 0)
            item.name.len
        else
            parsed.parent_rel.len + 1 + item.name.len;
        if (rel_len > max_suggestion_path_bytes) continue;
        if (selected.items.len > 0 and total_bytes + rel_len > max_total_suggestion_bytes) break;

        const candidate_abs = try std.Io.Dir.path.join(scratch, &.{ parent_abs, item.name });
        if (!pathing.pathInside(canonical_workspace, candidate_abs)) continue;
        if (!try pathToolAllowedUnattended(ctx, scratch, canonical_workspace, read_tool, candidate_abs)) continue;
        if (ctx.permission_mode != .yolo) {
            if (ctx.saved_deny) |checker| {
                if (checker.denies("read_file", candidate_abs)) continue;
            }
        }
        try selected.append(scratch, item.name);
        total_bytes += rel_len;
        if (selected.items.len == max_suggestions) break;
    }
    if (selected.items.len == 0) return &.{};

    const out = try arena.alloc([]const u8, selected.items.len);
    for (selected.items, out) |name, *slot| {
        slot.* = if (parsed.parent_rel.len == 0)
            try arena.dupe(u8, name)
        else
            try std.mem.concat(arena, u8, &.{ parsed.parent_rel, "/", name });
    }
    return out;
}

/// Parses `raw_path` into a workspace-relative parent directory and non-hidden
/// leaf name. Rejects external paths, `~`, `..`, trailing `/`, hidden parent
/// segments, hidden leaf names, invalid UTF-8, NUL bytes, and overlong paths.
/// Returned slices belong to `arena`.
fn parseAbsentLeafRequest(
    arena: Allocator,
    raw_workspace_root: []const u8,
    canonical_workspace_root: []const u8,
    raw_path: []const u8,
) Allocator.Error!?ParsedTarget {
    const trimmed = std.mem.trim(u8, raw_path, path_whitespace);
    if (trimmed.len == 0 or trimmed.len > std.Io.Dir.max_path_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(trimmed)) return null;
    if (std.mem.findScalar(u8, trimmed, 0) != null) return null;
    if (trimmed[0] == '~' or trimmed[trimmed.len - 1] == '/') return null;

    const relative: []const u8 = if (std.Io.Dir.path.isAbsolute(trimmed))
        stripWorkspacePrefix(trimmed, canonical_workspace_root) orelse
            stripWorkspacePrefix(trimmed, raw_workspace_root) orelse
            return null
    else
        trimmed;

    var parts: std.ArrayList([]const u8) = .empty;
    var iter = std.mem.splitScalar(u8, relative, '/');
    while (iter.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return null;
        if (part[0] == '.') return null;
        try parts.append(arena, part);
    }
    if (parts.items.len == 0) return null;

    const leaf = try arena.dupe(u8, parts.items[parts.items.len - 1]);
    const parent_parts = parts.items[0 .. parts.items.len - 1];
    const parent_rel: []const u8 = if (parent_parts.len == 0)
        ""
    else
        try std.mem.join(arena, "/", parent_parts);
    return .{ .parent_rel = parent_rel, .leaf = leaf };
}

fn stripWorkspacePrefix(absolute_path: []const u8, workspace_root: []const u8) ?[]const u8 {
    const trimmed_root = std.mem.trimEnd(u8, workspace_root, "/");
    if (trimmed_root.len == 0) {
        if (!std.mem.eql(u8, workspace_root, "/") or absolute_path.len <= 1 or absolute_path[0] != '/') return null;
        return absolute_path[1..];
    }
    if (absolute_path.len <= trimmed_root.len + 1) return null;
    if (!std.mem.startsWith(u8, absolute_path, trimmed_root)) return null;
    if (absolute_path[trimmed_root.len] != '/') return null;
    return absolute_path[trimmed_root.len + 1 ..];
}

/// Walks every directory component of `parsed.parent_rel` from
/// `canonical_workspace_root` with `.follow_symlinks = false`, confirms the
/// resolved parent stays inside the workspace, and confirms `parsed.leaf` is
/// absent (not even a broken symlink). Returns the canonical parent path owned
/// by `arena`, or null on any uncertainty.
fn verifyAbsentLeafWithoutSymlinks(
    arena: Allocator,
    canonical_workspace_root: []const u8,
    parsed: ParsedTarget,
) Allocator.Error!?[]const u8 {
    const io = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(io, canonical_workspace_root, .{}) catch return null;
    defer current_dir.close(io);

    if (parsed.parent_rel.len > 0) {
        var parts = std.mem.splitScalar(u8, parsed.parent_rel, '/');
        while (parts.next()) |component| {
            const next_dir = current_dir.openDir(io, component, .{ .follow_symlinks = false }) catch return null;
            current_dir.close(io);
            current_dir = next_dir;
        }
    }

    const parent_abs = io_mod.dirRealpathAlloc(arena, current_dir, ".") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!pathing.pathInside(canonical_workspace_root, parent_abs)) return null;

    if (current_dir.statFile(io, parsed.leaf, .{ .follow_symlinks = false })) |_| {
        return null;
    } else |err| switch (err) {
        error.FileNotFound => return parent_abs,
        else => return null,
    }
}

fn pathToolAllowedUnattended(
    ctx: Context,
    scratch: Allocator,
    canonical_workspace: []const u8,
    tool: *const tool_dispatch.Tool,
    target_abs: []const u8,
) Allocator.Error!bool {
    if (ctx.permission_mode == .yolo) return true;
    if (!try ruleAllowsTarget(ctx, scratch, canonical_workspace, tool, target_abs)) return false;
    if (!std.mem.eql(u8, ctx.workspace_root, canonical_workspace)) {
        if (!try ruleAllowsTarget(ctx, scratch, ctx.workspace_root, tool, target_abs)) return false;
    }
    return true;
}

fn ruleAllowsTarget(
    ctx: Context,
    scratch: Allocator,
    workspace_root: []const u8,
    tool: *const tool_dispatch.Tool,
    target_abs: []const u8,
) Allocator.Error!bool {
    const rule = try permissions.ruleDecisionFor(
        scratch,
        ctx.permission_rules,
        workspace_root,
        tool.name,
        target_abs,
        tool.permission_target_kind,
    );
    return switch (rule) {
        .deny => false,
        .allow => true,
        .ask => permissions.sessionGrantMatch(ctx.local_grants, tool.name, target_abs) != null,
        .none => {
            if (tool.approval_policy == .ask_only) return false;
            if (tool.requires_approval) {
                return permissions.sessionGrantMatch(ctx.local_grants, tool.name, target_abs) != null;
            }
            return true;
        },
    };
}

const MatchScore = struct {
    tier: u8,
    same_ext_penalty: u8,
    distance: usize,
};

const ScoredCandidate = struct {
    name: []const u8,
    score: MatchScore,
};

fn scoredCandidateLessThan(_: void, a: ScoredCandidate, b: ScoredCandidate) bool {
    if (a.score.tier != b.score.tier) return a.score.tier < b.score.tier;
    if (a.score.same_ext_penalty != b.score.same_ext_penalty) return a.score.same_ext_penalty < b.score.same_ext_penalty;
    if (a.score.distance != b.score.distance) return a.score.distance < b.score.distance;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Scores and deterministically sorts all relevant `candidates` for
/// `requested_leaf`. Returned entries borrow `candidates` slices; the outer
/// slice belongs to `arena`.
fn rankCandidates(
    arena: Allocator,
    requested_leaf: []const u8,
    candidates: []const []const u8,
) Allocator.Error![]const ScoredCandidate {
    var scored: std.ArrayList(ScoredCandidate) = .empty;
    for (candidates) |candidate| {
        const score = scoreCandidate(requested_leaf, candidate) orelse continue;
        try scored.append(arena, .{ .name = candidate, .score = score });
    }
    if (scored.items.len == 0) return &.{};
    sort_utils.sort(ScoredCandidate, scored.items, {}, scoredCandidateLessThan);
    return scored.items;
}

const NameParts = struct {
    stem: []const u8,
    ext: []const u8,
};

fn splitName(name: []const u8) NameParts {
    if (std.mem.findScalarLast(u8, name, '.')) |dot| {
        if (dot > 0 and dot + 1 < name.len) {
            return .{ .stem = name[0..dot], .ext = name[dot..] };
        }
    }
    return .{ .stem = name, .ext = "" };
}

fn scoreCandidate(requested_leaf: []const u8, candidate: []const u8) ?MatchScore {
    if (requested_leaf.len == 0 or candidate.len == 0) return null;
    if (requested_leaf[0] == '.' or candidate[0] == '.') return null;
    if (!std.unicode.utf8ValidateSlice(candidate)) return null;
    if (std.mem.findScalar(u8, candidate, 0) != null) return null;
    if (std.mem.eql(u8, requested_leaf, candidate)) return null;

    if (std.ascii.eqlIgnoreCase(requested_leaf, candidate)) {
        return .{ .tier = 0, .same_ext_penalty = 0, .distance = 0 };
    }

    const req = splitName(requested_leaf);
    const cand = splitName(candidate);
    const same_ext = std.ascii.eqlIgnoreCase(req.ext, cand.ext);
    const same_ext_penalty: u8 = if (same_ext) 0 else 1;
    const len_diff = lengthDiff(requested_leaf.len, candidate.len);

    if (same_ext and hasBoundaryAffixMatch(req.stem, cand.stem)) {
        return .{ .tier = 1, .same_ext_penalty = 0, .distance = len_diff };
    }

    if (req.stem.len >= min_boundary_short_stem_bytes and std.ascii.eqlIgnoreCase(req.stem, cand.stem)) {
        return .{ .tier = 2, .same_ext_penalty = same_ext_penalty, .distance = len_diff };
    }

    if (typoMatchDistance(requested_leaf, candidate, req, cand, same_ext)) |dist| {
        return .{ .tier = 3, .same_ext_penalty = same_ext_penalty, .distance = dist };
    }

    if (hasSubstringStemMatch(req.stem, cand.stem)) {
        return .{ .tier = 4, .same_ext_penalty = same_ext_penalty, .distance = len_diff };
    }

    return null;
}

fn isSeparatorByte(byte: u8) bool {
    return !std.ascii.isAlphanumeric(byte);
}

fn hasBoundaryAffixMatch(a: []const u8, b: []const u8) bool {
    return isBoundaryAffix(a, b) or isBoundaryAffix(b, a);
}

fn isBoundaryAffix(needle: []const u8, haystack: []const u8) bool {
    if (needle.len < min_boundary_short_stem_bytes or haystack.len <= needle.len) return false;
    if (endsWithIgnoreCase(haystack, needle) and isSeparatorByte(haystack[haystack.len - needle.len - 1])) {
        return true;
    }
    if (startsWithIgnoreCase(haystack, needle) and isSeparatorByte(haystack[needle.len])) {
        return true;
    }
    return false;
}

fn hasSubstringStemMatch(a: []const u8, b: []const u8) bool {
    if (a.len >= min_substring_stem_bytes and containsIgnoreCase(b, a)) return true;
    if (b.len >= min_substring_stem_bytes and containsIgnoreCase(a, b)) return true;
    return false;
}

fn typoLimit(a_len: usize, b_len: usize) usize {
    const shortest = @min(a_len, b_len);
    const longest = @max(a_len, b_len);
    if (shortest < 3) return 0;
    if (longest <= 5) return 1;
    return 2;
}

fn typoMatchDistance(
    requested_leaf: []const u8,
    candidate: []const u8,
    req: NameParts,
    cand: NameParts,
    same_ext: bool,
) ?usize {
    const stem_limit = typoLimit(req.stem.len, cand.stem.len);
    if (same_ext) {
        if (stem_limit == 0) return null;
        return tool_dispatch.editDistanceWithin(req.stem, cand.stem, stem_limit);
    }
    if (req.stem.len < min_substring_stem_bytes or cand.stem.len < min_substring_stem_bytes) return null;
    if (tool_dispatch.editDistanceWithin(req.stem, cand.stem, 1) == null) return null;
    const full_limit = typoLimit(requested_leaf.len, candidate.len);
    return tool_dispatch.editDistanceWithin(requested_leaf, candidate, full_limit);
}

fn lengthDiff(a: usize, b: usize) usize {
    return if (a >= b) a - b else b - a;
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn endsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - needle.len ..], needle);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var offset: usize = 0;
    while (offset + needle.len <= haystack.len) : (offset += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[offset .. offset + needle.len], needle)) return true;
    }
    return false;
}

test "rankCandidates orders suffix, typo, and substring matches deterministically" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const matches = try rankCandidates(arena, "store.rs", &.{
        "unrelated.rs",
        "readme.md",
        "memory_store.rs",
        "branch_store.rs",
        "score.rs",
        "store.ts",
        "Store.rs",
        ".hidden_store.rs",
    });
    try std.testing.expectEqual(@as(usize, 5), matches.len);
    try std.testing.expectEqualStrings("Store.rs", matches[0].name);
    try std.testing.expectEqualStrings("branch_store.rs", matches[1].name);
    try std.testing.expectEqualStrings("memory_store.rs", matches[2].name);
    try std.testing.expectEqualStrings("store.ts", matches[3].name);
    try std.testing.expectEqualStrings("score.rs", matches[4].name);

    const none = try rankCandidates(arena, "a.json", &.{ "b.json", "main.json", "data.json" });
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const typo = try rankCandidates(arena, "brnach_store.rs", &.{ "branch_store.rs", "memory_store.rs", "other.rs" });
    try std.testing.expectEqual(@as(usize, 1), typo.len);
    try std.testing.expectEqualStrings("branch_store.rs", typo[0].name);
}

test "parseAbsentLeafRequest rejects outside paths, traversal, home expansion, trailing slash, and hidden segments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ws = "/Users/example/work";
    const ok_rel = (try parseAbsentLeafRequest(arena, ws, ws, "./src/store.rs")).?;
    try std.testing.expectEqualStrings("src", ok_rel.parent_rel);
    try std.testing.expectEqualStrings("store.rs", ok_rel.leaf);

    const ok_root = (try parseAbsentLeafRequest(arena, ws, ws, "store.rs")).?;
    try std.testing.expectEqualStrings("", ok_root.parent_rel);
    try std.testing.expectEqualStrings("store.rs", ok_root.leaf);

    const ok_abs = (try parseAbsentLeafRequest(arena, ws, ws, "/Users/example/work/src/store.rs")).?;
    try std.testing.expectEqualStrings("src", ok_abs.parent_rel);
    try std.testing.expectEqualStrings("store.rs", ok_abs.leaf);

    for ([_][]const u8{
        "",
        "   ",
        ".",
        "..",
        "src/",
        "../outside/store.rs",
        "src/../store.rs",
        "~/store.rs",
        "/Users/example/other/store.rs",
        ".env",
        ".hidden/store.rs",
        "src/.secret/store.rs",
        "src/bad\x00store.rs",
    }) |rejected| {
        try std.testing.expect((try parseAbsentLeafRequest(arena, ws, ws, rejected)) == null);
    }
}

test "suggestPermittedSiblings enforces permissions, ignore policy, symlinks, hidden names, and output cap" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "ws/src/sub");
    try tmp.dir.createDirPath(io, "ws/many");
    try tmp.dir.createDirPath(io, "ws/restricted");
    try tmp.dir.createDirPath(io, "ws/nolist");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.gitignore", .data = "ignored_store.rs\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/branch_store.rs", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/denied_store.rs", .data = "denied" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/ask_store.rs", .data = "ask" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/ignored_store.rs", .data = "ignored" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/.hidden_store.rs", .data = "hidden" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/src/sub/deep_store.rs", .data = "deep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/restricted/secret_store.rs", .data = "secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/nolist/branch_store.rs", .data = "nolist" });
    for ([_][]const u8{
        "ws/many/g_store.rs",
        "ws/many/f_store.rs",
        "ws/many/e_store.rs",
        "ws/many/d_store.rs",
        "ws/many/c_store.rs",
        "ws/many/b_store.rs",
        "ws/many/a_store.rs",
    }) |sub_path| {
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "ok" });
    }
    try tmp.dir.symLink(io, "branch_store.rs", "ws/src/link_store.rs", .{});
    try tmp.dir.symLink(io, "nonexistent_target.rs", "ws/src/broken_store.rs", .{});
    try tmp.dir.symLink(io, "src", "ws/link_dir", .{ .is_directory = true });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws = try io_mod.dirRealpathAlloc(arena, tmp.dir, "ws");

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("read"), .pattern = @constCast("src/denied_store.rs"), .action = .deny },
        .{ .permission = @constCast("read"), .pattern = @constCast("src/ask_store.rs"), .action = .ask },
        .{ .permission = @constCast("read"), .pattern = @constCast("restricted/**"), .action = .deny },
        .{ .permission = @constCast("glob"), .pattern = @constCast("nolist"), .action = .deny },
    };

    const tools = [_]tool_dispatch.Tool{ test_builtin_tools.read_file, test_builtin_tools.glob_files };
    const base_ctx: Context = .{
        .workspace_root = ws,
        .permission_rules = .{ .rules = &rules },
        .permission_mode = .auto,
        .local_grants = &.{},
        .tool_registry = .{ .tools = &tools },
    };

    const found = try suggestPermittedSiblings(base_ctx, arena, "src/store.rs");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("src/branch_store.rs", found[0]);

    // Production path caps at 5 deterministic bytewise results.
    const capped = try suggestPermittedSiblings(base_ctx, arena, "many/store.rs");
    try std.testing.expectEqual(@as(usize, 5), capped.len);
    try std.testing.expectEqualStrings("many/a_store.rs", capped[0]);
    try std.testing.expectEqualStrings("many/e_store.rs", capped[4]);

    // Broken symlink at requested leaf is not an absent leaf.
    try std.testing.expectEqual(@as(usize, 0), (try suggestPermittedSiblings(base_ctx, arena, "src/broken_store.rs")).len);

    // Denied parent, denied glob parent, symlinked parent, and missing glob_files tool all omit hints.
    for ([_][]const u8{ "restricted/store.rs", "nolist/store.rs", "link_dir/store.rs" }) |path| {
        try std.testing.expectEqual(@as(usize, 0), (try suggestPermittedSiblings(base_ctx, arena, path)).len);
    }

    var no_glob_ctx = base_ctx;
    no_glob_ctx.tool_registry = .{ .tools = &.{test_builtin_tools.read_file} };
    try std.testing.expectEqual(@as(usize, 0), (try suggestPermittedSiblings(no_glob_ctx, arena, "src/store.rs")).len);
}

fn checkSuggestPermittedSiblingsAllocationFailures(alloc: Allocator, ws: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const tools = [_]tool_dispatch.Tool{ test_builtin_tools.read_file, test_builtin_tools.glob_files };
    const found = try suggestPermittedSiblings(.{
        .workspace_root = ws,
        .permission_rules = .{},
        .permission_mode = .auto,
        .local_grants = &.{},
        .tool_registry = .{ .tools = &tools },
        .scratch_allocator = alloc,
    }, arena_state.allocator(), "src/store.rs");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("src/branch_store.rs", found[0]);
}

test "suggestPermittedSiblings propagates out of memory cleanly without leaks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "ws/src");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ws/src/branch_store.rs", .data = "ok" });
    const ws = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "ws");
    defer std.testing.allocator.free(ws);

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkSuggestPermittedSiblingsAllocationFailures,
        .{ws},
    );
}

test "sibling hints include 256-byte paths up to 512 bytes total and skip longer paths" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: Context = .{
        .workspace_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "."),
        .permission_rules = .{},
        .permission_mode = .auto,
        .local_grants = &.{},
        .tool_registry = .{ .tools = &.{ test_builtin_tools.read_file, test_builtin_tools.glob_files } },
    };
    const io = std.testing.io;
    const long: [246]u8 = @splat('d');
    for ([_]usize{ 160, 245, 246 }) |length| {
        const folder = long[0..length];
        try tmp.dir.createDirPath(io, folder);
        for ([_][]const u8{ "a_store.rs", "b_store.rs", "c_store.rs" }) |name| {
            const path = try std.Io.Dir.path.join(arena, &.{ folder, name });
            try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
        }
        const missing = try std.Io.Dir.path.join(arena, &.{ folder, "store.rs" });
        const hints = try suggestPermittedSiblings(ctx, arena, missing);
        if (length == 246) {
            try std.testing.expectEqual(@as(usize, 0), hints.len);
            continue;
        }
        // Three 171-byte paths would total 513 bytes. Two 256-byte paths fit exactly.
        try std.testing.expectEqual(@as(usize, 2), hints.len);
        const expected_bytes: usize = if (length == 160) 342 else 512;
        try std.testing.expectEqual(expected_bytes, hints[0].len + hints[1].len);
    }
}

test "sibling hints list a folder with 2048 entries but not 2049" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: Context = .{
        .workspace_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "."),
        .permission_rules = .{},
        .permission_mode = .auto,
        .local_grants = &.{},
        .tool_registry = .{ .tools = &.{ test_builtin_tools.read_file, test_builtin_tools.glob_files } },
    };
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "branch_store.rs", .data = "" });
    for (0..2047) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = try arena.print("entry{d}", .{i}), .data = "" });
    }
    const hints = try suggestPermittedSiblings(ctx, arena, "store.rs");
    try std.testing.expectEqual(@as(usize, 1), hints.len);
    try std.testing.expectEqualStrings("branch_store.rs", hints[0]);
    try tmp.dir.writeFile(io, .{ .sub_path = "extra", .data = "" });
    try std.testing.expectEqual(@as(usize, 0), (try suggestPermittedSiblings(ctx, arena, "store.rs")).len);
}
