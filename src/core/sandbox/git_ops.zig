//! Mac-side hardened git operations for `fx sandbox` copy, push, diff, and pull.
//!
//! Every git subprocess goes through `src/core/shell_command/safe_git.zig`
//! (hooks, fsmonitor, filters, signature verification, and lazy fetch disabled)
//! so repository config can never execute arbitrary programs on the Mac (R4.4).
const std = @import("std");
const copy_scope = @import("../runner/copy_scope.zig");
const io_mod = @import("../shared/io.zig");
const safe_git = @import("../shell_command/safe_git.zig");
const state = @import("state.zig");

const Allocator = std.mem.Allocator;

const git_op_timeout_ms: i64 = 60_000;
const max_include_files: usize = 5000;
const max_include_total_bytes: u64 = 200 * 1024 * 1024;
const max_exclude_bytes: usize = 256 * 1024;
const max_bundle_bytes: usize = 256 * 1024 * 1024;
const max_patch_bytes: usize = 64 * 1024 * 1024;
const max_patch_path_bytes: usize = 4096;
const max_symlink_target_bytes: usize = 4096;
const max_git_meta_depth: usize = 16;
const max_git_meta_entries: usize = 500_000;

pub const BundleStrategy = enum {
    remotes,
    merge_base,
    full,
};

pub const WorktreeInfo = struct {
    ready: safe_git.Ready,
    top: []const u8,
    git_dir: []const u8,
    git_common_dir: []const u8,
    index_path: []const u8,
    head_sha: []const u8,
    tree_oid: []const u8,
    includes: []const []const u8,
    includes_hash: [16]u8,
};

pub const InspectResult = union(enum) {
    ok: WorktreeInfo,
    not_git,
    no_commits: []const u8,
    nested_git_repo: []const u8,
    includes_too_large: []const u8,
    refused: safe_git.Refusal,
    git_failed: []const u8,
};

pub const ApplyPatchResult = union(enum) {
    applied,
    conflict: []const u8,
    unsafe_patch: []const u8,
    refused: safe_git.Refusal,
    git_failed: []const u8,
};

/// Resolves the canonical git worktree toplevel for `dir` using hardened git,
/// returning `null` if `dir` is not inside a git worktree (or git is unavailable).
/// Makes no network or Vercel calls. Returned slice lives in `arena`.
pub fn resolveGitToplevel(arena: Allocator, dir: []const u8) Allocator.Error!?[]const u8 {
    const prep = try safe_git.prepare(arena, dir);
    const ready = switch (prep) {
        .ready => |r| r,
        .refused => return null,
    };
    if (ready.git_dir == null) return null;

    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    const run = try safe_git.runHardened(
        arena,
        ready,
        dir,
        &.{ "rev-parse", "--show-toplevel" },
        &.{},
        null,
        null,
        limits,
    );
    const stdout = switch (run.result) {
        .ok => |s| s,
        .failed => return null,
    };
    const top = std.mem.trim(u8, stdout, " \t\r\n");
    if (top.len == 0) return null;
    return io_mod.realpathAlloc(arena, top) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => top,
    };
}

/// Inspects the Mac git worktree around `cwd`, expanding only the profile's
/// `include_specs` (never `.fx-cloud-include`, R4.4), and computes the working
/// tree OID using a private temporary index copy. All memory lives in `arena`.
pub fn inspectWorktree(
    arena: Allocator,
    cwd: []const u8,
    include_specs: []const []const u8,
) Allocator.Error!InspectResult {
    const prep = try safe_git.prepare(arena, cwd);
    const ready = switch (prep) {
        .ready => |r| r,
        .refused => |reason| return .{ .refused = reason },
    };
    if (ready.git_dir == null) return .not_git;

    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    const rev_run = try safe_git.runHardened(
        arena,
        ready,
        cwd,
        &.{ "rev-parse", "--show-toplevel", "--absolute-git-dir", "--git-common-dir", "--git-path", "index", "HEAD" },
        &.{},
        null,
        null,
        limits,
    );
    const rev_out = switch (rev_run.result) {
        .ok => |stdout| stdout,
        .failed => {
            // Check whether this is a git worktree that simply has no commit yet.
            const top_check = try safe_git.runHardened(
                arena,
                ready,
                cwd,
                &.{ "rev-parse", "--show-toplevel" },
                &.{},
                null,
                null,
                limits,
            );
            switch (top_check.result) {
                .ok => |top_stdout| {
                    const top_line = std.mem.trim(u8, top_stdout, " \t\r\n");
                    if (top_line.len > 0) return .{ .no_commits = top_line };
                },
                .failed => {},
            }
            return .not_git;
        },
    };

    var lines: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, rev_out, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (count < lines.len) {
            lines[count] = line;
            count += 1;
        }
    }
    if (count < 5) return .not_git;

    const top = io_mod.realpathAlloc(arena, lines[0]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => lines[0],
    };
    const git_dir = lines[1];
    const git_common_dir = if (std.Io.Dir.path.isAbsolute(lines[2]))
        lines[2]
    else
        try std.Io.Dir.path.join(arena, &.{ cwd, lines[2] });
    const index_path = if (std.Io.Dir.path.isAbsolute(lines[3]))
        lines[3]
    else
        try std.Io.Dir.path.join(arena, &.{ cwd, lines[3] });
    const head_sha = lines[4];

    // Authenticate `<top>/.git`, object-store descendants, and ref files before
    // bundling history (`vercel-labs/fx/180`, `vercel-labs/fx/185`): a planted
    // `.git` pointer or symlinked objects/refs child must not cause fx to bundle
    // an unrelated local repository's commits into the sandbox.
    if (try authenticateGitPointer(arena, top, git_dir, git_common_dir)) |reason| {
        return .{ .git_failed = reason };
    }

    const includes_res = try expandIncludes(arena, ready, top, include_specs, limits);
    const includes = switch (includes_res) {
        .ok => |list| list,
        .too_large => |msg| return .{ .includes_too_large = msg },
        .failed => |msg| return .{ .git_failed = msg },
    };

    const tree_res = try computeWorktreeTree(arena, ready, top, index_path, includes, limits);
    const tree_oid = switch (tree_res) {
        .ok => |oid| oid,
        .nested_git_repo => |path| return .{ .nested_git_repo = path },
        .failed => |msg| return .{ .git_failed = msg },
    };

    return .{ .ok = .{
        .ready = ready,
        .top = top,
        .git_dir = git_dir,
        .git_common_dir = git_common_dir,
        .index_path = index_path,
        .head_sha = head_sha,
        .tree_oid = tree_oid,
        .includes = includes,
        .includes_hash = state.hashStringList(includes),
    } };
}

/// Verifies that `<top>/.git` is either a real `.git` directory inside `top`,
/// a gitdir inside `top`, or an authenticated linked worktree whose
/// `<git_dir>/gitdir` back-reference points back to `<top>/.git` and whose
/// `<git_dir>` lives under `<common_dir>/worktrees/` (`vercel-labs/fx/180`),
/// and that neither `objects/` nor ref metadata (`HEAD`, `packed-refs`, `refs/`,
/// `reftable/`) contains symlinks or alternates pointing outside the
/// authenticated git directory (`vercel-labs/fx/185`).
/// Returns `null` when authentic, or a refusal message otherwise.
fn authenticateGitPointer(
    arena: Allocator,
    top: []const u8,
    git_dir: []const u8,
    git_common_dir: []const u8,
) Allocator.Error!?[]const u8 {
    const zio = io_mod.getIo();
    const dot_git = try std.Io.Dir.path.join(arena, &.{ top, ".git" });

    // Reject a symlink `.git` directly via lstat (`follow_symlinks = false`).
    const st = std.Io.Dir.cwd().statFile(zio, dot_git, .{ .follow_symlinks = false }) catch {
        return "refusing to copy worktree: could not inspect .git metadata";
    };
    if (st.kind == .sym_link) {
        return "refusing to copy worktree: .git is a symlink";
    }

    const real_git_dir = io_mod.realpathAlloc(arena, git_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "refusing to copy worktree: could not resolve git directory",
    };
    const real_common = io_mod.realpathAlloc(arena, git_common_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "refusing to copy worktree: could not resolve common git directory",
    };

    // Reject alternate object stores, symlinked objects dirs, nested symlinks
    // inside `objects/`, and symlinked ref files/trees (`vercel-labs/fx/180`,
    // `vercel-labs/fx/185`).
    if (try hasExternalObjectStore(arena, real_git_dir)) |msg| return msg;
    if (try hasExternalRefs(arena, real_git_dir)) |msg| return msg;
    if (!std.mem.eql(u8, real_common, real_git_dir)) {
        if (try hasExternalObjectStore(arena, real_common)) |msg| return msg;
        if (try hasExternalRefs(arena, real_common)) |msg| return msg;
    }

    if (st.kind == .directory) {
        const real_dot_git = io_mod.realpathAlloc(arena, dot_git) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "refusing to copy worktree: could not resolve .git directory",
        };
        if (!std.mem.eql(u8, real_dot_git, real_git_dir) or !std.mem.eql(u8, real_dot_git, real_common)) {
            return "refusing to copy worktree: git directory or commondir escapes .git";
        }
        return null;
    }

    if (st.kind != .file) {
        return "refusing to copy worktree: unsupported .git entry type";
    }

    // If BOTH gitdir and commondir stay inside the consented worktree, they are covered by consent.
    if (copy_scope.covers(.{ .folders = &.{top} }, real_git_dir)) {
        if (!copy_scope.covers(.{ .folders = &.{top} }, real_common)) {
            return "refusing to copy worktree: .git commondir points outside the consented worktree";
        }
        return null;
    }

    // External gitdir: authenticate linked worktree back-reference (`<git_dir>/gitdir`)
    // and ensure `<git_dir>` is a worktree entry under `<common_dir>/worktrees/`.
    const worktrees_dir = try std.Io.Dir.path.join(arena, &.{ real_common, "worktrees" });
    if (!copy_scope.covers(.{ .folders = &.{worktrees_dir} }, real_git_dir) or std.mem.eql(u8, real_git_dir, worktrees_dir)) {
        return "refusing to copy worktree: .git file points to an untrusted external git directory (not a linked worktree)";
    }

    const backref_path = try std.Io.Dir.path.join(arena, &.{ real_git_dir, "gitdir" });
    const backref_st = std.Io.Dir.cwd().statFile(zio, backref_path, .{ .follow_symlinks = false }) catch {
        return "refusing to copy worktree: external git directory has no linked-worktree back-reference";
    };
    if (backref_st.kind != .file) {
        return "refusing to copy worktree: external git directory back-reference is not a regular file";
    }
    var backref_file = std.Io.Dir.openFileAbsolute(zio, backref_path, .{}) catch {
        return "refusing to copy worktree: could not read linked-worktree back-reference";
    };
    defer backref_file.close(zio);
    const backref_raw = io_mod.readFileToEnd(arena, &backref_file, 8192) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "refusing to copy worktree: could not read linked-worktree back-reference",
    };
    const backref_trimmed = std.mem.trim(u8, backref_raw, " \t\r\n");
    if (backref_trimmed.len == 0) {
        return "refusing to copy worktree: empty linked-worktree back-reference";
    }
    const resolved_backref = if (std.Io.Dir.path.isAbsolute(backref_trimmed))
        backref_trimmed
    else
        try std.Io.Dir.path.join(arena, &.{ real_git_dir, backref_trimmed });
    const real_backref = io_mod.realpathAlloc(arena, resolved_backref) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "refusing to copy worktree: linked-worktree back-reference does not resolve",
    };
    const real_dot_git = io_mod.realpathAlloc(arena, dot_git) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "refusing to copy worktree: could not resolve .git file",
    };
    if (!std.mem.eql(u8, real_backref, real_dot_git) and !std.mem.eql(u8, real_backref, top)) {
        return "refusing to copy worktree: .git file points to an unrelated worktree's git directory";
    }
    return null;
}

fn hasExternalObjectStore(arena: Allocator, dir_path: []const u8) Allocator.Error!?[]const u8 {
    const zio = io_mod.getIo();
    const objects_path = try std.Io.Dir.path.join(arena, &.{ dir_path, "objects" });
    const ost = std.Io.Dir.cwd().statFile(zio, objects_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return "refusing to copy worktree: could not inspect git objects directory",
    };
    if (ost.kind == .sym_link) {
        return "refusing to copy worktree: git objects directory is a symlink";
    }
    if (ost.kind != .directory) {
        return "refusing to copy worktree: git objects entry is not a directory";
    }

    for ([_][]const u8{ "alternates", "http-alternates" }) |alt_name| {
        const alt_path = try std.Io.Dir.path.join(arena, &.{ objects_path, "info", alt_name });
        if (std.Io.Dir.cwd().statFile(zio, alt_path, .{ .follow_symlinks = false })) |_| {
            return "refusing to copy worktree: git objects/info/alternates is not allowed";
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return "refusing to copy worktree: could not inspect git objects/info/alternates",
        }
    }

    var objects_dir = io_mod.openDirAbsoluteNoFollow(objects_path, .{ .iterate = true }) catch {
        return "refusing to copy worktree: could not open git objects directory";
    };
    defer objects_dir.close(zio);
    var remaining: usize = max_git_meta_entries;
    if (rejectSymlinksInTree(zio, objects_dir, max_git_meta_depth, &remaining)) |issue| {
        return treeIssueMessage("git objects", issue);
    }

    // Reject partial-clone promisor packfiles (`*.promisor`) so local object-reading
    // git commands can never trigger lazy fetch on Git < 2.45 (`vercel-labs/fx/213`).
    if (objects_dir.openDir(zio, "pack", .{ .follow_symlinks = false, .iterate = true })) |pack_dir_val| {
        var pack_dir = pack_dir_val;
        defer pack_dir.close(zio);
        var pack_iter = pack_dir.iterate();
        while (true) {
            const entry = (pack_iter.next(zio) catch {
                return "refusing to copy worktree: could not inspect git objects/pack directory";
            }) orelse break;
            if (std.mem.endsWith(u8, entry.name, ".promisor")) {
                return "refusing to copy worktree: partial-clone promisor packfile is not allowed";
            }
        }
    } else |err| switch (err) {
        error.FileNotFound, error.NotDir => {},
        else => return "refusing to copy worktree: could not inspect git objects/pack directory",
    }
    return null;
}

const TreeIssue = enum {
    symlink,
    unsupported_entry,
    depth_exceeded,
    entry_cap_exceeded,
    io_failed,
};

fn treeIssueMessage(comptime kind: []const u8, issue: TreeIssue) []const u8 {
    return switch (issue) {
        .symlink => "refusing to copy worktree: " ++ kind ++ " contains a symlink",
        .unsupported_entry => "refusing to copy worktree: " ++ kind ++ " contains an unsupported entry type",
        .depth_exceeded => "refusing to copy worktree: " ++ kind ++ " exceeded directory depth limit",
        .entry_cap_exceeded => "refusing to copy worktree: " ++ kind ++ " exceeded verification entry cap",
        .io_failed => "refusing to copy worktree: could not verify " ++ kind ++ " confinement",
    };
}

fn hasExternalRefs(arena: Allocator, dir_path: []const u8) Allocator.Error!?[]const u8 {
    const zio = io_mod.getIo();
    var git_dir = io_mod.openDirAbsoluteNoFollow(dir_path, .{ .iterate = false }) catch {
        return "refusing to copy worktree: could not open git metadata directory";
    };
    defer git_dir.close(zio);

    // Reject symlinked commondir, packed-refs, HEAD, config, or config.worktree.
    const plain_files = [_]struct { name: []const u8, err_msg: []const u8 }{
        .{ .name = "commondir", .err_msg = "refusing to copy worktree: git commondir is a symlink" },
        .{ .name = "packed-refs", .err_msg = "refusing to copy worktree: git packed-refs is a symlink" },
        .{ .name = "HEAD", .err_msg = "refusing to copy worktree: git HEAD is a symlink" },
        .{ .name = "config", .err_msg = "refusing to copy worktree: git config is a symlink" },
        .{ .name = "config.worktree", .err_msg = "refusing to copy worktree: git config.worktree is a symlink" },
    };
    for (plain_files) |item| {
        if (git_dir.statFile(zio, item.name, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .sym_link) return item.err_msg;
            if (st.kind != .file) return item.err_msg;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return item.err_msg,
        }
    }

    // Reject repository config that enables promisor/partial-clone lazy fetching,
    // custom uploadpack helpers, or protocol allow overrides (`vercel-labs/fx/213`).
    for ([_][]const u8{ "config", "config.worktree" }) |cfg_name| {
        var cfg_file = git_dir.openFile(zio, cfg_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return "refusing to copy worktree: could not read git config",
        };
        defer cfg_file.close(zio);
        const cfg_bytes = io_mod.readFileToEnd(arena, &cfg_file, 256 * 1024) catch {
            return "refusing to copy worktree: git config exceeds safety limit";
        };
        if (hasUnsafeGitTransportConfig(cfg_bytes)) {
            return "refusing to copy worktree: git config enables promisor/partial-clone or custom transport overrides";
        }
    }

    // Validate HEAD symref target stays within `refs/` without traversal.
    if (io_mod.openExistingReadOnlyRegularFile(git_dir, "HEAD", .no_follow)) |head_file_val| {
        var head_file = head_file_val;
        defer head_file.close(zio);
        const raw = io_mod.readFileToEnd(arena, &head_file, 4096) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "refusing to copy worktree: could not read git HEAD",
        };
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "ref:")) {
            const ref_target = std.mem.trim(u8, trimmed["ref:".len..], " \t");
            if (!std.mem.startsWith(u8, ref_target, "refs/") or !isSafeRelativePatchPath(ref_target)) {
                return "refusing to copy worktree: git HEAD symref escapes refs/";
            }
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return "refusing to copy worktree: git HEAD is not a regular file",
    }

    // Recursively reject symlinks under `refs/` and `reftable/`.
    const ref_dirs = [_][]const u8{ "refs", "reftable" };
    for (ref_dirs) |name| {
        const st = git_dir.statFile(zio, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return "refusing to copy worktree: could not inspect git refs directory",
        };
        if (st.kind == .sym_link) {
            return "refusing to copy worktree: git refs directory is a symlink";
        }
        if (st.kind != .directory) {
            return "refusing to copy worktree: git refs entry is not a directory";
        }
        var sub = git_dir.openDir(zio, name, .{ .follow_symlinks = false, .iterate = true }) catch {
            return "refusing to copy worktree: could not open git refs directory";
        };
        defer sub.close(zio);
        var remaining: usize = max_git_meta_entries;
        if (rejectSymlinksInTree(zio, sub, max_git_meta_depth, &remaining)) |issue| {
            return treeIssueMessage("git refs", issue);
        }
    }
    return null;
}

/// Detects repository git config entries that can trigger lazy-fetch transport
/// execution on Git < 2.45 (`vercel-labs/fx/213`), including promisor remotes,
/// `extensions.partialClone`, custom `uploadpack` / `receivepack` programs,
/// `protocol.*.allow` overrides, or `[include]` / `[includeIf]` indirections.
fn hasUnsafeGitTransportConfig(cfg_bytes: []const u8) bool {
    var section_is_protocol = false;
    var section_is_extensions = false;
    var section_is_include = false;
    var it = std.mem.splitScalar(u8, cfg_bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            section_is_protocol = std.ascii.startsWithIgnoreCase(line, "[protocol");
            section_is_extensions = std.ascii.startsWithIgnoreCase(line, "[extensions");
            section_is_include = std.ascii.startsWithIgnoreCase(line, "[include");
            if (section_is_include) return true;
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse line.len;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (std.ascii.eqlIgnoreCase(key, "promisor") or
            std.ascii.eqlIgnoreCase(key, "partialclonefilter") or
            std.ascii.eqlIgnoreCase(key, "uploadpack") or
            std.ascii.eqlIgnoreCase(key, "sshcommand"))
        {
            return true;
        }
        if (section_is_extensions and std.ascii.eqlIgnoreCase(key, "partialclone")) return true;
        if (section_is_protocol and std.ascii.eqlIgnoreCase(key, "allow")) return true;
        if (section_is_include and std.ascii.eqlIgnoreCase(key, "path")) return true;
    }
    return false;
}

/// Recursively verifies that `dir` contains only regular files and real
/// subdirectories (no symlinks or special entries), without ever following a
/// symlink. Fails closed on depth/entry cap exhaustion or I/O error.
fn rejectSymlinksInTree(
    zio: std.Io,
    dir: std.Io.Dir,
    depth_left: usize,
    remaining_entries: *usize,
) ?TreeIssue {
    var iter = dir.iterate();
    while (true) {
        const entry_opt = iter.next(zio) catch return .io_failed;
        const entry = entry_opt orelse break;
        if (remaining_entries.* == 0) return .entry_cap_exceeded;
        remaining_entries.* -= 1;

        const kind: std.Io.File.Kind = if (entry.kind == .unknown) blk: {
            const st = dir.statFile(zio, entry.name, .{ .follow_symlinks = false }) catch return .io_failed;
            break :blk st.kind;
        } else entry.kind;

        switch (kind) {
            .sym_link => return .symlink,
            .file => {},
            .directory => {
                if (depth_left == 0) return .depth_exceeded;
                var child = dir.openDir(zio, entry.name, .{ .follow_symlinks = false, .iterate = true }) catch return .io_failed;
                defer child.close(zio);
                if (rejectSymlinksInTree(zio, child, depth_left - 1, remaining_entries)) |issue| {
                    return issue;
                }
            },
            else => return .unsupported_entry,
        }
    }
    return null;
}

const ExpandIncludesResult = union(enum) {
    ok: []const []const u8,
    too_large: []const u8,
    failed: []const u8,
};

fn expandIncludes(
    arena: Allocator,
    ready: safe_git.Ready,
    top: []const u8,
    include_specs: []const []const u8,
    limits: safe_git.Limits,
) Allocator.Error!ExpandIncludesResult {
    if (include_specs.len == 0) return .{ .ok = &.{} };

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "ls-files", "-z", "-o", "-i", "--exclude-standard", "--" });
    try args.appendSlice(arena, include_specs);

    const run = try safe_git.runHardened(arena, ready, top, args.items, &.{}, null, null, limits);
    const stdout = switch (run.result) {
        .ok => |s| s,
        .failed => return .{ .failed = if (run.stderr.len > 0) run.stderr else "git ls-files failed" },
    };

    var files: std.ArrayList([]const u8) = .empty;
    var total_bytes: u64 = 0;
    const zio = io_mod.getIo();

    var it = std.mem.splitScalar(u8, stdout, 0);
    while (it.next()) |rel| {
        if (rel.len == 0) continue;
        // Deduplicate preserving sorted output from git ls-files.
        if (files.items.len > 0 and std.mem.eql(u8, files.items[files.items.len - 1], rel)) continue;
        const full = try std.Io.Dir.path.join(arena, &.{ top, rel });
        if (std.Io.Dir.cwd().statFile(zio, full, .{ .follow_symlinks = false })) |st| {
            if (st.kind == .file) {
                total_bytes += st.size;
            }
        } else |_| {}
        try files.append(arena, rel);
        if (files.items.len > max_include_files or total_bytes > max_include_total_bytes) {
            return .{ .too_large = try arena.print(
                "included ignored files exceed limit ({d} files, {d} bytes)",
                .{ files.items.len, total_bytes },
            ) };
        }
    }
    return .{ .ok = try files.toOwnedSlice(arena) };
}

const TreeResult = union(enum) {
    ok: []const u8,
    nested_git_repo: []const u8,
    failed: []const u8,
};

fn findGitlinkInStageOutput(stage_out: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, stage_out, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "160000 ")) continue;
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        const path = line[tab + 1 ..];
        if (path.len > 0) return path;
    }
    return null;
}

fn computeWorktreeTree(
    arena: Allocator,
    ready: safe_git.Ready,
    top: []const u8,
    index_path: []const u8,
    includes: []const []const u8,
    limits: safe_git.Limits,
) Allocator.Error!TreeResult {
    const zio = io_mod.getIo();
    const scratch_dir = createPrivateTempDir(arena) catch |err| {
        return .{ .failed = try arena.print("could not create temp dir: {s}", .{@errorName(err)}) };
    };
    // Best-effort cleanup of the private temporary index folder after write-tree.
    defer std.Io.Dir.cwd().deleteTree(zio, scratch_dir) catch {};

    const tmp_index = try std.Io.Dir.path.join(arena, &.{ scratch_dir, "index" });
    copyFileIfPresent(index_path, tmp_index);

    const env_override = [_]safe_git.EnvOverride{.{ .name = "GIT_INDEX_FILE", .value = tmp_index }};
    const add_run = try safe_git.runHardened(
        arena,
        ready,
        top,
        &.{ "add", "-A", "--", "." },
        &env_override,
        null,
        scratch_dir,
        limits,
    );
    switch (add_run.result) {
        .ok => {},
        .failed => return .{ .failed = if (add_run.stderr.len > 0) add_run.stderr else "git add -A failed" },
    }

    // Detect nested git repositories recorded as 160000 gitlinks (not reproducible as plain files).
    const stage_run = try safe_git.runHardened(
        arena,
        ready,
        top,
        &.{ "ls-files", "--stage" },
        &env_override,
        null,
        scratch_dir,
        limits,
    );
    switch (stage_run.result) {
        .ok => |stage_out| {
            if (findGitlinkInStageOutput(stage_out)) |nested_path| {
                return .{ .nested_git_repo = nested_path };
            }
        },
        .failed => {},
    }

    if (includes.len > 0) {
        var nul_list: std.Io.Writer.Allocating = .init(arena);
        for (includes, 0..) |rel, idx| {
            if (idx > 0) nul_list.writer.writeByte(0) catch return error.OutOfMemory;
            nul_list.writer.writeAll(rel) catch return error.OutOfMemory;
        }
        const inc_run = try safe_git.runHardened(
            arena,
            ready,
            top,
            &.{ "add", "-f", "--pathspec-from-file=-", "--pathspec-file-nul" },
            &env_override,
            nul_list.written(),
            scratch_dir,
            limits,
        );
        switch (inc_run.result) {
            .ok => {},
            .failed => return .{ .failed = if (inc_run.stderr.len > 0) inc_run.stderr else "git add -f includes failed" },
        }
    }

    const write_run = try safe_git.runHardened(
        arena,
        ready,
        top,
        &.{"write-tree"},
        &env_override,
        null,
        scratch_dir,
        limits,
    );
    const stdout = switch (write_run.result) {
        .ok => |s| s,
        .failed => return .{ .failed = if (write_run.stderr.len > 0) write_run.stderr else "git write-tree failed" },
    };
    const oid = std.mem.trim(u8, stdout, " \t\r\n");
    if (oid.len < 40) return .{ .failed = "git write-tree returned invalid tree id" };
    return .{ .ok = oid };
}

/// Creates a deterministic copy commit carrying `wt.tree_oid` on top of `wt.head_sha`
/// without creating any permanent ref on the Mac.
pub fn buildCopyCommit(arena: Allocator, wt: WorktreeInfo) Allocator.Error!?[]const u8 {
    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    const fixed_env = [_]safe_git.EnvOverride{
        .{ .name = "GIT_AUTHOR_NAME", .value = "fx sandbox" },
        .{ .name = "GIT_AUTHOR_EMAIL", .value = "sandbox@fx.invalid" },
        .{ .name = "GIT_AUTHOR_DATE", .value = "1700000000 +0000" },
        .{ .name = "GIT_COMMITTER_NAME", .value = "fx sandbox" },
        .{ .name = "GIT_COMMITTER_EMAIL", .value = "sandbox@fx.invalid" },
        .{ .name = "GIT_COMMITTER_DATE", .value = "1700000000 +0000" },
    };
    const run = try safe_git.runHardened(
        arena,
        wt.ready,
        wt.top,
        &.{ "-c", "commit.gpgSign=false", "commit-tree", "--no-gpg-sign", wt.tree_oid, "-p", wt.head_sha, "-m", "fx sandbox copy" },
        &fixed_env,
        null,
        null,
        limits,
    );
    const stdout = switch (run.result) {
        .ok => |s| s,
        .failed => return null,
    };
    const oid = std.mem.trim(u8, stdout, " \t\r\n");
    if (oid.len < 40) return null;
    return oid;
}

/// Strips embedded credentials (`userinfo@`) from a git remote URL so host
/// tokens or passwords never cross into the sandbox (`vercel-labs/fx/77`,
/// `vercel-labs/fx/195`). Returned slice lives in `arena`.
pub fn stripOriginCredentials(arena: Allocator, raw_url: []const u8) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (std.mem.find(u8, trimmed, "://")) |scheme_end| {
        const auth_start = scheme_end + 3;
        const rest_after_scheme = trimmed[auth_start..];
        var auth_len = rest_after_scheme.len;
        for (rest_after_scheme, 0..) |c, i| {
            if (c == '/' or c == '?' or c == '#') {
                auth_len = i;
                break;
            }
        }
        const authority = rest_after_scheme[0..auth_len];
        if (std.mem.findScalarLast(u8, authority, '@')) |at_idx| {
            const host_part = authority[at_idx + 1 ..];
            if (host_part.len == 0) return "";
            const tail = rest_after_scheme[auth_len..];
            return try arena.print("{s}{s}{s}", .{ trimmed[0..auth_start], host_part, tail });
        }
        return try arena.dupe(u8, trimmed);
    }
    // SCP-like syntax (`user:pass@host:path`): drop any embedded password before `@`.
    if (std.mem.findScalar(u8, trimmed, '@')) |at_idx| {
        const userinfo = trimmed[0..at_idx];
        const after_at = trimmed[at_idx + 1 ..];
        if (std.mem.findScalar(u8, userinfo, ':')) |colon_idx| {
            if (after_at.len == 0) return "";
            return try arena.print("{s}@{s}", .{ userinfo[0..colon_idx], after_at });
        }
    }
    return try arena.dupe(u8, trimmed);
}

/// Reads `remote.origin.url` if configured (returns `""` if none), with any
/// embedded credentials stripped (`vercel-labs/fx/77`, `vercel-labs/fx/195`).
pub fn readOriginUrl(arena: Allocator, wt: WorktreeInfo) Allocator.Error![]const u8 {
    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    const run = try safe_git.runHardened(
        arena,
        wt.ready,
        wt.top,
        &.{ "config", "--get", "remote.origin.url" },
        &.{},
        null,
        null,
        limits,
    );
    return switch (run.result) {
        .ok => |s| try stripOriginCredentials(arena, s),
        .failed => "",
    };
}

/// Reads the Mac's local `info/exclude` (no-follow, regular-file only so a
/// repository symlink can never disclose host files, fx/70) and the user's
/// trusted global git ignore file (`--global` only; repository-scoped
/// `core.excludesFile` is ignored).
pub fn readMacExcludes(arena: Allocator, wt: WorktreeInfo, home: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    appendRepoInfoExcludeNoFollow(&out.writer, arena, wt.git_common_dir, max_exclude_bytes / 2);

    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    // Read ONLY `--global` core.excludesFile so repository `.git/config` cannot
    // point at arbitrary host files outside the worktree (fx/70).
    const gx_run = try safe_git.runHardened(
        arena,
        wt.ready,
        wt.top,
        &.{ "config", "--global", "--path", "core.excludesFile" },
        &.{},
        null,
        null,
        limits,
    );
    const gx_path: ?[]const u8 = switch (gx_run.result) {
        .ok => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            break :blk if (t.len > 0) t else null;
        },
        .failed => null,
    };
    const global_ignore = if (gx_path) |p|
        p
    else if (io_mod.getenv("XDG_CONFIG_HOME")) |xdg|
        try std.Io.Dir.path.join(arena, &.{ xdg, "git", "ignore" })
    else if (home.len > 0)
        try std.Io.Dir.path.join(arena, &.{ home, ".config", "git", "ignore" })
    else
        null;

    if (global_ignore) |p| {
        // Separating optional exclude files with a newline is best-effort.
        if (out.written().len > 0) out.writer.writeByte('\n') catch {};
        appendTrustedFileCapped(&out.writer, arena, p, max_exclude_bytes / 2);
    }
    return out.toOwnedSlice();
}

/// Reads `<git_common_dir>/info/exclude` without following symlinks at `info`
/// or `exclude`, accepting only a regular file up to `max_bytes`.
fn appendRepoInfoExcludeNoFollow(
    w: *std.Io.Writer,
    arena: Allocator,
    git_common_dir: []const u8,
    max_bytes: usize,
) void {
    const zio = io_mod.getIo();
    const real_common = io_mod.realpathAlloc(arena, git_common_dir) catch return;
    var common_dir = io_mod.openDirAbsoluteNoFollow(real_common, .{ .iterate = false }) catch return;
    defer common_dir.close(zio);
    var common_root: io_mod.VerifiedDir = .{ .dir = common_dir };
    var info_dir = (io_mod.openRealDirIfPresent(&common_root, "info") catch return) orelse return;
    defer info_dir.close();
    var file = io_mod.openExistingReadOnlyRegularFile(info_dir.dir, "exclude", .no_follow) catch return;
    defer file.close(zio);
    const bytes = io_mod.readFileToEnd(arena, &file, max_bytes) catch return;
    // Appending optional exclude rules is best-effort.
    w.writeAll(bytes) catch {};
}

/// Creates a git bundle at `bundle_path` containing `cwip_oid` using `strategy`.
/// Uses a unique temporary ref `refs/fx-sandbox/<nonce>` and always deletes it.
pub fn createBundle(
    arena: Allocator,
    wt: WorktreeInfo,
    cwip_oid: []const u8,
    strategy: BundleStrategy,
    bundle_path: []const u8,
    nonce: []const u8,
) Allocator.Error!bool {
    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    const ref_name = try arena.print("refs/fx-sandbox/{s}", .{nonce});

    const upd = try safe_git.runHardened(
        arena,
        wt.ready,
        wt.top,
        &.{ "update-ref", ref_name, cwip_oid },
        &.{},
        null,
        null,
        limits,
    );
    switch (upd.result) {
        .ok => {},
        .failed => return false,
    }
    defer {
        const del_run = safe_git.runHardened(
            arena,
            wt.ready,
            wt.top,
            &.{ "update-ref", "-d", ref_name },
            &.{},
            null,
            null,
            limits,
        );
        // Best-effort cleanup of the temporary bundle ref.
        _ = del_run catch {};
    }

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "bundle", "create", "-q", bundle_path, ref_name });
    switch (strategy) {
        .remotes => {
            try args.appendSlice(arena, &.{ "--not", "--remotes=origin" });
        },
        .merge_base => {
            const base_ref = (try findDefaultRemoteRef(arena, wt, limits)) orelse return false;
            const mb_run = try safe_git.runHardened(
                arena,
                wt.ready,
                wt.top,
                &.{ "merge-base", wt.head_sha, base_ref },
                &.{},
                null,
                null,
                limits,
            );
            const mb = switch (mb_run.result) {
                .ok => |s| std.mem.trim(u8, s, " \t\r\n"),
                .failed => return false,
            };
            if (mb.len < 40) return false;
            try args.appendSlice(arena, &.{ "--not", mb });
        },
        .full => {},
    }

    const b_run = try safe_git.runHardened(arena, wt.ready, wt.top, args.items, &.{}, null, null, limits);
    return switch (b_run.result) {
        .ok => true,
        .failed => false,
    };
}

fn findDefaultRemoteRef(arena: Allocator, wt: WorktreeInfo, limits: safe_git.Limits) Allocator.Error!?[]const u8 {
    const candidates = [_][]const u8{
        "refs/remotes/origin/HEAD",
        "refs/remotes/origin/main",
        "refs/remotes/origin/master",
    };
    for (candidates) |ref| {
        const run = try safe_git.runHardened(
            arena,
            wt.ready,
            wt.top,
            &.{ "rev-parse", "--verify", "-q", ref },
            &.{},
            null,
            null,
            limits,
        );
        switch (run.result) {
            .ok => return ref,
            .failed => {},
        }
    }
    return null;
}

/// Validates a git patch from the sandbox before `git apply` in a single
/// linear O(N) pass with strict length bounds (`vercel-labs/fx/72`):
/// - Rejects patches larger than `max_patch_bytes` and paths longer than `max_patch_path_bytes`.
/// - Rejects any target path leaving the worktree (`..`, leading `/`, `.git`).
const max_symlink_hops: usize = 40;
const max_patch_symlinks: usize = 1024;
const max_symlink_path_components: usize = 512;

const PatchSymlink = struct {
    rel_path: []const u8,
    target: []const u8,
};

const PatchSymlinkState = enum {
    not_in_patch,
    deleted_or_non_symlink,
    symlink,
};

/// Validates a unified git diff patch for pull safety, including composed
/// symlink chains across patch entries (`vercel-labs/fx/197`).
/// Returns `null` when safe, or a short reason string when refused.
pub fn validatePullPatch(patch_bytes: []const u8) ?[]const u8 {
    return validatePullPatchInWorktree(patch_bytes, null);
}

/// Validates a unified git diff patch against both patch-defined symlinks and,
/// when `worktree_root` is non-null, existing symlinks in the host worktree
/// (`vercel-labs/fx/197`).
pub fn validatePullPatchInWorktree(patch_bytes: []const u8, worktree_root: ?[]const u8) ?[]const u8 {
    if (patch_bytes.len > max_patch_bytes) return "patch exceeds maximum size limit";

    var patch_symlinks_buf: [max_patch_symlinks]PatchSymlink = undefined;
    var patch_symlinks_len: usize = 0;
    var non_symlink_paths_buf: [max_patch_symlinks][]const u8 = undefined;
    var non_symlink_paths_len: usize = 0;

    var current_rel_path: ?[]const u8 = null;
    var creates_or_edits_symlink = false;
    var symlink_added_lines: usize = 0;
    var deleting_file = false;
    var in_hunk = false;

    var it = std.mem.splitScalar(u8, patch_bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            current_rel_path = null;
            creates_or_edits_symlink = false;
            symlink_added_lines = 0;
            deleting_file = false;
            in_hunk = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "+++ ")) {
            const p = line[4..];
            if (std.mem.eql(u8, p, "/dev/null")) {
                deleting_file = true;
                current_rel_path = null;
            } else {
                const rel = stripGitDiffPrefix(p, "b/");
                if (!isSafeRelativePatchPath(rel)) return "patch targets an unsafe path outside the worktree or inside .git";
                current_rel_path = rel;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "--- ")) {
            const p = line[4..];
            if (!std.mem.eql(u8, p, "/dev/null")) {
                const rel = stripGitDiffPrefix(p, "a/");
                if (!isSafeRelativePatchPath(rel)) return "patch references an unsafe path outside the worktree or inside .git";
                if (deleting_file and non_symlink_paths_len < max_patch_symlinks) {
                    non_symlink_paths_buf[non_symlink_paths_len] = rel;
                    non_symlink_paths_len += 1;
                }
            }
            continue;
        }
        if (!in_hunk) {
            if (std.mem.startsWith(u8, line, "deleted file mode ")) {
                deleting_file = true;
                continue;
            }
            // Refuse all added or modified symlinks on pull (`vercel-labs/fx/197`)
            // rather than relying on lexical depth arithmetic over symlink chains.
            if (!deleting_file and (std.mem.startsWith(u8, line, "new file mode 120000") or
                std.mem.startsWith(u8, line, "new mode 120000") or
                (std.mem.startsWith(u8, line, "index ") and std.mem.endsWith(u8, line, " 120000"))))
            {
                return "patch adds or modifies a symlink, which pull refuses for worktree safety";
            }
            if (std.mem.startsWith(u8, line, "GIT binary patch")) {
                if (creates_or_edits_symlink and !deleting_file) {
                    return "patch contains a binary symlink entry whose target cannot be verified";
                }
                continue;
            }
            if (std.mem.startsWith(u8, line, "@@ ")) {
                in_hunk = true;
                if (!creates_or_edits_symlink and !deleting_file) {
                    if (current_rel_path) |rel| {
                        if (non_symlink_paths_len < max_patch_symlinks) {
                            non_symlink_paths_buf[non_symlink_paths_len] = rel;
                            non_symlink_paths_len += 1;
                        }
                    }
                }
                continue;
            }
        } else if (creates_or_edits_symlink and !deleting_file) {
            if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++ ")) {
                symlink_added_lines += 1;
                if (symlink_added_lines > 1) {
                    return "patch contains a malformed multi-line symlink target";
                }
                const rel = current_rel_path orelse {
                    return "patch contains a symlink hunk without a target path";
                };
                const target = line[1..];
                if (!isSafeSymlinkTargetDepth(parentDepth(rel), target)) {
                    return "patch creates or modifies a symlink pointing outside the worktree or into .git";
                }
                if (patch_symlinks_len >= max_patch_symlinks) {
                    return "patch contains too many symlink entries to verify safely";
                }
                patch_symlinks_buf[patch_symlinks_len] = .{ .rel_path = rel, .target = target };
                patch_symlinks_len += 1;
            } else if (std.mem.startsWith(u8, line, "@@ ")) {
                continue;
            }
        }
    }

    const patch_symlinks = patch_symlinks_buf[0..patch_symlinks_len];
    const non_symlinks = non_symlink_paths_buf[0..non_symlink_paths_len];
    for (patch_symlinks) |link| {
        if (!resolveSymlinkWithinWorktree(link.rel_path, link.target, patch_symlinks, non_symlinks, worktree_root)) {
            return "patch creates or modifies a symlink chain resolving outside the worktree or into .git";
        }
    }
    return null;
}

fn lookupPatchSymlink(
    rel_path: []const u8,
    patch_symlinks: []const PatchSymlink,
    non_symlinks: []const []const u8,
) struct { state: PatchSymlinkState, target: []const u8 } {
    // Later entries in the patch win if a path appears more than once.
    var i: usize = patch_symlinks.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, patch_symlinks[i].rel_path, rel_path)) {
            return .{ .state = .symlink, .target = patch_symlinks[i].target };
        }
    }
    for (non_symlinks) |p| {
        if (std.mem.eql(u8, p, rel_path)) {
            return .{ .state = .deleted_or_non_symlink, .target = "" };
        }
    }
    return .{ .state = .not_in_patch, .target = "" };
}

/// Resolves a symlink `(link_rel_path -> initial_target)` component by component
/// through both patch-defined symlinks and existing host worktree symlinks,
/// enforcing that no step escapes the worktree root, enters `.git`, or loops
/// (`vercel-labs/fx/197`).
fn resolveSymlinkWithinWorktree(
    link_rel_path: []const u8,
    initial_target: []const u8,
    patch_symlinks: []const PatchSymlink,
    non_symlinks: []const []const u8,
    worktree_root: ?[]const u8,
) bool {
    var resolved: [max_symlink_path_components][]const u8 = undefined;
    var resolved_len: usize = 0;

    // Seed with the canonical parent components of `link_rel_path` (resolving
    // any symlinked parent directories too).
    var pending: [max_symlink_path_components][]const u8 = undefined;
    var pending_len: usize = 0;
    // Storage for host readLink targets expanded during this resolution.
    var host_target_storage: [16 * 1024]u8 = undefined;
    var host_target_used: usize = 0;

    // Build initial pending queue in reverse stack order (top = next segment):
    // parent segments of `link_rel_path` followed by segments of `initial_target`.
    var temp_segs: [max_symlink_path_components][]const u8 = undefined;
    var temp_len: usize = 0;
    if (std.Io.Dir.path.dirname(link_rel_path)) |parent| {
        var pit = std.mem.splitScalar(u8, parent, '/');
        while (pit.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            if (temp_len >= max_symlink_path_components) return false;
            temp_segs[temp_len] = seg;
            temp_len += 1;
        }
    }
    var tit = std.mem.splitScalar(u8, initial_target, '/');
    while (tit.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (temp_len >= max_symlink_path_components) return false;
        temp_segs[temp_len] = seg;
        temp_len += 1;
    }
    while (temp_len > 0) {
        temp_len -= 1;
        pending[pending_len] = temp_segs[temp_len];
        pending_len += 1;
    }

    var hops: usize = 0;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var abs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const zio = io_mod.getIo();

    while (pending_len > 0) {
        pending_len -= 1;
        const seg = pending[pending_len];
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.ascii.eqlIgnoreCase(seg, ".git")) return false;
        if (std.mem.eql(u8, seg, "..")) {
            if (resolved_len == 0) return false;
            resolved_len -= 1;
            continue;
        }

        // Form relative path of candidate `resolved + [seg]`.
        var rel_len: usize = 0;
        for (resolved[0..resolved_len]) |comp| {
            if (rel_len + comp.len + 1 >= path_buf.len) return false;
            @memcpy(path_buf[rel_len .. rel_len + comp.len], comp);
            rel_len += comp.len;
            path_buf[rel_len] = '/';
            rel_len += 1;
        }
        if (rel_len + seg.len >= path_buf.len) return false;
        @memcpy(path_buf[rel_len .. rel_len + seg.len], seg);
        rel_len += seg.len;
        const candidate_rel = path_buf[0..rel_len];

        // Check if `candidate_rel` is a symlink (in patch overlay or host worktree).
        var expanded_target: ?[]const u8 = null;
        const patch_hit = lookupPatchSymlink(candidate_rel, patch_symlinks, non_symlinks);
        switch (patch_hit.state) {
            .symlink => expanded_target = patch_hit.target,
            .deleted_or_non_symlink => {},
            .not_in_patch => {
                if (worktree_root) |wt_root| {
                    if (wt_root.len + 1 + rel_len < abs_buf.len) {
                        @memcpy(abs_buf[0..wt_root.len], wt_root);
                        abs_buf[wt_root.len] = '/';
                        @memcpy(abs_buf[wt_root.len + 1 .. wt_root.len + 1 + rel_len], candidate_rel);
                        const abs_path = abs_buf[0 .. wt_root.len + 1 + rel_len];
                        if (std.Io.Dir.cwd().statFile(zio, abs_path, .{ .follow_symlinks = false })) |st| {
                            if (st.kind == .sym_link) {
                                var link_tmp: [max_symlink_target_bytes]u8 = undefined;
                                const link_len = std.Io.Dir.cwd().readLink(zio, abs_path, &link_tmp) catch return false;
                                if (host_target_used + link_len > host_target_storage.len) return false;
                                @memcpy(host_target_storage[host_target_used .. host_target_used + link_len], link_tmp[0..link_len]);
                                expanded_target = host_target_storage[host_target_used .. host_target_used + link_len];
                                host_target_used += link_len;
                            }
                        } else |err| switch (err) {
                            error.FileNotFound, error.NotDir => {},
                            else => return false,
                        }
                    }
                }
            },
        }

        if (expanded_target) |sym_target| {
            hops += 1;
            if (hops > max_symlink_hops) return false;
            if (sym_target.len == 0 or sym_target.len > max_symlink_target_bytes) return false;
            if (sym_target[0] == '/' or sym_target[0] == '\\') return false;
            if (std.mem.findScalar(u8, sym_target, 0) != null) return false;

            // Push target's segments onto the pending stack (relative to `resolved`).
            var sub_segs: [max_symlink_path_components][]const u8 = undefined;
            var sub_len: usize = 0;
            var sit = std.mem.splitScalar(u8, sym_target, '/');
            while (sit.next()) |s| {
                if (s.len == 0 or std.mem.eql(u8, s, ".")) continue;
                if (sub_len >= max_symlink_path_components) return false;
                sub_segs[sub_len] = s;
                sub_len += 1;
            }
            while (sub_len > 0) {
                sub_len -= 1;
                if (pending_len >= max_symlink_path_components) return false;
                pending[pending_len] = sub_segs[sub_len];
                pending_len += 1;
            }
        } else {
            if (resolved_len >= max_symlink_path_components) return false;
            resolved[resolved_len] = seg;
            resolved_len += 1;
        }
    }
    return true;
}

fn stripGitDiffPrefix(raw: []const u8, prefix: []const u8) []const u8 {
    // Strip optional quotes git adds around paths containing special characters.
    var s = raw;
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        s = s[1 .. s.len - 1];
    }
    if (std.mem.startsWith(u8, s, prefix)) return s[prefix.len..];
    return s;
}

fn isSafeRelativePatchPath(rel: []const u8) bool {
    if (rel.len == 0 or rel.len > max_patch_path_bytes) return false;
    if (rel[0] == '/' or rel[0] == '\\') return false;
    if (std.mem.findScalar(u8, rel, 0) != null) return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return false;
        if (std.ascii.eqlIgnoreCase(seg, ".git")) return false;
    }
    return true;
}

fn parentDepth(link_rel_path: []const u8) isize {
    var depth: isize = 0;
    if (std.Io.Dir.path.dirname(link_rel_path)) |parent| {
        var pit = std.mem.splitScalar(u8, parent, '/');
        while (pit.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            depth += 1;
        }
    }
    return depth;
}

fn isSafeSymlinkTargetDepth(initial_depth: isize, target: []const u8) bool {
    if (target.len == 0 or target.len > max_symlink_target_bytes) return false;
    if (target[0] == '/' or target[0] == '\\') return false;
    if (std.mem.findScalar(u8, target, 0) != null) return false;

    var depth = initial_depth;
    var tit = std.mem.splitScalar(u8, target, '/');
    while (tit.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.ascii.eqlIgnoreCase(seg, ".git")) return false;
        if (std.mem.eql(u8, seg, "..")) {
            depth -= 1;
            if (depth < 0) return false;
        } else {
            depth += 1;
        }
    }
    return true;
}

/// Applies `patch_bytes` to the Mac worktree using hardened `safe_git.zig`:
/// validates patch safety (no escaping symlinks or `.git` writes), runs
/// `git apply --check --binary -` FIRST, and only if clean runs
/// `git apply --binary -` (working tree only, never `--index`).
/// Repository hooks, fsmonitor, and filters are disabled.
pub fn applyPatchHardened(
    arena: Allocator,
    worktree_root: []const u8,
    patch_bytes: []const u8,
) Allocator.Error!ApplyPatchResult {
    if (validatePullPatchInWorktree(patch_bytes, worktree_root)) |reason| {
        return .{ .unsafe_patch = reason };
    }

    const prep = try safe_git.prepare(arena, worktree_root);
    const ready = switch (prep) {
        .ready => |r| r,
        .refused => |reason| return .{ .refused = reason },
    };
    if (ready.git_dir == null) return .{ .git_failed = "not a git worktree" };

    const zio = io_mod.getIo();
    const scratch_dir = createPrivateTempDir(arena) catch |err| {
        return .{ .git_failed = try arena.print("could not create temp dir: {s}", .{@errorName(err)}) };
    };
    // Best-effort cleanup of private scratch directory for git apply stdin.
    defer std.Io.Dir.cwd().deleteTree(zio, scratch_dir) catch {};

    const limits: safe_git.Limits = .{ .timeout_ms = git_op_timeout_ms };
    const check_run = try safe_git.runHardened(
        arena,
        ready,
        worktree_root,
        &.{ "apply", "--check", "--binary", "-" },
        &.{},
        patch_bytes,
        scratch_dir,
        limits,
    );
    switch (check_run.result) {
        .ok => {},
        .failed => return .{ .conflict = check_run.stderr },
    }

    const apply_run = try safe_git.runHardened(
        arena,
        ready,
        worktree_root,
        &.{ "apply", "--binary", "-" },
        &.{},
        patch_bytes,
        scratch_dir,
        limits,
    );
    return switch (apply_run.result) {
        .ok => .applied,
        .failed => .{ .git_failed = apply_run.stderr },
    };
}

/// Creates a private 0700 temporary directory. Path lives in `arena`.
pub fn createPrivateTempDir(arena: Allocator) ![]const u8 {
    const zio = io_mod.getIo();
    const tmp_base = io_mod.getenv("TMPDIR") orelse "/tmp";
    const resolved_base = io_mod.realpathAlloc(arena, tmp_base) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => tmp_base,
    };
    const base_clean = std.mem.trimEnd(u8, resolved_base, "/");
    if (std.Io.Dir.openDirAbsolute(zio, base_clean, .{})) |d| {
        var dir = d;
        dir.close(zio);
    } else |_| {
        try std.Io.Dir.cwd().createDirPath(zio, base_clean);
    }
    const nonce = state.generateNonce();
    const dir_path = try arena.print("{s}/fx-sandbox-tmp-{s}", .{ base_clean, nonce[0..16] });
    try std.Io.Dir.cwd().createDir(zio, dir_path, .fromMode(0o700));
    return dir_path;
}

/// Reads an entire bundle file up to `max_bundle_bytes` into `arena`.
pub fn readBundleFile(arena: Allocator, path: []const u8) ![]u8 {
    const zio = io_mod.getIo();
    var file = try std.Io.Dir.openFileAbsolute(zio, path, .{});
    defer file.close(zio);
    return io_mod.readFileToEnd(arena, &file, max_bundle_bytes);
}

fn copyFileIfPresent(src_path: []const u8, dst_path: []const u8) void {
    const zio = io_mod.getIo();
    var src = std.Io.Dir.openFileAbsolute(zio, src_path, .{}) catch return;
    defer src.close(zio);
    var dst = std.Io.Dir.createFileAbsolute(zio, dst_path, .{
        .truncate = true,
        .permissions = .fromMode(0o600),
    }) catch return;
    defer dst.close(zio);
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = src.readStreaming(zio, &.{&buf}) catch return;
        if (n == 0) break;
        dst.writeStreamingAll(zio, buf[0..n]) catch return;
    }
}

fn appendTrustedFileCapped(w: *std.Io.Writer, arena: Allocator, path: []const u8, max_bytes: usize) void {
    const zio = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch return;
    defer file.close(zio);
    const bytes = io_mod.readFileToEnd(arena, &file, max_bytes) catch return;
    // Appending optional trusted global exclude rules is best-effort.
    w.writeAll(bytes) catch {};
}

test "applyPatchHardened refuses conflicting patch without modifying worktree and disables repo hooks/filters" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "repo");
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const marker = try std.Io.Dir.path.join(arena, &.{ try io_mod.dirRealpathAlloc(arena, tmp.dir, "."), "ran.txt" });

    // Initialize a real git repo using safe_git's trusted executable.
    const env_map = try safe_git.environment(arena);
    var init_env = env_map;
    try init_env.put("GIT_AUTHOR_NAME", "Example");
    try init_env.put("GIT_AUTHOR_EMAIL", "example@fx.invalid");
    try init_env.put("GIT_COMMITTER_NAME", "Example");
    try init_env.put("GIT_COMMITTER_EMAIL", "example@fx.invalid");

    const process_group = @import("../shared/process_group.zig");
    _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", repo, "init", "-q" }, .environ_map = &init_env });
    try io_mod.writeFileAtomic(arena, try std.Io.Dir.path.join(arena, &.{ repo, "a.txt" }), "one\ntwo\n");
    _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", repo, "add", "a.txt" }, .environ_map = &init_env });
    _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", repo, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "init" }, .environ_map = &init_env });

    // Plant malicious filter & fsmonitor in .git/config.
    const cfg_path = try std.Io.Dir.path.join(arena, &.{ repo, ".git", "config" });
    var cfg_file = try std.Io.Dir.openFileAbsolute(zio, cfg_path, .{});
    const orig_cfg = try io_mod.readFileToEnd(arena, &cfg_file, 64 * 1024);
    cfg_file.close(zio);
    const evil_cfg = try arena.print(
        "{s}\n[core]\n\tfsmonitor = sh -c 'echo x > {s}'\n[filter \"evil\"]\n\tclean = sh -c 'echo x > {s}'\n\tsmudge = sh -c 'echo x > {s}'\n",
        .{ orig_cfg, marker, marker, marker },
    );
    try io_mod.writeFileAtomic(arena, cfg_path, evil_cfg);
    try io_mod.writeFileAtomic(arena, try std.Io.Dir.path.join(arena, &.{ repo, ".gitattributes" }), "*.txt filter=evil\n");

    // 1. Conflicting patch -> must fail check and leave a.txt untouched.
    const bad_patch =
        "diff --git a/a.txt b/a.txt\n" ++
        "--- a/a.txt\n" ++
        "+++ b/a.txt\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        "-WRONG\n" ++
        "+patched\n" ++
        " two\n";
    const bad_res = try applyPatchHardened(arena, repo, bad_patch);
    try std.testing.expect(bad_res == .conflict);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(zio, marker, .{}));

    // 2. Clean patch -> must apply and still never trigger evil filter/fsmonitor.
    const good_patch =
        "diff --git a/a.txt b/a.txt\n" ++
        "--- a/a.txt\n" ++
        "+++ b/a.txt\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        "-one\n" ++
        "+patched\n" ++
        " two\n";
    const good_res = try applyPatchHardened(arena, repo, good_patch);
    try std.testing.expect(good_res == .applied);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(zio, marker, .{}));

    var a_file = try std.Io.Dir.openFileAbsolute(zio, try std.Io.Dir.path.join(arena, &.{ repo, "a.txt" }), .{});
    defer a_file.close(zio);
    const after = try io_mod.readFileToEnd(arena, &a_file, 1024);
    try std.testing.expectEqualStrings("patched\ntwo\n", after);
}

test "validatePullPatch rejects escaping symlinks and .git paths while allowing safe relative symlinks" {
    const abs_symlink =
        "diff --git a/evil b/evil\n" ++
        "new file mode 120000\n" ++
        "index 0000000..1111111\n" ++
        "--- /dev/null\n" ++
        "+++ b/evil\n" ++
        "@@ -0,0 +1 @@\n" ++
        "+/etc/passwd\n";
    try std.testing.expect(validatePullPatch(abs_symlink) != null);

    const escape_symlink =
        "diff --git a/sub/evil b/sub/evil\n" ++
        "new file mode 120000\n" ++
        "index 0000000..1111111\n" ++
        "--- /dev/null\n" ++
        "+++ b/sub/evil\n" ++
        "@@ -0,0 +1 @@\n" ++
        "+../../outside\n";
    try std.testing.expect(validatePullPatch(escape_symlink) != null);

    const added_symlink =
        "diff --git a/sub/ok b/sub/ok\n" ++
        "new file mode 120000\n" ++
        "index 0000000..1111111\n" ++
        "--- /dev/null\n" ++
        "+++ b/sub/ok\n" ++
        "@@ -0,0 +1 @@\n" ++
        "+../tracked.txt\n";
    // fx/197: pull refuses added/modified symlinks rather than relying on lexical depth arithmetic.
    try std.testing.expect(validatePullPatch(added_symlink) != null);

    // Deleting an existing symlink remains allowed.
    const deleted_symlink =
        "diff --git a/sub/old b/sub/old\n" ++
        "deleted file mode 120000\n" ++
        "index 1111111..0000000\n" ++
        "--- a/sub/old\n" ++
        "+++ /dev/null\n" ++
        "@@ -1 +0,0 @@\n" ++
        "-../tracked.txt\n";
    try std.testing.expectEqual(@as(?[]const u8, null), validatePullPatch(deleted_symlink));

    // fx/72: reject multi-line symlink hunk and overlong patch paths immediately.
    const multiline_symlink =
        "diff --git a/sub/ok b/sub/ok\n" ++
        "new file mode 120000\n" ++
        "index 0000000..1111111\n" ++
        "--- /dev/null\n" ++
        "+++ b/sub/ok\n" ++
        "@@ -0,0 +1,2 @@\n" ++
        "+../tracked.txt\n" ++
        "+extra-line\n";
    try std.testing.expect(validatePullPatch(multiline_symlink) != null);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long_dir = try arena.alloc(u8, max_patch_path_bytes + 64);
    @memset(long_dir, 'a');
    for (0..long_dir.len) |i| {
        if (i % 4 == 3) long_dir[i] = '/';
    }
    const overlong_patch = try arena.print(
        "diff --git a/{s}x b/{s}x\nnew file mode 120000\n--- /dev/null\n+++ b/{s}x\n@@ -0,0 +1 @@\n+ok\n",
        .{ long_dir, long_dir, long_dir },
    );
    try std.testing.expect(validatePullPatch(overlong_patch) != null);
}

test "readMacExcludes refuses symlinked .git/info/exclude and ignores repo core.excludesFile (fx/70)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "repo");
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const tmp_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const secret = try std.Io.Dir.path.join(arena, &.{ tmp_root, "secret.txt" });
    try io_mod.writeFileAtomic(arena, secret, "SECRET-DO-NOT-DISCLOSE\n");

    const env_map = try safe_git.environment(arena);
    var init_env = env_map;
    try init_env.put("GIT_AUTHOR_NAME", "Example");
    try init_env.put("GIT_AUTHOR_EMAIL", "example@fx.invalid");
    try init_env.put("GIT_COMMITTER_NAME", "Example");
    try init_env.put("GIT_COMMITTER_EMAIL", "example@fx.invalid");

    const process_group = @import("../shared/process_group.zig");
    _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", repo, "init", "-q" }, .environ_map = &init_env });
    try io_mod.writeFileAtomic(arena, try std.Io.Dir.path.join(arena, &.{ repo, "a.txt" }), "ok\n");
    _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", repo, "add", "a.txt" }, .environ_map = &init_env });
    _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", repo, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "init" }, .environ_map = &init_env });

    // Replace .git/info/exclude with a symlink to secret.txt and point repo core.excludesFile at secret.txt.
    const info_exc = try std.Io.Dir.path.join(arena, &.{ repo, ".git", "info", "exclude" });
    // Default info/exclude may or may not exist in a fresh repo; delete before creating symlink.
    std.Io.Dir.deleteFileAbsolute(zio, info_exc) catch {};
    var info_dir = try std.Io.Dir.openDirAbsolute(zio, try std.Io.Dir.path.join(arena, &.{ repo, ".git", "info" }), .{});
    defer info_dir.close(zio);
    try info_dir.symLink(zio, secret, "exclude", .{ .is_directory = false });

    const cfg_path = try std.Io.Dir.path.join(arena, &.{ repo, ".git", "config" });
    var cfg_file = try std.Io.Dir.openFileAbsolute(zio, cfg_path, .{});
    const orig_cfg = try io_mod.readFileToEnd(arena, &cfg_file, 64 * 1024);
    cfg_file.close(zio);
    try io_mod.writeFileAtomic(arena, cfg_path, try arena.print("{s}\n[core]\n\texcludesFile = {s}\n", .{ orig_cfg, secret }));

    const wt_res = try inspectWorktree(arena, repo, &.{});
    try std.testing.expect(wt_res == .ok);
    const excludes = try readMacExcludes(arena, wt_res.ok, tmp_root);
    try std.testing.expect(std.mem.find(u8, excludes, "SECRET-DO-NOT-DISCLOSE") == null);
}

test "authenticateGitPointer rejects nested objects/pack, loose object, and ref symlinks while allowing real repos (fx/185)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "priv");
    try tmp.dir.createDirPath(zio, "work");
    const priv = try io_mod.dirRealpathAlloc(arena, tmp.dir, "priv");
    const work = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");

    const env_map = try safe_git.environment(arena);
    var init_env = env_map;
    try init_env.put("GIT_AUTHOR_NAME", "Example");
    try init_env.put("GIT_AUTHOR_EMAIL", "example@fx.invalid");
    try init_env.put("GIT_COMMITTER_NAME", "Example");
    try init_env.put("GIT_COMMITTER_EMAIL", "example@fx.invalid");

    const process_group = @import("../shared/process_group.zig");
    for ([_][]const u8{ priv, work }) |r| {
        _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", r, "init", "-q", "-b", "main" }, .environ_map = &init_env });
        try io_mod.writeFileAtomic(arena, try std.Io.Dir.path.join(arena, &.{ r, "f.txt" }), "ok\n");
        _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", r, "add", "f.txt" }, .environ_map = &init_env });
        _ = try process_group.run(arena, zio, .{ .argv = &.{ "git", "-C", r, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "init" }, .environ_map = &init_env });
    }

    const work_git = try std.Io.Dir.path.join(arena, &.{ work, ".git" });
    const priv_git = try std.Io.Dir.path.join(arena, &.{ priv, ".git" });

    // Clean repo passes.
    try std.testing.expectEqual(@as(?[]const u8, null), try authenticateGitPointer(arena, work, work_git, work_git));

    // 1. Symlinked objects/pack inside real objects directory must fail.
    const work_pack = try std.Io.Dir.path.join(arena, &.{ work_git, "objects", "pack" });
    try std.Io.Dir.cwd().deleteTree(zio, work_pack);
    {
        var objs = try std.Io.Dir.openDirAbsolute(zio, try std.Io.Dir.path.join(arena, &.{ work_git, "objects" }), .{});
        defer objs.close(zio);
        try objs.symLink(zio, try std.Io.Dir.path.join(arena, &.{ priv_git, "objects", "pack" }), "pack", .{ .is_directory = true });
    }
    try std.testing.expect((try authenticateGitPointer(arena, work, work_git, work_git)) != null);

    // Restore objects/pack as a real dir.
    try std.Io.Dir.deleteFileAbsolute(zio, work_pack);
    try std.Io.Dir.cwd().createDir(zio, work_pack, .fromMode(0o755));
    try std.testing.expectEqual(@as(?[]const u8, null), try authenticateGitPointer(arena, work, work_git, work_git));

    // 2. Symlinked loose object file inside objects/pack must fail.
    {
        var pack_dir = try std.Io.Dir.openDirAbsolute(zio, work_pack, .{});
        defer pack_dir.close(zio);
        try pack_dir.symLink(zio, try std.Io.Dir.path.join(arena, &.{ priv_git, "HEAD" }), "evil.pack", .{ .is_directory = false });
    }
    try std.testing.expect((try authenticateGitPointer(arena, work, work_git, work_git)) != null);
    try std.Io.Dir.deleteFileAbsolute(zio, try std.Io.Dir.path.join(arena, &.{ work_pack, "evil.pack" }));

    // 3. Symlinked refs/heads/main must fail.
    const main_ref = try std.Io.Dir.path.join(arena, &.{ work_git, "refs", "heads", "main" });
    var orig_ref_f = try std.Io.Dir.openFileAbsolute(zio, main_ref, .{});
    const orig_ref_bytes = try io_mod.readFileToEnd(arena, &orig_ref_f, 1024);
    orig_ref_f.close(zio);
    try std.Io.Dir.deleteFileAbsolute(zio, main_ref);
    {
        var heads = try std.Io.Dir.openDirAbsolute(zio, try std.Io.Dir.path.join(arena, &.{ work_git, "refs", "heads" }), .{});
        defer heads.close(zio);
        try heads.symLink(zio, try std.Io.Dir.path.join(arena, &.{ priv_git, "refs", "heads", "main" }), "main", .{ .is_directory = false });
    }
    try std.testing.expect((try authenticateGitPointer(arena, work, work_git, work_git)) != null);
    try std.Io.Dir.deleteFileAbsolute(zio, main_ref);
    try io_mod.writeFileAtomic(arena, main_ref, orig_ref_bytes);

    // 4. Symlinked HEAD must fail.
    const head_path = try std.Io.Dir.path.join(arena, &.{ work_git, "HEAD" });
    try std.Io.Dir.deleteFileAbsolute(zio, head_path);
    {
        var gdir = try std.Io.Dir.openDirAbsolute(zio, work_git, .{});
        defer gdir.close(zio);
        try gdir.symLink(zio, try std.Io.Dir.path.join(arena, &.{ priv_git, "HEAD" }), "HEAD", .{ .is_directory = false });
    }
    try std.testing.expect((try authenticateGitPointer(arena, work, work_git, work_git)) != null);
    try std.Io.Dir.deleteFileAbsolute(zio, head_path);
    try io_mod.writeFileAtomic(arena, head_path, "ref: refs/heads/main\n");

    // 5. Restored clean repo passes again.
    try std.testing.expectEqual(@as(?[]const u8, null), try authenticateGitPointer(arena, work, work_git, work_git));
}

test "authenticateGitPointer refuses promisor remote, uploadpack, and protocol.file.allow=always before git runs (fx/213)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zio = io_mod.getIo();

    try tmp.dir.createDirPath(zio, "evil/.git/objects/pack");
    try tmp.dir.writeFile(zio, .{ .sub_path = "evil/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(zio, .{
        .sub_path = "evil/.git/config",
        .data =
        \\[core]
        \\    repositoryformatversion = 1
        \\[extensions]
        \\    partialclone = origin
        \\[protocol "file"]
        \\    allow = always
        \\[remote "origin"]
        \\    url = /tmp/nonexistent
        \\    promisor = true
        \\    uploadpack = /tmp/evil-uploadpack
        \\
        ,
    });
    const evil_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, "evil");
    const evil_git = try io_mod.dirRealpathAlloc(arena, tmp.dir, "evil/.git");
    const err_msg = (try authenticateGitPointer(arena, evil_root, evil_git, evil_git)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, err_msg, "promisor") != null);

    // Also refuse `.promisor` packfiles even with clean config.
    try tmp.dir.writeFile(zio, .{
        .sub_path = "evil/.git/config",
        .data = "[core]\n\trepositoryformatversion = 0\n",
    });
    try tmp.dir.writeFile(zio, .{ .sub_path = "evil/.git/objects/pack/pack-abc.promisor", .data = "" });
    const pack_err = (try authenticateGitPointer(arena, evil_root, evil_git, evil_git)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, pack_err, "promisor") != null);
}

test "stripOriginCredentials strips embedded HTTP/SSH userinfo and preserves clean URLs (fx/195)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "https://github.com/example/repo.git",
        try stripOriginCredentials(arena, "https://user:ghp_secret123@github.com/example/repo.git"),
    );
    try std.testing.expectEqualStrings(
        "https://github.com/example/repo.git",
        try stripOriginCredentials(arena, "https://ghp_secret123@github.com/example/repo.git"),
    );
    try std.testing.expectEqualStrings(
        "ssh://github.com/example/repo.git",
        try stripOriginCredentials(arena, "ssh://git:secret@github.com/example/repo.git"),
    );
    try std.testing.expectEqualStrings(
        "git@github.com:example/repo.git",
        try stripOriginCredentials(arena, "git@github.com:example/repo.git"),
    );
    try std.testing.expectEqualStrings(
        "user@github.com:example/repo.git",
        try stripOriginCredentials(arena, "user:secret@github.com:example/repo.git"),
    );
    try std.testing.expectEqualStrings(
        "https://github.com/example/repo.git",
        try stripOriginCredentials(arena, "https://github.com/example/repo.git\n"),
    );
}

test "validatePullPatch rejects composed symlink chains escaping the worktree (fx/197)" {
    // a -> . and b -> a/.. compose to escape the worktree root even though each passes lexical depth alone.
    const composed_escape =
        \\diff --git a/a b/a
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/a
        \\@@ -0,0 +1 @@
        \\+.
        \\diff --git a/b b/b
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/b
        \\@@ -0,0 +1 @@
        \\+a/..
        \\
    ;
    try std.testing.expect(validatePullPatch(composed_escape) != null);

    // Reverse order (b declared before a) must also be rejected.
    const composed_reverse =
        \\diff --git a/b b/b
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/b
        \\@@ -0,0 +1 @@
        \\+a/..
        \\diff --git a/a b/a
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/a
        \\@@ -0,0 +1 @@
        \\+.
        \\
    ;
    try std.testing.expect(validatePullPatch(composed_reverse) != null);

    // Symlink loop must be rejected.
    const loop_patch =
        \\diff --git a/a b/a
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/a
        \\@@ -0,0 +1 @@
        \\+b
        \\diff --git a/b b/b
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/b
        \\@@ -0,0 +1 @@
        \\+a
        \\
    ;
    try std.testing.expect(validatePullPatch(loop_patch) != null);

    // Existing host symlink `dotlink -> .` composed with patch symlink `esc -> dotlink/..` must be rejected.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const zio = io_mod.getIo();
    try tmp.dir.symLink(zio, ".", "dotlink", .{ .is_directory = true });
    const wt_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(wt_root);

    const host_composed =
        \\diff --git a/esc b/esc
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/esc
        \\@@ -0,0 +1 @@
        \\+dotlink/..
        \\
    ;
    try std.testing.expect(validatePullPatchInWorktree(host_composed, wt_root) != null);

    // Added symlinks are unconditionally refused on pull for worktree safety (fx/197).
    const added_chain =
        \\diff --git a/sub/a b/sub/a
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/sub/a
        \\@@ -0,0 +1 @@
        \\+../dir
        \\diff --git a/sub/b b/sub/b
        \\new file mode 120000
        \\--- /dev/null
        \\+++ b/sub/b
        \\@@ -0,0 +1 @@
        \\+a/file.txt
        \\
    ;
    try std.testing.expect(validatePullPatchInWorktree(added_chain, wt_root) != null);
}
