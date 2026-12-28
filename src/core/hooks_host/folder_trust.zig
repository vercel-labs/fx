//! The old hooks' part of the folder trust step: lists the hook files that wait for trust and checks each
//! one's hook hash again under the trust file's lock. The folder review and trust file live in
//! `src/core/folder_trust/folder_trust.zig`.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const loader = @import("loader.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const folder_trust = @import("../folder_trust/folder_trust.zig");
const io_mod = @import("../shared/io.zig");

/// The command line a hook runs: the shell text, or the argv items joined by spaces, each quoted as a shell would
/// need it, so the list shows exactly what runs (RULES S8). Allocated with `arena`, or borrowed from `command`.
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
pub fn review(gpa: std.mem.Allocator, paths: loader.Paths) std.mem.Allocator.Error!folder_trust.Review {
    var snapshot = try loader.load(gpa, paths);
    defer snapshot.deinit(gpa);

    var has_repo_file = false;
    for (snapshot.hook_files) |hook_file| {
        if (hook_file.owner() == .repo) has_repo_file = true;
    }
    var result = try folder_trust.review(gpa, paths.workspace_root, .{
        .trust_refused = snapshot.trust_refused,
        .folder_trusted = snapshot.folder_trusted,
        .has_repo_file = has_repo_file,
    });
    errdefer result.deinit();
    if (result.trust_refused or result.refusal != null) return result;

    const arena = result.arena.allocator();
    var files: collections.List(folder_trust.ListedFile) = .empty;
    var kinds: collections.List(FileKind) = .empty;
    for (snapshot.hook_files) |hook_file| {
        if (hook_file.state == .runs) continue;
        try files.append(arena, try listFile(arena, &snapshot, hook_file, result.workspace_root));
        try kinds.append(arena, .{ .file_layer = hook_file.file_layer, .layer = hook_file.layer });
    }
    result.files = files.items;
    const context = try arena.create(CheckContext);
    context.* = .{ .kinds = kinds.items };
    result.check = .{ .context = context, .same = checkSame };
    return result;
}

/// A copy of one source and its hooks, in `arena`.
fn listFile(arena: std.mem.Allocator, snapshot: *const loader.Snapshot, hook_file: loader.HookFile, workspace_root: []const u8) std.mem.Allocator.Error!folder_trust.ListedFile {
    var listed: collections.List(folder_trust.ListedHook) = .empty;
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
        .path = try arena.dupe(u8, hook_file.path),
        .shown = try arena.dupe(u8, try loader.shownName(arena, hook_file.path, snapshot.workspace_root)),
        .hooks = listed.items,
        .workspace = if (hook_file.layer == .workspace) workspace_root else null,
        .hooks_sha256 = hook_file.hooks_sha256,
    };
}

const FileKind = struct { file_layer: hooks.config.Layer, layer: hooks.config.Layer };
const CheckContext = struct { kinds: []const FileKind };

/// Checks that a listed file's hooks are still the ones the review listed.
fn checkSame(context: *const anyopaque, alloc: std.mem.Allocator, review_value: *const folder_trust.Review, index: usize) folder_trust.ApplyError!bool {
    const ctx: *const CheckContext = @ptrCast(@alignCast(context));
    const kind = ctx.kinds[index];
    const file = review_value.files[index];
    const now = (try loader.hooksSha256Now(alloc, file.path, kind.file_layer, kind.layer, review_value.workspace_root)) orelse return false;
    return std.mem.eql(u8, &now, &file.hooks_sha256);
}

/// Takes back the trust of `workspace_root`, including the approvals of the repo's own hook files.
pub fn untrust(gpa: std.mem.Allocator, home: []const u8, workspace_root: []const u8) folder_trust.ApplyError!bool {
    return folder_trust.untrust(gpa, home, workspace_root, &loader.repo_hook_files);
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
    try folder_trust.writeListing(&listing.writer, first.files);
    try std.testing.expectEqualStrings("  .fx/hooks.json\n    guard  PreToolUse shell: ./guard.sh\n", listing.written());

    try std.testing.expect(try folder_trust.apply(alloc, home, &first));

    var after = try review(alloc, .{ .home = home, .workspace_root = workspace });
    defer after.deinit();
    try std.testing.expect(after.isEmpty());

    try std.testing.expect(try untrust(alloc, home, workspace));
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
    try std.testing.expectError(error.HooksChanged, folder_trust.apply(alloc, home, &listed));

    const trust_file = try folder_trust.path(alloc, home);
    defer alloc.free(trust_file);
    var store = try folder_trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    try std.testing.expect(!store.isFolderTrusted(workspace));
}
