//! Files under a search root for `glob_files` and `grep_files`, listed by the
//! native indexer and current at the time of the call. A search of the
//! workspace or of an ordinary folder in it reuses the saved `@`-completion
//! snapshot when the folders and rule files it depended on are unchanged; a
//! folder, filtered, or depth-bounded search never reuses a snapshot cut at
//! the candidate cap. Any other search scans its root.
//! Nothing here saves a snapshot, so searches outside the workspace leave no
//! trace under `file-index/` under the fx profile folder.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const file_index = @import("file_index.zig");
const glob_pattern = @import("glob_pattern.zig");
const indexer = @import("../indexer/indexer.zig");
const pathing = @import("pathing.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

fn cancelRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |flag| flag.load(.acquire) else false;
}

pub const default_candidate_cap: usize = 100_000;
const max_relative_path_bytes: usize = 2048;
pub const default_skipped_names: []const []const u8 = &indexer.default_skipped_names;

pub const Options = struct {
    /// Turn cancel flag. A raise stops a fresh scan promptly and makes the
    /// listing return `error.Cancelled`.
    cancel: ?*const std.atomic.Value(bool) = null,
    candidate_cap: usize = default_candidate_cap,
    /// Maximum 1-based file depth relative to `absolute_root`, or null for
    /// unbounded traversal. Files directly inside `absolute_root` are depth 1.
    max_depth: ?usize = null,
    /// Folder and file names skipped outside repositories and below an
    /// ignored root. Never applied inside a repository.
    skipped_names: []const []const u8 = default_skipped_names,
    /// Optional filter applied before counting a file toward `candidate_cap`.
    /// When set, a cached snapshot cut at its cap is skipped so matching files
    /// past the unfiltered prefix are still discovered.
    file_filter: ?indexer.FileFilter = null,
    /// Optional filter applied to each root-level folder name before a fresh
    /// scan enters it. The scan tree is marked `dir_filtered`, and
    /// `saveSnapshot` refuses it; pruned folders' skipped-name entries are not
    /// named in the listing's skipped-by-name note because their files cannot
    /// match the filter that pruned them.
    dir_filter: ?indexer.FileFilter = null,
    include_hidden: bool = false,
    /// Keep hidden folders inside a repository, where git's rules alone
    /// decide, as `git grep` did. Outside one, `include_hidden` decides.
    include_hidden_in_repository: bool = false,
};

pub const Listing = struct {
    /// Relative to the search root, sorted bytewise. Owned by the arena.
    files: []const []const u8,
    candidate_cap: usize,
    /// The cap, the visited file limit, or an unreadable folder or rule file
    /// left files out.
    incomplete: bool,
    /// The candidate cap stopped the listing.
    cap_reached: bool,
    /// The filtered scan reached `indexer.default_max_visited_files`.
    visit_limit_reached: bool = false,
    skipped_overlong: usize,
    skipped_by_name: SkippedByName,
};

/// The entries a listing left out because of their name, which happens
/// outside a git repository and below an ignored root.
pub const SkippedByName = struct {
    count: usize = 0,
    /// Their distinct names, sorted bytewise. Owned by the listing's arena.
    names: []const []const u8 = &.{},
};

pub const Error = Allocator.Error || error{ FileNotFound, Cancelled };

fn matchGlobPattern(context: ?*const anyopaque, relative_path: []const u8) bool {
    const pattern: *const glob_pattern.Pattern = @ptrCast(@alignCast(context.?));
    return pattern.matchesPath(relative_path);
}

/// Adapts a compiled glob pattern into a read-only `indexer.FileFilter` that
/// borrows `pattern` for the duration of the `list` call.
pub fn patternFilter(pattern: *const glob_pattern.Pattern) indexer.FileFilter {
    return .{ .context = pattern, .matches = matchGlobPattern };
}

/// Lists the files under `absolute_root`. `alloc` must be thread-safe; the
/// result is owned by `arena`.
pub fn list(alloc: Allocator, arena: Allocator, workspace_root: []const u8, absolute_root: []const u8, options: Options) Error!Listing {
    if (options.cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
    if (relativeInside(workspace_root, absolute_root)) |subtree| {
        if (try listFromSnapshot(alloc, arena, workspace_root, subtree, options)) |listing| return listing;
    }
    var result = indexer.scan(alloc, absolute_root, .{
        .dir_filter = options.dir_filter,
        .candidate_cap = options.candidate_cap,
        .max_depth = options.max_depth,
        .max_path_bytes = max_relative_path_bytes,
        .skipped_names = options.skipped_names,
        .file_filter = options.file_filter,
    }, options.cancel) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => return error.FileNotFound,
        error.Canceled => return error.Cancelled,
    };
    defer result.deinit();
    debug_trace.logf("core", "tool files scanned entries={d} incomplete={} cap_reached={}", .{ result.tree.entries.len, result.tree.incomplete, result.tree.cap_reached });
    var collect_options = options;
    collect_options.file_filter = null;
    return collect(arena, &result.tree, "", collect_options);
}

/// `absolute_root` relative to `workspace_root`, "" for the root itself, or
/// null when it lies outside.
fn relativeInside(workspace_root: []const u8, absolute_root: []const u8) ?[]const u8 {
    if (workspace_root.len == 0 or !pathing.pathInside(workspace_root, absolute_root)) return null;
    return std.mem.trimStart(u8, absolute_root[workspace_root.len..], "/");
}

/// Whether the workspace tree's entries below `subtree` are exactly what a
/// scan of that folder would list: the walk entered it as an ordinary folder
/// of the workspace, not as a nested repository's boundary and not below an
/// ignored folder, where a direct scan applies the plain rules instead.
fn subtreeFromSnapshot(tree: *const indexer.Tree, subtree: []const u8) bool {
    if (subtree.len == 0) return true;
    for (tree.folders) |folder| {
        if (std.mem.eql(u8, folder.rel, subtree)) return !folder.boundary and !folder.excluded;
    }
    return false;
}

const FilterState = enum { unfiltered, filtered };
const DepthScope = enum { unbounded, bounded };

/// Whether the cap lets `tree` answer a search of `subtree`. A tree cut at
/// the cap holds only the sorted prefix with its first files: a folder past
/// the cut lost its files, a filtered search may have matching files past it,
/// a depth-bounded search may have had shallow files displaced by deeper ones,
/// and another cap would cut elsewhere. Only an unfiltered, unbounded search
/// of the whole workspace with the same cap gets that list from a new scan.
fn capAllowsReuse(tree: *const indexer.Tree, subtree: []const u8, candidate_cap: usize, filter_state: FilterState, depth_scope: DepthScope) bool {
    if ((filter_state == .filtered or depth_scope == .bounded) and tree.cap_reached) return false;
    var files: usize = 0;
    for (tree.entries) |entry| files += @intFromBool(entry.kind == .file);
    if (files > candidate_cap) return false;
    return !tree.cap_reached or (subtree.len == 0 and files == candidate_cap);
}

fn listFromSnapshot(alloc: Allocator, arena: Allocator, workspace_root: []const u8, subtree: []const u8, options: Options) (Allocator.Error || error{Cancelled})!?Listing {
    if (cancelRequested(options.cancel)) return error.Cancelled;
    const roots = [_][]const u8{workspace_root};
    const path = (try file_index.snapshotPath(arena, &roots)) orelse return null;
    var snapshot = (try indexer.loadSnapshot(alloc, path, &roots)) orelse return null;
    defer snapshot.deinit();
    if (cancelRequested(options.cancel)) return error.Cancelled;
    const tree = &snapshot.trees[0];
    const filter_state: FilterState = if (options.file_filter != null) .filtered else .unfiltered;
    const depth_scope: DepthScope = if (options.max_depth == null) .unbounded else .bounded;
    if (!capAllowsReuse(tree, subtree, options.candidate_cap, filter_state, depth_scope)) return null;
    if (!subtreeFromSnapshot(tree, subtree)) return null;
    if (!depthAllowsReuse(tree, subtree, options)) return null;
    if (cancelRequested(options.cancel)) return error.Cancelled;
    if (!indexer.isCurrent(tree, workspace_root, options.skipped_names, if (subtree.len == 0) null else subtree)) return null;
    if (cancelRequested(options.cancel)) return error.Cancelled;
    debug_trace.logf("core", "tool files reused snapshot entries={d} subtree_bytes={d}", .{ tree.entries.len, subtree.len });
    const listing = try collect(arena, tree, subtree, options);
    if (cancelRequested(options.cancel)) return error.Cancelled;
    return listing;
}

/// The path of a file entry relative to `subtree`, or null when the entry is
/// not a file or is outside the subtree.
fn subtreePath(entry: indexer.Entry, subtree: []const u8) ?[]const u8 {
    if (entry.kind != .file) return null;
    return belowSubtree(entry.path, subtree);
}

/// `path` relative to `subtree`, or null when it is not below it.
fn belowSubtree(path: []const u8, subtree: []const u8) ?[]const u8 {
    if (subtree.len == 0) return path;
    if (path.len <= subtree.len + 1 or !std.mem.startsWith(u8, path, subtree) or path[subtree.len] != '/') return null;
    return path[subtree.len + 1 ..];
}

/// 1-based depth of a non-empty root-relative path (direct children are 1).
fn pathDepth(path: []const u8) usize {
    return std.mem.count(u8, path, "/") + 1;
}

/// Whether a non-empty root-relative path has 1-based depth at most `max_depth`.
fn pathWithinDepth(path: []const u8, max_depth: ?usize) bool {
    const limit = max_depth orelse return true;
    return pathDepth(path) <= limit;
}

/// Returns the entry's basename when a skipped path belongs in the listing's
/// skipped-by-name note, or null when unconfigured or filtered out as hidden.
fn skippedNoteName(path: []const u8, skipped_names: []const []const u8, keep_hidden: bool) ?[]const u8 {
    const name = std.Io.Dir.path.basename(path);
    if (!isSkippedName(skipped_names, name)) return null;
    if (!keep_hidden and (pathContainsHiddenDirectoryComponent(path) or isHiddenName(name))) return null;
    return name;
}

/// The entries `tree` skipped by name below `subtree` whose files the listing
/// would otherwise have shown. Unless hidden folders are kept, that leaves out
/// a skip below a hidden folder and a hidden name such as `.next`, whose files
/// the hidden filter drops anyway (`tests/tla/indexer/SkipNote.tla`
/// NoteHonest). Only names in `skipped_names` count, so a snapshot can never
/// put other text in the note. Folders pruned by `dir_filter` were never read,
/// so entries skipped by name inside them are not named: no file below a
/// pruned folder can match the pattern that pruned it.
fn skippedByName(arena: Allocator, tree: *const indexer.Tree, subtree: []const u8, skipped_names: []const []const u8, keep_hidden: bool, max_depth: ?usize) Allocator.Error!SkippedByName {
    var count: usize = 0;
    var names: std.ArrayList([]const u8) = .empty;
    for (tree.skipped) |entry| {
        const path = belowSubtree(entry, subtree) orelse continue;
        if (!pathWithinDepth(path, max_depth)) continue;
        const name = skippedNoteName(path, skipped_names, keep_hidden) orelse continue;
        count += 1;
        if (!isSkippedName(names.items, name)) try names.append(arena, try arena.dupe(u8, name));
    }
    sort_utils.sort([]const u8, names.items, {}, nameLessThan);
    return .{ .count = count, .names = names.items };
}

fn isSkippedName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// Whether a single path component names a hidden entry (excluding `.` and `..`).
pub fn isHiddenName(name: []const u8) bool {
    return name.len > 1 and name[0] == '.' and !std.mem.eql(u8, name, "..");
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn keepHidden(tree: *const indexer.Tree, options: Options) bool {
    return options.include_hidden or (options.include_hidden_in_repository and tree.repository);
}

/// Whether a cached snapshot can answer a depth-bounded listing with the same
/// warnings and `skipped_by_name` note as a fresh bounded scan. Whole-tree
/// `incomplete` / `skipped_overlong` counts may originate deeper than
/// `max_depth`, and `tree.skipped` omits entry kind so a skipped directory at
/// `max_depth` cannot be distinguished from a skipped file.
fn depthAllowsReuse(tree: *const indexer.Tree, subtree: []const u8, options: Options) bool {
    const limit = options.max_depth orelse return true;
    if (tree.incomplete or tree.skipped_overlong > 0) return false;
    if (limit == 0) return true;
    const keep_hidden = keepHidden(tree, options);
    for (tree.skipped) |entry| {
        const path = belowSubtree(entry, subtree) orelse continue;
        if (pathDepth(path) != limit) continue;
        if (skippedNoteName(path, options.skipped_names, keep_hidden) != null) return false;
    }
    return true;
}

fn collect(arena: Allocator, tree: *const indexer.Tree, subtree: []const u8, options: Options) Allocator.Error!Listing {
    const keep_hidden = keepHidden(tree, options);
    // Reserve once for every file in the subtree, so the list never grows.
    // Only the cheap checks run here; hidden paths are left out while filling.
    var upper: usize = 0;
    for (tree.entries) |entry| {
        const path = subtreePath(entry, subtree) orelse continue;
        if (pathWithinDepth(path, options.max_depth)) upper += 1;
    }
    const files = try arena.alloc([]const u8, upper);
    var count: usize = 0;
    for (tree.entries) |entry| {
        const path = subtreePath(entry, subtree) orelse continue;
        if (!pathWithinDepth(path, options.max_depth)) continue;
        if (!keep_hidden and pathContainsHiddenDirectoryComponent(path)) continue;
        if (options.file_filter) |filter| {
            if (!filter.matches(filter.context, path)) continue;
        }
        files[count] = try arena.dupe(u8, path);
        count += 1;
    }
    return .{
        // The unused tail belongs to the arena like the rest of the listing.
        .files = files[0..count],
        .candidate_cap = options.candidate_cap,
        .incomplete = tree.incomplete or tree.cap_reached or tree.visit_limit_reached,
        .cap_reached = tree.cap_reached,
        .visit_limit_reached = tree.visit_limit_reached,
        .skipped_overlong = tree.skipped_overlong,
        .skipped_by_name = try skippedByName(arena, tree, subtree, options.skipped_names, keep_hidden, options.max_depth),
    };
}

/// What a candidate list may have left out, for the notes a file tool appends.
pub const Completeness = struct {
    /// The cap, the visited file limit, or an unreadable folder or git file
    /// left files out.
    incomplete: bool = false,
    /// The candidate cap stopped the listing.
    cap_reached: bool = false,
    /// The filtered scan reached `indexer.default_max_visited_files`.
    visit_limit_reached: bool = false,
    candidate_cap: usize = default_candidate_cap,
    skipped_overlong: usize = 0,
    skipped_by_name: SkippedByName = .{},

    pub fn of(listing: Listing) Completeness {
        return .{
            .incomplete = listing.incomplete,
            .cap_reached = listing.cap_reached,
            .visit_limit_reached = listing.visit_limit_reached,
            .candidate_cap = listing.candidate_cap,
            .skipped_overlong = listing.skipped_overlong,
            .skipped_by_name = listing.skipped_by_name,
        };
    }

    /// Names the reason files may be missing: the cap, the visited file limit,
    /// folders and git files fx could not read, overlong paths, or entries
    /// skipped by name. Entries skipped by name inside dir-filtered pruned
    /// folders are not named; no file there can match the pruning pattern.
    pub fn writeNotes(self: Completeness, writer: *std.Io.Writer) error{OutOfMemory}!void {
        if (self.cap_reached) {
            fmt_rt.print(writer, "... candidate list may be incomplete; candidate cap {d} reached before all files were discovered\n", .{self.candidate_cap}) catch return error.OutOfMemory;
        } else if (self.visit_limit_reached) {
            fmt_rt.print(writer, "... candidate list may be incomplete; visited file limit {d} reached before all files were checked\n", .{indexer.default_max_visited_files}) catch return error.OutOfMemory;
        } else if (self.incomplete) {
            writer.writeAll("... candidate list may be incomplete; some folders or git files could not be read\n") catch return error.OutOfMemory;
        }
        if (self.skipped_overlong > 0) {
            fmt_rt.print(writer, "... skipped {d} overlong candidate path{s}\n", .{ self.skipped_overlong, if (self.skipped_overlong == 1) "" else "s" }) catch return error.OutOfMemory;
        }
        const skipped = self.skipped_by_name;
        if (skipped.count > 0) {
            fmt_rt.print(writer, "... skipped {d} entr{s} named ", .{ skipped.count, if (skipped.count == 1) "y" else "ies" }) catch return error.OutOfMemory;
            for (skipped.names, 0..) |name, index| {
                fmt_rt.print(writer, "{s}{s}", .{ if (index == 0) "" else ", ", name }) catch return error.OutOfMemory;
            }
            writer.writeAll(" outside a git repository; pass path to search one\n") catch return error.OutOfMemory;
        }
    }
};

/// Whether a folder in `path` (not its last component) is hidden.
pub fn pathContainsHiddenDirectoryComponent(path: []const u8) bool {
    var rest = path;
    while (std.mem.findScalar(u8, rest, '/')) |slash| {
        if (isHiddenName(rest[0..slash])) return true;
        rest = rest[slash + 1 ..];
    }
    return false;
}

test "hidden directory components exclude descendants but not hidden files" {
    try std.testing.expect(pathContainsHiddenDirectoryComponent(".github/workflows/ci.yml"));
    try std.testing.expect(pathContainsHiddenDirectoryComponent("src/.cache/item"));
    try std.testing.expect(pathContainsHiddenDirectoryComponent(".../item"));
    try std.testing.expect(pathContainsHiddenDirectoryComponent("..hidden/item"));
    try std.testing.expect(!pathContainsHiddenDirectoryComponent(".gitignore"));
    try std.testing.expect(!pathContainsHiddenDirectoryComponent("src/.env"));
    try std.testing.expect(!pathContainsHiddenDirectoryComponent("./src/main.zig"));
    try std.testing.expect(!pathContainsHiddenDirectoryComponent("../src/main.zig"));
    try std.testing.expect(!pathContainsHiddenDirectoryComponent("src/../main.zig"));
    try std.testing.expect(!pathContainsHiddenDirectoryComponent(".."));

    try std.testing.expect(!isHiddenName(""));
    try std.testing.expect(!isHiddenName("."));
    try std.testing.expect(!isHiddenName(".."));
    try std.testing.expect(!isHiddenName("visible"));
    try std.testing.expect(isHiddenName("..."));
    try std.testing.expect(isHiddenName(".env"));
    try std.testing.expect(isHiddenName("..hidden"));
    try std.testing.expect(isHiddenName(".github"));
}

test "listing with a root dir filter omits folders whose names cannot start a match" {
    const KeepOnly = struct {
        fn matches(_: ?*const anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "kept");
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ "root/kept/a.txt", "root/other/b.txt" }) |sub_path| {
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(sub_path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x" });
    }
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, "root");
    const listing = try list(std.testing.allocator, arena, root, root, .{ .dir_filter = .{ .matches = KeepOnly.matches } });
    try std.testing.expectEqual(@as(usize, 1), listing.files.len);
    try std.testing.expectEqualStrings("kept/a.txt", listing.files[0]);
}

test "listing stops promptly when the cancel flag is raised during a walk" {
    const CancelAfterFirst = struct {
        flag: *std.atomic.Value(bool),
        seen: *std.atomic.Value(usize),
        fn matches(ctx: ?*const anyopaque, _: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            if (self.seen.fetchAdd(1, .monotonic) == 0) self.flag.store(true, .release);
            return true;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "root");
    for (0..200) |index| {
        var name_buf: [32]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.mem.print(&name_buf, "root/f{d:0>3}.txt", .{index}), .data = "x" });
    }
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, "root");
    var cancel = std.atomic.Value(bool).init(false);
    var seen = std.atomic.Value(usize).init(0);
    const filter: CancelAfterFirst = .{ .flag = &cancel, .seen = &seen };
    const started_ns = @import("../shared/io.zig").nanoTimestamp();
    try std.testing.expectError(error.Cancelled, list(std.testing.allocator, arena, root, root, .{
        .cancel = &cancel,
        .file_filter = .{ .context = &filter, .matches = CancelAfterFirst.matches },
    }));
    const elapsed_ns = @import("../shared/io.zig").nanoTimestamp() - started_ns;
    try std.testing.expect(seen.load(.acquire) < 200);
    try std.testing.expect(elapsed_ns < 5 * std.time.ns_per_s);
}

test "listing sees a file created a moment earlier and honors hidden and custom names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ "root/a.txt", "root/.hidden/h.txt", "root/build/out.o", "root/vendor/v.txt", "root/sub/s.txt" }) |sub_path| {
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(sub_path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x" });
    }
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, "root");

    // The temporary folder sits below an ignored path, so the skipped names
    // apply; `build` is skipped by default.
    const first = try list(std.testing.allocator, arena, root, root, .{});
    try std.testing.expectEqual(@as(usize, 3), first.files.len);
    try std.testing.expectEqualStrings("a.txt", first.files[0]);
    try std.testing.expectEqualStrings("sub/s.txt", first.files[1]);
    try std.testing.expectEqualStrings("vendor/v.txt", first.files[2]);

    try tmp.dir.writeFile(io, .{ .sub_path = "root/sub/new.txt", .data = "x" });
    const custom = try list(std.testing.allocator, arena, root, root, .{ .skipped_names = &.{"vendor"}, .include_hidden = true });
    const want = [_][]const u8{ ".hidden/h.txt", "a.txt", "build/out.o", "sub/new.txt", "sub/s.txt" };
    try std.testing.expectEqual(want.len, custom.files.len);
    for (want, custom.files) |expected, actual| try std.testing.expectEqualStrings(expected, actual);

    const sub = try list(std.testing.allocator, arena, root, try std.Io.Dir.path.join(arena, &.{ root, "sub" }), .{});
    try std.testing.expectEqual(@as(usize, 2), sub.files.len);
    try std.testing.expectEqualStrings("new.txt", sub.files[0]);

    try std.testing.expectError(error.FileNotFound, list(std.testing.allocator, arena, root, try std.Io.Dir.path.join(arena, &.{ root, "missing" }), .{}));
}

fn testNotes(arena: Allocator, listing: Listing) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try Completeness.of(listing).writeNotes(&out.writer);
    return out.written();
}

test "a listing outside a repository notes the entries it skipped by name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    // `tools/build` is a file: the names skip files too.
    for ([_][]const u8{ "root/src/app.py", "root/build/config.py", "root/build/dist/deep.py", "root/dist/old.py", "root/app/build/gen.py", "root/tools/build", "root/.next/cache.js", "root/.cache/coverage/c.js" }) |sub_path| {
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(sub_path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x" });
    }
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, "root");

    // The temporary folder sits below an ignored path, so the skipped names
    // apply as they do outside a repository. `build/dist` is inside a skipped
    // folder and was never read. `.next` and `.cache/coverage` are left out
    // with the hidden folders.
    const whole = try list(std.testing.allocator, arena, root, root, .{});
    try std.testing.expectEqualStrings("... skipped 4 entries named build, dist outside a git repository; pass path to search one\n", try testNotes(arena, whole));

    const hidden = try list(std.testing.allocator, arena, root, root, .{ .include_hidden = true });
    try std.testing.expectEqualStrings("... skipped 6 entries named .next, build, coverage, dist outside a git repository; pass path to search one\n", try testNotes(arena, hidden));

    const app = try list(std.testing.allocator, arena, root, try std.Io.Dir.path.join(arena, &.{ root, "app" }), .{});
    try std.testing.expectEqual(@as(usize, 0), app.files.len);
    try std.testing.expectEqualStrings("... skipped 1 entry named build outside a git repository; pass path to search one\n", try testNotes(arena, app));

    // Passing the skipped folder as the path searches it.
    const build = try list(std.testing.allocator, arena, root, try std.Io.Dir.path.join(arena, &.{ root, "build" }), .{});
    try std.testing.expectEqual(@as(usize, 1), build.files.len);
    try std.testing.expectEqualStrings("config.py", build.files[0]);
    try std.testing.expectEqualStrings("... skipped 1 entry named dist outside a git repository; pass path to search one\n", try testNotes(arena, build));

    const src = try list(std.testing.allocator, arena, root, try std.Io.Dir.path.join(arena, &.{ root, "src" }), .{});
    try std.testing.expectEqualStrings("", try testNotes(arena, src));

    const none = try list(std.testing.allocator, arena, root, root, .{ .skipped_names = &.{} });
    try std.testing.expectEqualStrings("", try testNotes(arena, none));
}

test "a reused tree reports only the skipped entries below the searched folder" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]indexer.Entry{
        .{ .path = "app", .kind = .directory },
        .{ .path = "app/main.py", .kind = .file },
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/a.py", .kind = .file },
    };
    // As a snapshot holds them: sorted, and one name no option skips, which
    // must never reach the note.
    const skipped = [_][]const u8{ ".cache/dist", "app/.next", "app/build", "build", "odd\nname", "web/node_modules" };
    const names = [_][]const u8{ ".next", "build", "dist", "node_modules" };
    const tree: indexer.Tree = .{ .root = "/w", .root_inode = 1, .scan_started_ns = 0, .repository = false, .incomplete = false, .cap_reached = false, .skipped_overlong = 0, .skipped_names = &names, .skipped = &skipped, .entries = &entries, .folders = &.{}, .sources = &.{} };

    const whole = try collect(arena, &tree, "", .{ .skipped_names = &names });
    try std.testing.expectEqualStrings("... skipped 3 entries named build, node_modules outside a git repository; pass path to search one\n", try testNotes(arena, whole));
    const app = try collect(arena, &tree, "app", .{ .skipped_names = &names });
    try std.testing.expectEqualStrings("... skipped 1 entry named build outside a git repository; pass path to search one\n", try testNotes(arena, app));
    const app_hidden = try collect(arena, &tree, "app", .{ .skipped_names = &names, .include_hidden = true });
    try std.testing.expectEqualStrings("... skipped 2 entries named .next, build outside a git repository; pass path to search one\n", try testNotes(arena, app_hidden));
    const src = try collect(arena, &tree, "src", .{ .skipped_names = &names });
    try std.testing.expectEqualStrings("", try testNotes(arena, src));
}

test "a saved file-index snapshot loads or is refused on fuzzed bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../shared/io.zig").dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    const fuzz_seed = @import("fuzz_seed");
    // Each listing saved and loaded, then with noise written at the start of the payload and 40 bytes in.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{ .{ .bytes = "\x00\x00\xff\xffjunk" }, .{ .int = 0 } }, &.{ .{ .bytes = "z" }, .{ .int = 40 } } };
    const seeds = fuzz_seed.slicesThen(.{
        "build",
        "app/build\x00web/node_modules\x00.next",
        "odd\nname\x00/\x00dist/",
        "\xff\xfe\x01",
        "",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole(SnapshotFuzz{ .dir = dir }, fuzzSnapshot, &seeds);
    try std.testing.fuzz(SnapshotFuzz{ .dir = dir }, fuzzSnapshot, .{ .corpus = &(seeds ++ @import("fuzz_corpus").file_index_snapshot.*) });
}

test "every saved input of the file_index_snapshot fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").file_index_snapshot, file_index_snapshot_buffer_bytes);
}

const SnapshotFuzz = struct { dir: []const u8 };

/// The most bytes of an input that `fuzzSnapshot` reads. A saved input past it
/// reads as empty.
const file_index_snapshot_buffer_bytes = 512;

/// Saves a tree whose skipped entries come from the input and loads it back,
/// then writes more input over the saved payload under a digest that matches
/// it and loads again. Whatever loads must collect without failing, and its
/// note may name only the skipped names the listing was given.
fn fuzzSnapshot(context: SnapshotFuzz, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    const io_mod = @import("../shared/io.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [file_index_snapshot_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    var skipped: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, bytes, 0);
    while (parts.next()) |part| if (part.len > 0) try skipped.append(arena, part);
    const roots = [_][]const u8{"/w"};
    const entries = [_]indexer.Entry{.{ .path = "a.txt", .kind = .file }};
    const tree: indexer.Tree = .{ .root = roots[0], .root_inode = 1, .scan_started_ns = 0, .repository = false, .incomplete = false, .cap_reached = false, .skipped_overlong = 0, .skipped_names = default_skipped_names, .skipped = skipped.items, .entries = &entries, .folders = &.{}, .sources = &.{} };
    const path = try std.Io.Dir.path.join(arena, &.{ context.dir, "fuzz.idx" });
    try indexer.saveSnapshot(arena, path, &.{tree});
    {
        var loaded = (try indexer.loadSnapshot(alloc, path, &roots)) orelse return error.TestUnexpectedResult;
        defer loaded.deinit();
        try std.testing.expectEqual(skipped.items.len, loaded.trees[0].skipped.len);
        for (skipped.items, loaded.trees[0].skipped) |want, have| try std.testing.expectEqualStrings(want, have);
        try expectConfiguredNote(arena, &loaded.trees[0]);
    }

    // The file is the format's first line, a SHA-256 of the payload, and the
    // payload (src/core/indexer/snapshot.zig).
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    const saved = io_mod.readFileToEnd(arena, &file, 1024 * 1024) catch |err| {
        file.close(io_mod.getIo());
        return err;
    };
    file.close(io_mod.getIo());
    const digest_at = (std.mem.findScalar(u8, saved, '\n') orelse return error.TestUnexpectedResult) + 1;
    const payload_at = digest_at + std.crypto.hash.sha2.Sha256.digest_length;
    var noise: [64]u8 = undefined;
    const noise_bytes = noise[0..smith.slice(&noise)];
    if (payload_at < saved.len) {
        const at = payload_at + smith.index(saved.len - payload_at);
        for (noise_bytes, at..) |byte, index| {
            if (index >= saved.len) break;
            saved[index] = byte;
        }
    }
    std.crypto.hash.sha2.Sha256.hash(saved[payload_at..], saved[digest_at..payload_at][0..std.crypto.hash.sha2.Sha256.digest_length], .{});
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = path, .data = saved, .flags = .{ .permissions = .fromMode(0o600) } });
    var garbled = (try indexer.loadSnapshot(alloc, path, &roots)) orelse return;
    defer garbled.deinit();
    for (garbled.trees) |*loaded_tree| try expectConfiguredNote(arena, loaded_tree);
}

fn expectConfiguredNote(arena: Allocator, tree: *const indexer.Tree) !void {
    for ([_]bool{ false, true }) |include_hidden| {
        const listing = try collect(arena, tree, "", .{ .include_hidden = include_hidden });
        const skipped = listing.skipped_by_name;
        try std.testing.expect(skipped.count <= tree.skipped.len);
        try std.testing.expect(skipped.names.len <= skipped.count);
        for (skipped.names) |name| try std.testing.expect(isSkippedName(default_skipped_names, name));
    }
}

test "subfolder searches reuse the workspace tree only for ordinary folders" {
    const folders = [_]std.meta.Elem(@FieldType(indexer.Tree, "folders")){
        .{ .rel = "", .inode = 1, .mtime_ns = 0, .ctime_ns = 0, .reusable = true },
        .{ .rel = "src", .inode = 2, .mtime_ns = 0, .ctime_ns = 0, .reusable = true },
        .{ .rel = "inner", .inode = 3, .mtime_ns = 0, .ctime_ns = 0, .reusable = true, .boundary = true },
        .{ .rel = "build", .inode = 4, .mtime_ns = 0, .ctime_ns = 0, .reusable = true, .excluded = true },
    };
    const tree: indexer.Tree = .{ .root = "/w", .root_inode = 1, .scan_started_ns = 0, .repository = true, .incomplete = false, .cap_reached = false, .skipped_overlong = 0, .skipped_names = &.{}, .entries = &.{}, .folders = &folders, .sources = &.{} };
    try std.testing.expect(subtreeFromSnapshot(&tree, ""));
    try std.testing.expect(subtreeFromSnapshot(&tree, "src"));
    try std.testing.expect(!subtreeFromSnapshot(&tree, "inner"));
    try std.testing.expect(!subtreeFromSnapshot(&tree, "build"));
    try std.testing.expect(!subtreeFromSnapshot(&tree, "vendor"));
    try std.testing.expectEqualStrings("src/core", relativeInside("/w", "/w/src/core").?);
    try std.testing.expectEqualStrings("", relativeInside("/w", "/w").?);
    try std.testing.expect(relativeInside("/w", "/workspace") == null);
    try std.testing.expect(relativeInside("/w", "/other") == null);
}

test "a tree cut at the cap answers only a whole-workspace search with the same cap" {
    const entries = [_]indexer.Entry{
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/a.zig", .kind = .file },
        .{ .path = "src/b.zig", .kind = .file },
        .{ .path = "tools", .kind = .directory },
    };
    var tree: indexer.Tree = .{ .root = "/w", .root_inode = 1, .scan_started_ns = 0, .repository = true, .incomplete = false, .cap_reached = false, .skipped_overlong = 0, .skipped_names = &.{}, .entries = &entries, .folders = &.{}, .sources = &.{} };
    // Folder rows do not count: two files fit a cap of two.
    try std.testing.expect(capAllowsReuse(&tree, "", 2, .unfiltered, .unbounded));
    try std.testing.expect(capAllowsReuse(&tree, "src", 2, .unfiltered, .unbounded));
    try std.testing.expect(capAllowsReuse(&tree, "", 2, .filtered, .unbounded));
    try std.testing.expect(capAllowsReuse(&tree, "src", 2, .filtered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 1, .unfiltered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 1, .filtered, .unbounded));

    tree.cap_reached = true;
    try std.testing.expect(capAllowsReuse(&tree, "", 2, .unfiltered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 2, .filtered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 2, .unfiltered, .bounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 2, .filtered, .bounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 3, .unfiltered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "src", 2, .unfiltered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "src", 2, .filtered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 1, .filtered, .unbounded));
    try std.testing.expect(!capAllowsReuse(&tree, "tools", 2, .unfiltered, .unbounded));
}

test "collect applies file_filter to entries from a complete snapshot" {
    const entries = [_]indexer.Entry{
        .{ .path = "aaa.bin", .kind = .file },
        .{ .path = "other/nested/log.jsonl", .kind = .file },
        .{ .path = "sub/log.jsonl", .kind = .file },
        .{ .path = "sub/nested/log.jsonl", .kind = .file },
        .{ .path = "sub/other.txt", .kind = .file },
    };
    const tree: indexer.Tree = .{ .root = "/w", .root_inode = 1, .scan_started_ns = 0, .repository = true, .incomplete = false, .cap_reached = false, .skipped_overlong = 0, .skipped_names = &.{}, .entries = &entries, .folders = &.{}, .sources = &.{} };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pattern = try glob_pattern.Pattern.compile(arena, "log.jsonl");
    defer pattern.deinit(arena);

    const listing = try collect(arena, &tree, "", .{ .file_filter = patternFilter(&pattern) });
    try std.testing.expectEqual(@as(usize, 3), listing.files.len);
    try std.testing.expectEqualStrings("other/nested/log.jsonl", listing.files[0]);
    try std.testing.expectEqualStrings("sub/log.jsonl", listing.files[1]);
    try std.testing.expectEqualStrings("sub/nested/log.jsonl", listing.files[2]);
    try std.testing.expect(!listing.cap_reached);

    var slash_pattern = try glob_pattern.Pattern.compile(arena, "nested/*.jsonl");
    defer slash_pattern.deinit(arena);
    const sub_listing = try collect(arena, &tree, "sub", .{ .file_filter = patternFilter(&slash_pattern) });
    try std.testing.expectEqual(@as(usize, 1), sub_listing.files.len);
    try std.testing.expectEqualStrings("nested/log.jsonl", sub_listing.files[0]);
    try std.testing.expect(!sub_listing.cap_reached);
}

test "tool files list runs file_filter once per file on a fresh scan" {
    const Counter = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn matches(ctx: ?*const anyopaque, rel: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            _ = @constCast(&self.calls).fetchAdd(1, .monotonic);
            return std.mem.endsWith(u8, rel, ".txt");
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "a.bin", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "x" });

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, ".");

    var counter: Counter = .{};
    const listing = try list(std.testing.allocator, arena, root, root, .{
        .file_filter = .{ .context = &counter, .matches = Counter.matches },
    });
    try std.testing.expectEqual(@as(usize, 1), listing.files.len);
    try std.testing.expectEqualStrings("b.txt", listing.files[0]);
    try std.testing.expectEqual(@as(usize, 2), counter.calls.load(.monotonic));
}

test "tool files listFromSnapshot filters complete snapshots and skips capped ones" {
    const io_mod = @import("../shared/io.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "work");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const work = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");

    var work_dir = try std.Io.Dir.openDirAbsolute(io, work, .{});
    defer work_dir.close(io);
    const stat = try work_dir.stat(io);
    const mtime_ns: i64 = @intCast(stat.mtime.nanoseconds);
    const ctime_ns: i64 = @intCast(stat.ctime.nanoseconds);
    const inode: u64 = @intCast(stat.inode);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const roots = [_][]const u8{work};
    const snapshot_path = (try file_index.snapshotPath(arena, &roots)).?;
    try std.testing.expect(std.mem.startsWith(u8, snapshot_path, home));
    try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(snapshot_path).?);

    var pattern = try glob_pattern.Pattern.compile(arena, "*.jsonl");
    defer pattern.deinit(arena);
    const folders = [_]std.meta.Elem(@FieldType(indexer.Tree, "folders")){.{ .rel = "", .inode = inode, .mtime_ns = mtime_ns, .ctime_ns = ctime_ns, .reusable = true }};

    const complete_entries = [_]indexer.Entry{
        .{ .path = "aaa.bin", .kind = .file },
        .{ .path = "zzz.jsonl", .kind = .file },
    };
    const complete_tree: indexer.Tree = .{
        .root = work,
        .root_inode = inode,
        .scan_started_ns = 0,
        .repository = false,
        .incomplete = false,
        .cap_reached = false,
        .skipped_overlong = 0,
        .skipped_names = default_skipped_names,
        .entries = &complete_entries,
        .folders = &folders,
        .sources = &.{},
    };
    try indexer.saveSnapshot(arena, snapshot_path, &.{complete_tree});
    const reused = (try listFromSnapshot(alloc, arena, work, "", .{
        .file_filter = patternFilter(&pattern),
    })) orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), reused.files.len);
    try std.testing.expectEqualStrings("zzz.jsonl", reused.files[0]);

    const capped_entries = [_]indexer.Entry{.{ .path = "aaa.bin", .kind = .file }};
    var capped_tree = complete_tree;
    capped_tree.cap_reached = true;
    capped_tree.entries = &capped_entries;
    try indexer.saveSnapshot(arena, snapshot_path, &.{capped_tree});
    try std.testing.expect((try listFromSnapshot(alloc, arena, work, "", .{ .candidate_cap = 1 })) != null);
    try std.testing.expect((try listFromSnapshot(alloc, arena, work, "", .{
        .candidate_cap = 1,
        .file_filter = patternFilter(&pattern),
    })) == null);
}

test "tool files listFromSnapshot observes cancel raised while reusing a snapshot" {
    const io_mod = @import("../shared/io.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "work");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const work = try io_mod.dirRealpathAlloc(arena, tmp.dir, "work");

    var work_dir = try std.Io.Dir.openDirAbsolute(io, work, .{});
    defer work_dir.close(io);
    const stat = try work_dir.stat(io);
    const mtime_ns: i64 = @intCast(stat.mtime.nanoseconds);
    const ctime_ns: i64 = @intCast(stat.ctime.nanoseconds);
    const inode: u64 = @intCast(stat.inode);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const roots = [_][]const u8{work};
    const snapshot_path = (try file_index.snapshotPath(arena, &roots)).?;
    try std.Io.Dir.cwd().createDirPath(io, std.Io.Dir.path.dirname(snapshot_path).?);
    const entries = [_]indexer.Entry{
        .{ .path = "aaa.bin", .kind = .file },
        .{ .path = "zzz.jsonl", .kind = .file },
    };
    const tree: indexer.Tree = .{
        .root = work,
        .root_inode = inode,
        .scan_started_ns = 0,
        .repository = false,
        .incomplete = false,
        .cap_reached = false,
        .skipped_overlong = 0,
        .skipped_names = default_skipped_names,
        .entries = &entries,
        .folders = &.{.{ .rel = "", .inode = inode, .mtime_ns = mtime_ns, .ctime_ns = ctime_ns, .reusable = true }},
        .sources = &.{},
    };
    try indexer.saveSnapshot(arena, snapshot_path, &.{tree});

    const RaiseOnFile = struct {
        flag: *std.atomic.Value(bool),
        fn matches(ctx: ?*const anyopaque, _: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            self.flag.store(true, .seq_cst);
            return true;
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    const filter: RaiseOnFile = .{ .flag = &cancel };
    const listing_result = list(alloc, arena, work, work, .{
        .cancel = &cancel,
        .file_filter = .{ .context = &filter, .matches = RaiseOnFile.matches },
    });
    if (listing_result) |listing| {
        _ = listing;
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expectEqual(error.Cancelled, err);
    }
}

test "tool files completeness notes visit_limit_reached distinctly" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listing: Listing = .{
        .files = &.{},
        .candidate_cap = default_candidate_cap,
        .incomplete = true,
        .cap_reached = false,
        .visit_limit_reached = true,
        .skipped_overlong = 0,
        .skipped_by_name = .{},
    };
    const expected = try arena.print("... candidate list may be incomplete; visited file limit {d} reached before all files were checked\n", .{indexer.default_max_visited_files});
    try std.testing.expectEqualStrings(expected, try testNotes(arena, listing));
}

test "depth-bounded searches reject capped snapshots and filter reused listings by depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = [_]indexer.Entry{
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/a.zig", .kind = .file },
        .{ .path = "src/deep", .kind = .directory },
        .{ .path = "src/deep/b.zig", .kind = .file },
        .{ .path = "top.zig", .kind = .file },
    };
    const skipped = [_][]const u8{ "build", "src/dist", "src/deep/node_modules" };
    const names = [_][]const u8{ "build", "dist", "node_modules" };
    var tree: indexer.Tree = .{
        .root = "/w",
        .root_inode = 1,
        .scan_started_ns = 0,
        .repository = false,
        .incomplete = false,
        .cap_reached = false,
        .skipped_overlong = 0,
        .skipped_names = &names,
        .skipped = &skipped,
        .entries = &entries,
        .folders = &.{},
        .sources = &.{},
    };

    try std.testing.expect(capAllowsReuse(&tree, "", 3, .unfiltered, .bounded));
    try std.testing.expect(capAllowsReuse(&tree, "src", 3, .unfiltered, .bounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 2, .unfiltered, .bounded));

    tree.cap_reached = true;
    try std.testing.expect(!capAllowsReuse(&tree, "", 3, .unfiltered, .bounded));
    try std.testing.expect(!capAllowsReuse(&tree, "src", 3, .unfiltered, .bounded));
    try std.testing.expect(!capAllowsReuse(&tree, "", 4, .unfiltered, .bounded));

    tree.cap_reached = false;
    const depth0 = try collect(arena, &tree, "", .{ .skipped_names = &names, .max_depth = 0 });
    try std.testing.expectEqual(@as(usize, 0), depth0.files.len);
    try std.testing.expectEqual(@as(usize, 0), depth0.skipped_by_name.count);

    const depth1 = try collect(arena, &tree, "", .{ .skipped_names = &names, .max_depth = 1 });
    try std.testing.expectEqual(@as(usize, 1), depth1.files.len);
    try std.testing.expectEqualStrings("top.zig", depth1.files[0]);
    try std.testing.expectEqual(@as(usize, 1), depth1.skipped_by_name.count);
    try std.testing.expectEqualStrings("build", depth1.skipped_by_name.names[0]);

    const depth2 = try collect(arena, &tree, "", .{ .skipped_names = &names, .max_depth = 2 });
    try std.testing.expectEqual(@as(usize, 2), depth2.files.len);
    try std.testing.expectEqualStrings("src/a.zig", depth2.files[0]);
    try std.testing.expectEqualStrings("top.zig", depth2.files[1]);
    try std.testing.expectEqual(@as(usize, 2), depth2.skipped_by_name.count);

    const sub_depth1 = try collect(arena, &tree, "src", .{ .skipped_names = &names, .max_depth = 1 });
    try std.testing.expectEqual(@as(usize, 1), sub_depth1.files.len);
    try std.testing.expectEqualStrings("a.zig", sub_depth1.files[0]);
    try std.testing.expectEqual(@as(usize, 1), sub_depth1.skipped_by_name.count);
    try std.testing.expectEqualStrings("dist", sub_depth1.skipped_by_name.names[0]);

    const unbounded = try collect(arena, &tree, "", .{ .skipped_names = &names });
    try std.testing.expectEqual(@as(usize, 3), unbounded.files.len);
    try std.testing.expectEqual(@as(usize, 3), unbounded.skipped_by_name.count);

    // Snapshot reuse must fall back to a fresh scan whenever the snapshot is
    // incomplete, has skipped overlong paths (which may lie past `max_depth`),
    // or has a visible skipped entry right on `max_depth` (omits entry kind).
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &names }));
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 0 }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 1 }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 2 }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 3 }));
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 4 }));
    try std.testing.expect(!depthAllowsReuse(&tree, "src", .{ .skipped_names = &names, .max_depth = 1 }));
    try std.testing.expect(depthAllowsReuse(&tree, "src", .{ .skipped_names = &names, .max_depth = 3 }));

    tree.incomplete = true;
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &names }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 4 }));
    tree.incomplete = false;
    tree.skipped_overlong = 1;
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &names }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &names, .max_depth = 4 }));
    tree.skipped_overlong = 0;

    const hidden_skipped = [_][]const u8{ ".next", "src/.next/build" };
    const hidden_names = [_][]const u8{ ".next", "build" };
    tree.skipped = &hidden_skipped;
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &hidden_names, .max_depth = 1 }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &hidden_names, .max_depth = 1, .include_hidden = true }));
    try std.testing.expect(depthAllowsReuse(&tree, "", .{ .skipped_names = &hidden_names, .max_depth = 3 }));
    try std.testing.expect(!depthAllowsReuse(&tree, "", .{ .skipped_names = &hidden_names, .max_depth = 3, .include_hidden = true }));
}

test "tool_files.list with max_depth omits boundary skipped directories and keeps skipped files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    for ([_][]const u8{ "root/node_modules/pkg/index.js", "root/build", "root/top.zig" }) |sub_path| {
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(sub_path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "x" });
    }
    const root = try @import("../shared/io.zig").dirRealpathAlloc(arena, tmp.dir, "root");
    const names = [_][]const u8{ "node_modules", "build" };

    const d1 = try list(std.testing.allocator, arena, root, root, .{ .max_depth = 1, .skipped_names = &names });
    try std.testing.expectEqual(@as(usize, 1), d1.files.len);
    try std.testing.expectEqualStrings("top.zig", d1.files[0]);
    try std.testing.expectEqual(@as(usize, 1), d1.skipped_by_name.count);
    try std.testing.expectEqualStrings("build", d1.skipped_by_name.names[0]);

    const d2 = try list(std.testing.allocator, arena, root, root, .{ .max_depth = 2, .skipped_names = &names });
    try std.testing.expectEqual(@as(usize, 2), d2.skipped_by_name.count);
    try std.testing.expectEqualStrings("build", d2.skipped_by_name.names[0]);
    try std.testing.expectEqualStrings("node_modules", d2.skipped_by_name.names[1]);
}

fn scanPolicy(alloc: Allocator, policy: c_int) !void {
    const probe = @import("../shared/dataless_policy_probe.zig");
    if (!probe.is_macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    for (0..24) |i| {
        var name_buf: [16]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.mem.print(&name_buf, "d{d:0>2}", .{i}));
    }
    const root = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const old = probe.threadPolicy();
    defer _ = probe.setThreadPolicy(old);
    _ = probe.setThreadPolicy(policy);
    probe.Probe.start(policy);
    defer probe.Probe.stop();
    var result = try indexer.scan(alloc, root, .{ .max_workers = 8 }, null);
    defer result.deinit();
    probe.Probe.stop();
    try probe.Probe.verify(true);
}
test "scan helper threads keep the caller's dataless read policy" {
    try scanPolicy(std.testing.allocator, 1);
}
test "a scan from an unguarded caller leaves helper threads at the default" {
    try scanPolicy(std.testing.allocator, 0);
}
