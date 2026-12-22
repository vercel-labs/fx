//! The one step that trusts a folder's hooks: what it would turn on (`review`), recording exactly that (`apply`), and
//! taking a folder's trust back (`untrust`). `fx hook trust` and `fx hook untrust` (and TUI `/hook trust` and
//! `/hook untrust`) are one-step, non-interactive, and hooks-only; they never modify `.mcp.json` server approval.
//! TUI `/trust` runs a two-step review and confirm flow (`/trust` then `/trust yes`) that can also approve `.mcp.json`
//! servers. Both share this module for hook trust (R1.4). `apply` refuses when any listed file's hooks changed after
//! `review`, so the person trusts only what they were shown.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const trust = @import("trust.zig");
const loader = @import("loader.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const text_utils = @import("../shared/text_utils.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// How long the step waits for another fx process to release the trust file. Past it, the step says the file is busy
/// and changes nothing.
pub const trust_lock_wait_ms: u32 = 3000;
const trace_mask_bytes: usize = 256;

/// Outcome of `apply` or `untrust`.
pub const ApplyResult = struct {
    saved: bool = false,
    upgraded_v1: bool = false,
    backup_written: bool = false,
};

/// User-facing warning printed after upgrading a version 1 trust file to version 2.
pub fn v1UpgradeWarning(backed_up_v1: bool) []const u8 {
    return if (backed_up_v1)
        "warning: upgraded hooks trust file from v1 to v2 (backup saved to hooks-trust.json.v1.bak). Other-workspace v1 approvals and prior disabled entries were cleared; re-apply any `fx hook disable` rules you still need."
    else
        "warning: upgraded hooks trust file from v1 to v2 (existing hooks-trust.json.v1.bak kept). Other-workspace v1 approvals and prior disabled entries were cleared; re-apply any `fx hook disable` rules you still need.";
}

/// One hook as the step lists it. Strings are owned by the review's arena.
pub const ListedHook = struct {
    id: []const u8,
    event: []const u8,
    /// Empty when the hook has no matcher.
    matcher: []const u8,
    command: []const u8,
};

/// One hook source the step approves, with every hook it holds. Strings are owned by the review's arena.
pub const ListedFile = struct {
    hook_file: loader.HookFile,
    /// The file's name as the person reads it (`loader.shownName`).
    shown: []const u8,
    hooks: []const ListedHook,
};

/// What one trust step would turn on in one workspace. Owns its memory; free it with deinit.
pub const Review = struct {
    arena: std.heap.ArenaAllocator,
    workspace_root: []const u8,
    /// Set when the folder itself must be recorded: it has repo hook files and the person has not trusted it.
    trust_folder: bool = false,
    /// The sources whose hooks do not run now, in file order: each must be approved with the hash listed here.
    files: []const ListedFile = &.{},
    /// Set when fx does not trust this folder as a whole. Then the step lists and records nothing.
    refusal: ?trust.FolderRefusal = null,
    /// Set when the trust file was refused. Then the step records nothing until the person fixes it.
    trust_refused: bool = false,
    /// Set when the trust file uses a schema version newer than `trust.current_version`.
    trust_newer_version: bool = false,
    /// Set when the trust file uses schema version 1 and awaits upgrade to version 2.
    trust_v1_migrating: bool = false,

    pub fn deinit(self: *Review) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn isEmpty(self: *const Review) bool {
        return !self.trust_folder and self.files.len == 0;
    }
};

/// The command line a hook runs: the shell text, or the argv items joined by spaces, each quoted as a shell would
/// need it, so the list shows exactly what runs (R4.6). Allocated with `arena`, or borrowed from `command`.
pub fn commandText(arena: std.mem.Allocator, command: hooks.config.Command) std.mem.Allocator.Error![]const u8 {
    return switch (command) {
        .shell => |text| text,
        .argv => |items| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (items, 0..) |item, index| {
                if (index > 0) try out.append(arena, ' ');
                try out.appendSlice(arena, try command_lex.quoteWord(arena, item));
            }
            break :blk out.items;
        },
    };
}

/// Reads the workspace's hook files and lists what one trust step turns on. The caller frees the review.
pub fn review(gpa: std.mem.Allocator, paths: loader.Paths) std.mem.Allocator.Error!Review {
    var result: Review = .{ .arena = .init(gpa), .workspace_root = &.{} };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();
    result.workspace_root = try arena.dupe(u8, paths.workspace_root);

    var snapshot = try loader.load(gpa, paths);
    defer snapshot.deinit(gpa);
    result.trust_refused = snapshot.trust_refused;
    result.trust_newer_version = snapshot.trust_newer_version;
    result.trust_v1_migrating = snapshot.trust_v1_migrating;
    result.refusal = try trust.resolvedFolderRefusalInHome(arena, paths.home, paths.workspace_root);
    if (result.trust_refused or result.refusal != null) return result;

    var files: collections.List(ListedFile) = .empty;
    var has_repo_file = false;
    for (snapshot.hook_files) |hook_file| {
        if (hook_file.owner() == .repo) has_repo_file = true;
        if (hook_file.state == .runs) continue;
        try files.append(arena, try listFile(arena, &snapshot, hook_file));
    }
    result.files = files.items;
    result.trust_folder = has_repo_file and !snapshot.folder_trusted;
    return result;
}

/// A copy of one source and its hooks, in `arena`.
fn listFile(arena: std.mem.Allocator, snapshot: *const loader.Snapshot, hook_file: loader.HookFile) std.mem.Allocator.Error!ListedFile {
    var copy = hook_file;
    copy.path = try arena.dupe(u8, hook_file.path);
    var listed: collections.List(ListedHook) = .empty;
    for (snapshot.files[hook_file.file_index].hooks) |*hook| {
        if (hook.layer != hook_file.layer) continue;
        try listed.append(arena, .{
            .id = try arena.dupe(u8, hook.id),
            .event = hook.event.fileName(),
            .matcher = try arena.dupe(u8, hook.matcher_text),
            .command = try arena.dupe(u8, try commandText(arena, hook.command)),
        });
    }
    return .{
        .hook_file = copy,
        .shown = try arena.dupe(u8, try loader.shownName(arena, hook_file.path, snapshot.workspace_root)),
        .hooks = listed.items,
    };
}

/// Neither step asks who runs it: each caller refuses fx's own agent (`AI_AGENT=fx`, `trust.refusedForAgent`) at its
/// own entry, before it reads a hook file, so each path has one check.
pub const ApplyError = std.mem.Allocator.Error || error{
    /// fx does not trust this folder as a whole, or the trust file was refused.
    TrustRefused,
    /// Another fx process held the trust file past `trust_lock_wait_ms`.
    TrustFileBusy,
    /// A listed file's hooks are not what the review listed any more.
    HooksChanged,
    /// The trust file uses a newer schema version than this build writes; it was left untouched.
    TrustFileNewerVersion,
    /// A trust-file list reached `trust.max_entries`; run `fx hook untrust` in old folders first.
    TrustFileTooManyEntries,
    /// The encoded trust file exceeds the 1 MiB limit; run `fx hook untrust` in old folders first.
    TrustFileTooLarge,
    /// The trust file could not be locked or saved; the trace names why.
    TrustFileNotSaved,
};

/// Records what `listed` lists: the folder, when it must be, and each listed source with the hash it was listed with.
/// Each file is read again first, under the trust file's lock, and a file whose hooks changed since the review refuses
/// the whole step (`tests/tla/hooks/FolderTrust.tla` NoHookFromChangedFile). Returns whether the trust file changed
/// (including upgrading an on-disk version 1 trust file to version 2) and whether a `.v1.bak` backup was written.
pub fn apply(gpa: std.mem.Allocator, home: []const u8, listed: *const Review) ApplyError!ApplyResult {
    if (listed.refusal != null or listed.trust_refused) return error.TrustRefused;
    const trust_file = try trust.path(gpa, home);
    defer gpa.free(trust_file);
    const lock = try lockTrustFile(gpa, trust_file);
    defer lock.release();
    var store = try loadForChange(gpa, trust_file);
    defer store.deinit(gpa);
    if (store.version > trust.current_version) return error.TrustFileNewerVersion;
    const upgrading_v1 = store.version == 1;

    for (listed.files) |file| {
        const hook_file = file.hook_file;
        const now = (try loader.hooksSha256Now(gpa, hook_file.path, hook_file.file_layer, hook_file.layer, listed.workspace_root)) orelse return error.HooksChanged;
        if (!std.mem.eql(u8, &now, &hook_file.hooks_sha256)) return error.HooksChanged;
    }
    var changed = false;
    if (listed.trust_folder and try store.trustFolder(gpa, listed.workspace_root)) changed = true;
    for (listed.files) |file| {
        if (try store.approve(gpa, file.hook_file.source(listed.workspace_root), file.hook_file.hooks_sha256)) changed = true;
    }
    const wrote = changed or upgrading_v1;
    if (!wrote) return .{};
    const save_res = try saveStore(gpa, trust_file, &store);
    return .{
        .saved = true,
        .upgraded_v1 = upgrading_v1,
        .backup_written = save_res.backed_up_v1,
    };
}

/// Takes back the trust of `workspace_root`: forgets the folder and the approvals of its own hook files. The person's
/// own files keep their approvals. `saved` reports whether the folder's trust changed (an on-disk version 1 file is
/// still backed up and upgraded to version 2 with `upgraded_v1 = true` without claiming the folder was previously
/// trusted under version 2).
pub fn untrust(gpa: std.mem.Allocator, home: []const u8, workspace_root: []const u8) ApplyError!ApplyResult {
    const trust_file = try trust.path(gpa, home);
    defer gpa.free(trust_file);
    const lock = try lockTrustFile(gpa, trust_file);
    defer lock.release();
    var store = try loadForChange(gpa, trust_file);
    defer store.deinit(gpa);
    if (store.version > trust.current_version) return error.TrustFileNewerVersion;
    const upgrading_v1 = store.version == 1;

    var repo_files: [loader.repo_hook_files.len][]u8 = undefined;
    var made: usize = 0;
    defer for (repo_files[0..made]) |file_path| gpa.free(file_path);
    for (loader.repo_hook_files) |relative| {
        repo_files[made] = try std.Io.Dir.path.join(gpa, &.{ workspace_root, relative });
        made += 1;
    }
    const changed = store.untrustFolder(gpa, workspace_root, &repo_files);
    if (!changed and !upgrading_v1) return .{};
    const save_res = try saveStore(gpa, trust_file, &store);
    return .{
        .saved = changed,
        .upgraded_v1 = upgrading_v1,
        .backup_written = save_res.backed_up_v1,
    };
}

fn lockTrustFile(gpa: std.mem.Allocator, trust_file: []const u8) ApplyError!trust.WriteLock {
    return trust.lockWriters(gpa, trust_file, trust_lock_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TrustFileBusy => {
            if (debug_trace.isScopeEnabled("hooks")) {
                var path_buf: [trace_mask_bytes]u8 = undefined;
                debug_trace.logf("hooks", "the trust step could not lock {s}: TrustFileBusy wait_ms={d}", .{
                    text_utils.maskSecretsCutShortInto(trace_mask_bytes, &path_buf, trust_file),
                    trust_lock_wait_ms,
                });
            }
            return error.TrustFileBusy;
        },
        else => {
            traceNotSaved("lock", err);
            return error.TrustFileNotSaved;
        },
    };
}

fn loadForChange(gpa: std.mem.Allocator, trust_file: []const u8) ApplyError!trust.Store {
    return trust.load(gpa, trust_file) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TrustRefused,
    };
}

fn saveStore(gpa: std.mem.Allocator, trust_file: []const u8, store: *const trust.Store) ApplyError!trust.SaveResult {
    return trust.save(gpa, trust_file, store) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TrustFileNewerVersion => return error.TrustFileNewerVersion,
        error.TrustFileTooManyEntries => return error.TrustFileTooManyEntries,
        error.TrustFileTooLarge => return error.TrustFileTooLarge,
        else => {
            traceNotSaved("save", err);
            return error.TrustFileNotSaved;
        },
    };
}

fn traceNotSaved(step: []const u8, err: anyerror) void {
    debug_trace.logf("hooks", "the trust step could not {s} the trust file: {s}", .{ step, @errorName(err) });
}

/// Writes each listed source and its hooks, one hook to a line with its id first, as `/trust` and `fx hook trust`
/// print them. The id is what `fx hook disable` names, so a renamed hook shows its new id here:
///
///     .fx/hooks.json
///       guard  PreToolUse shell: ./guard.sh
///
/// Text from the files is made terminal-safe (R4.6).
pub fn writeListing(writer: *std.Io.Writer, files: []const ListedFile) std.Io.Writer.Error!void {
    for (files) |file| {
        try writer.print("  {f}\n", .{text_utils.terminalSafe(file.shown)});
        for (file.hooks) |hook| {
            try writer.print("    {f}  {s}", .{ text_utils.terminalSafe(hook.id), hook.event });
            if (hook.matcher.len > 0) try writer.print(" {f}", .{text_utils.terminalSafe(hook.matcher)});
            try writer.print(": {f}\n", .{text_utils.terminalSafe(hook.command)});
        }
    }
}

/// The words for a folder fx does not trust as a whole.
pub fn refusalText(refusal: trust.FolderRefusal) []const u8 {
    return switch (refusal) {
        .filesystem_root => "fx doesn't trust the filesystem root as a whole.",
        .parent_of_home => "fx doesn't trust a folder that holds your home folder as a whole.",
        .inside_profile => "fx doesn't trust a folder inside its profile as a whole.",
    };
}

test "an argv command shows each item as the shell reads it back, so the list shows what runs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items = [_][]u8{
        try arena.dupe(u8, "sh"),
        try arena.dupe(u8, "-c"),
        try arena.dupe(u8, "a b"),
        try arena.dupe(u8, "it's"),
        try arena.dupe(u8, ""),
        try arena.dupe(u8, "./guard.sh"),
    };
    try std.testing.expectEqualStrings(
        "sh -c 'a b' 'it'\\''s' '' ./guard.sh",
        try commandText(arena, .{ .argv = &items }),
    );
    var shell_text = "echo 'a b' | grep a".*;
    try std.testing.expectEqualStrings("echo 'a b' | grep a", try commandText(arena, .{ .shell = &shell_text }));
}

test "a review lists each waiting source with its hooks, and apply records exactly what it listed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const project = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project);
    try io_mod.writeFileAtomic(alloc, project, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"guard\",\"command\":\"./guard.sh\"}]}]}}");

    var first = try review(alloc, .{ .home = home, .workspace_root = workspace });
    defer first.deinit();
    try std.testing.expect(first.trust_folder);
    try std.testing.expectEqual(@as(usize, 1), first.files.len);
    try std.testing.expectEqualStrings(".fx/hooks.json", first.files[0].shown);
    try std.testing.expectEqualStrings("./guard.sh", first.files[0].hooks[0].command);

    var listing: std.Io.Writer.Allocating = .init(alloc);
    defer listing.deinit();
    try writeListing(&listing.writer, first.files);
    try std.testing.expectEqualStrings("  .fx/hooks.json\n    guard  PreToolUse shell: ./guard.sh\n", listing.written());

    try std.testing.expectEqual(ApplyResult{ .saved = true }, try apply(alloc, home, &first));

    var after = try review(alloc, .{ .home = home, .workspace_root = workspace });
    defer after.deinit();
    try std.testing.expect(after.isEmpty());

    try std.testing.expectEqual(ApplyResult{ .saved = true }, try untrust(alloc, home, workspace));
    var again = try review(alloc, .{ .home = home, .workspace_root = workspace });
    defer again.deinit();
    try std.testing.expect(again.trust_folder);
    try std.testing.expectEqual(@as(usize, 1), again.files.len);
}

test "apply refuses a listing whose file changed after the review, and records nothing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = io_mod.getIo();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const project = try std.Io.Dir.path.join(alloc, &.{ workspace, ".fx/hooks.json" });
    defer alloc.free(project);
    try io_mod.writeFileAtomic(alloc, project, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"a\"}]}]}}");

    var listed = try review(alloc, .{ .home = home, .workspace_root = workspace });
    defer listed.deinit();
    try io_mod.writeFileAtomic(alloc, project, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"b\"}]}]}}");
    try std.testing.expectError(error.HooksChanged, apply(alloc, home, &listed));

    const trust_file = try trust.path(alloc, home);
    defer alloc.free(trust_file);
    var store = try trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    try std.testing.expect(!store.isFolderTrusted(workspace));
}

test "apply and untrust upgrade v1 files cleanly and refuse newer schema versions even on no-op" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home/.fx");
    try tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    try tmp.dir.createDirPath(io, "ws-a/.fx");
    try tmp.dir.createDirPath(io, "ws-b/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const ws_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws-a");
    defer alloc.free(ws_a);
    const ws_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "ws-b");
    defer alloc.free(ws_b);
    const project_a = try std.Io.Dir.path.join(alloc, &.{ ws_a, ".fx/hooks.json" });
    defer alloc.free(project_a);
    try io_mod.writeFileAtomic(alloc, project_a, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"id\":\"ga\",\"command\":\"true\"}]}]}}");

    const trust_file = try trust.path(alloc, home);
    defer alloc.free(trust_file);
    const v1_raw = try alloc.print(
        "{{\"version\":1,\"trusted\":[],\"folders\":[\"{s}\",\"{s}\"],\"approved\":[{{\"path\":\"{s}\",\"hooks_sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}],\"disabled\":[{{\"workspace\":\"{s}\",\"id\":\"gb\"}}]}}",
        .{ ws_a, ws_b, project_a, ws_b },
    );
    defer alloc.free(v1_raw);
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});

    var listed = try review(alloc, .{ .home = home, .workspace_root = ws_a });
    defer listed.deinit();
    try std.testing.expect(listed.trust_v1_migrating);
    try std.testing.expect(!listed.trust_newer_version);
    try std.testing.expectEqual(
        ApplyResult{ .saved = true, .upgraded_v1 = true, .backup_written = true },
        try apply(alloc, home, &listed),
    );
    try std.testing.expect(std.mem.find(u8, v1UpgradeWarning(true), "backup saved to hooks-trust.json.v1.bak") != null);
    try std.testing.expect(std.mem.find(u8, v1UpgradeWarning(false), "existing hooks-trust.json.v1.bak kept") != null);

    const backup_path = try alloc.print("{s}.v1.bak", .{trust_file});
    defer alloc.free(backup_path);
    {
        var bak = try std.Io.Dir.openFileAbsolute(io, backup_path, .{});
        defer bak.close(io);
        const bak_bytes = try io_mod.readFileToEnd(alloc, &bak, 4096);
        defer alloc.free(bak_bytes);
        try std.testing.expectEqualStrings(v1_raw, bak_bytes);
    }
    {
        var upgraded = try trust.load(alloc, trust_file);
        defer upgraded.deinit(alloc);
        try std.testing.expectEqual(trust.current_version, upgraded.version);
        try std.testing.expect(upgraded.isFolderTrusted(ws_a));
        try std.testing.expect(!upgraded.isFolderTrusted(ws_b));
        try std.testing.expectEqual(@as(usize, 0), upgraded.disabled.items.len);
    }

    // Untrust on v1 returns saved=false while still upgrading the file to version 2.
    try std.Io.Dir.deleteFileAbsolute(io, backup_path);
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    try std.testing.expectEqual(
        ApplyResult{ .saved = false, .upgraded_v1 = true, .backup_written = true },
        try untrust(alloc, home, ws_a),
    );
    try std.Io.Dir.cwd().access(io, backup_path, .{});
    {
        var upgraded = try trust.load(alloc, trust_file);
        defer upgraded.deinit(alloc);
        try std.testing.expectEqual(trust.current_version, upgraded.version);
        try std.testing.expectEqual(@as(usize, 0), upgraded.folders.items.len);
    }

    // Re-running apply/untrust when .v1.bak already exists reports backup_written=false.
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    try std.testing.expectEqual(
        ApplyResult{ .saved = false, .upgraded_v1 = true, .backup_written = false },
        try untrust(alloc, home, ws_a),
    );

    // Version 3 is refused on both apply (even with an empty review) and untrust, untouched.
    const v3_raw = "{\"version\":3,\"future\":[1,2,3]}";
    try io_mod.writeFileAtomic(alloc, trust_file, v3_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    var v3_review = try review(alloc, .{ .home = home, .workspace_root = ws_a });
    defer v3_review.deinit();
    try std.testing.expect(v3_review.trust_newer_version);
    try std.testing.expect(!v3_review.trust_v1_migrating);
    var empty_review: Review = .{ .arena = .init(alloc), .workspace_root = ws_a };
    defer empty_review.deinit();
    try std.testing.expectError(error.TrustFileNewerVersion, apply(alloc, home, &empty_review));
    try std.testing.expectError(error.TrustFileNewerVersion, untrust(alloc, home, ws_a));
    {
        var kept = try std.Io.Dir.openFileAbsolute(io, trust_file, .{});
        defer kept.close(io);
        const kept_bytes = try io_mod.readFileToEnd(alloc, &kept, 4096);
        defer alloc.free(kept_bytes);
        try std.testing.expectEqualStrings(v3_raw, kept_bytes);
    }
}
