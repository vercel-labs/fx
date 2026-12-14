//! Mac-side hardened git operations for `fx sandbox` copy, push, diff, and pull.
//!
//! Every git subprocess goes through `src/core/shell_command/safe_git.zig`
//! (hooks, fsmonitor, filters, signature verification, and lazy fetch disabled)
//! so repository config can never execute arbitrary programs on the Mac (R4.4).
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const copy_scope = @import("../runner/copy_scope.zig");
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

    // Authenticate `<top>/.git` before bundling history (`vercel-labs/fx/180`):
    // a planted `.git` file pointing at an unrelated local repository must not
    // cause fx to bundle and upload that repository's history into the sandbox.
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
/// `<git_dir>` lives under `<common_dir>/worktrees/` (`vercel-labs/fx/180`).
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

    // Reject alternate object stores or symlinked objects dirs that could pull
    // commits from an unrelated local repository outside consent (`vercel-labs/fx/180`).
    if (try hasExternalObjectStore(arena, real_git_dir)) |msg| return msg;
    if (!std.mem.eql(u8, real_common, real_git_dir)) {
        if (try hasExternalObjectStore(arena, real_common)) |msg| return msg;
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
    if (std.Io.Dir.cwd().statFile(zio, objects_path, .{ .follow_symlinks = false })) |ost| {
        if (ost.kind == .sym_link) {
            return "refusing to copy worktree: git objects directory is a symlink";
        }
    } else |_| {}
    const alt_path = try std.Io.Dir.path.join(arena, &.{ objects_path, "info", "alternates" });
    if (std.Io.Dir.cwd().statFile(zio, alt_path, .{ .follow_symlinks = false })) |_| {
        return "refusing to copy worktree: git objects/info/alternates is not allowed";
    } else |_| {}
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
/// tokens or passwords never cross into the sandbox (`vercel-labs/fx/77`).
/// Returned slice lives in `arena`.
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
/// embedded credentials stripped (`vercel-labs/fx/77`).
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
/// - Precomputes parent depth once per file header (never per hunk line) and
///   rejects any added or modified symlink (`120000`) whose target is overlong,
///   multi-line, absolute, escapes above the worktree root, targets `.git`, or
///   uses a binary patch where the target cannot be verified.
/// Returns `null` when safe, or a short reason string when refused.
pub fn validatePullPatch(patch_bytes: []const u8) ?[]const u8 {
    if (patch_bytes.len > max_patch_bytes) return "patch exceeds maximum size limit";

    var current_parent_depth: isize = 0;
    var has_current_path = false;
    var creates_or_edits_symlink = false;
    var symlink_added_lines: usize = 0;
    var deleting_file = false;
    var in_hunk = false;

    var it = std.mem.splitScalar(u8, patch_bytes, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            current_parent_depth = 0;
            has_current_path = false;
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
                has_current_path = false;
                current_parent_depth = 0;
            } else {
                const rel = stripGitDiffPrefix(p, "b/");
                if (!isSafeRelativePatchPath(rel)) return "patch targets an unsafe path outside the worktree or inside .git";
                has_current_path = true;
                current_parent_depth = parentDepth(rel);
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "--- ")) {
            const p = line[4..];
            if (!std.mem.eql(u8, p, "/dev/null")) {
                const rel = stripGitDiffPrefix(p, "a/");
                if (!isSafeRelativePatchPath(rel)) return "patch references an unsafe path outside the worktree or inside .git";
            }
            continue;
        }
        if (!in_hunk) {
            if (std.mem.startsWith(u8, line, "new file mode 120000") or
                std.mem.startsWith(u8, line, "new mode 120000") or
                (std.mem.startsWith(u8, line, "index ") and std.mem.endsWith(u8, line, " 120000")))
            {
                creates_or_edits_symlink = true;
                continue;
            }
            if (std.mem.startsWith(u8, line, "deleted file mode ")) {
                deleting_file = true;
                continue;
            }
            if (std.mem.startsWith(u8, line, "GIT binary patch")) {
                if (creates_or_edits_symlink and !deleting_file) {
                    return "patch contains a binary symlink entry whose target cannot be verified";
                }
                continue;
            }
            if (std.mem.startsWith(u8, line, "@@ ")) {
                in_hunk = true;
                continue;
            }
        } else if (creates_or_edits_symlink and !deleting_file) {
            if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++ ")) {
                symlink_added_lines += 1;
                if (symlink_added_lines > 1) {
                    return "patch contains a malformed multi-line symlink target";
                }
                if (!has_current_path) {
                    return "patch contains a symlink hunk without a target path";
                }
                const target = line[1..];
                if (!isSafeSymlinkTargetDepth(current_parent_depth, target)) {
                    return "patch creates or modifies a symlink pointing outside the worktree or into .git";
                }
            } else if (std.mem.startsWith(u8, line, "@@ ")) {
                continue;
            }
        }
    }
    return null;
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
    if (validatePullPatch(patch_bytes)) |reason| {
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

    const safe_symlink =
        "diff --git a/sub/ok b/sub/ok\n" ++
        "new file mode 120000\n" ++
        "index 0000000..1111111\n" ++
        "--- /dev/null\n" ++
        "+++ b/sub/ok\n" ++
        "@@ -0,0 +1 @@\n" ++
        "+../tracked.txt\n";
    try std.testing.expectEqual(@as(?[]const u8, null), validatePullPatch(safe_symlink));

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

test "stripOriginCredentials strips embedded HTTP/SSH userinfo and preserves clean URLs" {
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
