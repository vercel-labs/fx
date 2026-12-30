//! Lists the files and folders under a root. Inside a git repository the list
//! is what git shows: files from the index, untracked files no ignore rule
//! excludes, and git's folder rules (a folder with no tracked files whose
//! contents are all ignored is hidden; an ignored folder with tracked files is
//! shown). Outside a repository, and below a root that is itself ignored,
//! `.gitignore` files and a fixed set of folder names decide. Symlinks are
//! listed and never followed; submodules and nested repositories are listed
//! and never entered. Folders are read by a bounded pool of worker threads,
//! all joined before `scan` returns, and the output is sorted, so it does not
//! depend on scheduling unless the walk stops at the collection limit (see
//! `collect_factor`). A listing cut there is marked incomplete, and which
//! folders it holds can vary between runs.

const builtin = @import("builtin");
const std = @import("std");

const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const git_config = @import("git_config.zig");
const git_index = @import("git_index.zig");
const ignore = @import("ignore.zig");
const layout_mod = @import("layout.zig");
const sources = @import("sources.zig");
const tree_mod = @import("tree.zig");

const Allocator = std.mem.Allocator;

pub const default_skipped_names = [_][]const u8{ ".git", ".zig-cache", "zig-out", "node_modules", ".next", "dist", "build", "coverage", "target" };
/// Maximum files inspected when `file_filter` is set, bounding filtered walks
/// through trees with millions of non-matching files.
pub const default_max_visited_files: usize = 2_000_000;

pub const Entry = tree_mod.Entry;

/// Thread-safe, allocation-free predicate deciding whether a discovered
/// file's root-relative path is kept and counted toward `candidate_cap`.
pub const FileFilter = struct {
    context: ?*const anyopaque = null,
    matches: *const fn (context: ?*const anyopaque, relative_path: []const u8) bool,
};

/// Test-only per-scan clock override for `Options.stop_at_ns` checks so
/// deadline tests advance time deterministically without wall-clock bounds or
/// process-global state. Compiled to a zero-sized `void` outside test builds.
pub const StopClock = if (builtin.is_test) struct {
    context: *anyopaque,
    now_ns: *const fn (context: *anyopaque) i64,

    pub fn now(self: @This()) i64 {
        return self.now_ns(self.context);
    }
} else void;

const OptionalStopClock = if (builtin.is_test) ?StopClock else void;
const default_stop_clock: OptionalStopClock = if (builtin.is_test) null else {};

/// Current real-clock timestamp in nanoseconds (via `tree_mod.nowNs()`) for
/// `Options.stop_at_ns` comparisons, using `clock` when provided in tests.
fn nowForStopCheck(clock: OptionalStopClock) i64 {
    if (comptime builtin.is_test) {
        if (clock) |override| return override.now();
    }
    return tree_mod.nowNs();
}

pub const Options = struct {
    /// At most this many matching files are returned. Folder rows do not count;
    /// the collection limit (`collect_factor`) bounds them.
    candidate_cap: usize = 100_000,
    max_path_bytes: usize = 2048,
    /// Maximum 1-based entry depth relative to `root` (`null` means unbounded).
    /// Direct children of `root` are depth 1, entries in a direct subdirectory
    /// are depth 2, and `0` returns an empty tree without traversing `root`.
    /// Subdirectories at depth `max_depth` are neither entered nor emitted. A
    /// depth-bounded tree is partial and must not be saved with `saveSnapshot`.
    max_depth: ?usize = null,
    /// Folder and file names skipped outside repositories and below an
    /// ignored root. Never applied inside a repository.
    skipped_names: []const []const u8 = &default_skipped_names,
    /// Optional predicate applied before retaining a file or counting it toward
    /// `candidate_cap`. Must be safe to call concurrently from scan workers.
    /// Do not pass a filtered `Tree` to `saveSnapshot`; `Tree` has no
    /// `filtered` flag.
    file_filter: ?FileFilter = null,
    /// Optional predicate applied to each root-level folder name before the
    /// walk enters it. A false result omits the folder and its subtree from
    /// the tree, so callers must be sure no file below it can pass
    /// `file_filter`. The tree is marked `dir_filtered`, and `saveSnapshot`
    /// refuses it.
    dir_filter: ?FileFilter = null,
    /// Maximum files inspected when `file_filter` is set. Once reached, workers
    /// stop reading further entries and mark the tree `incomplete` with
    /// `visit_limit_reached`.
    max_visited_files: usize = default_max_visited_files,
    max_workers: usize = 8,
    /// When `tree_mod.nowNs()` reaches this, the scan stops with
    /// `error.Canceled`, as when its stop flag is raised. The workers check
    /// it themselves, so it holds however busy the caller's threads are.
    stop_at_ns: ?i64 = null,
    /// Optional per-scan test-only clock override for `stop_at_ns` checks.
    /// Zero-sized and ignored outside test builds.
    stop_clock: OptionalStopClock = default_stop_clock,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    tree: tree_mod.Tree,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Error = error{ OutOfMemory, Canceled, RootUnavailable };

const ImmediateOptions = struct {
    /// Stop reading entries past this count and report `incomplete`, keeping
    /// immediate-directory work bounded and deterministic.
    max_entries: usize = 2048,
    max_path_bytes: usize = 2048,
    /// Cap `.git/index` size read on a miss; larger indexes report `incomplete`
    /// so a single miss never loads a huge repository index.
    max_index_bytes: usize = 2 * 1024 * 1024,
    /// Cap total temporary scratch memory per miss; exceeding it reports
    /// `incomplete` rather than growing unboundedly.
    max_scratch_bytes: usize = 4 * 1024 * 1024,
    /// Folder and file names skipped outside repositories and below an
    /// ignored root. Never applied inside a repository.
    skipped_names: []const []const u8 = &default_skipped_names,
};

const ImmediateFiles = struct {
    /// Immediate regular file basenames in the target directory that pass
    /// ignore, skip, and hidden rules, sorted bytewise. Owned by `arena`.
    names: []const []const u8 = &.{},
    /// True when the directory, ignore rules, git config, or git index could
    /// not be read completely, or `max_entries` was exceeded.
    incomplete: bool = false,
    /// True when the directory itself is hidden, skipped, ignored, or a nested
    /// repository boundary.
    directory_excluded: bool = false,
};

/// Workers stop reading folders past this many collected entries, so a huge
/// tree cannot exhaust memory. Below it, the cap keeps a sorted prefix. Past
/// it, which folders were read depends on thread timing, so the result is
/// marked incomplete with the cap reached.
const collect_factor: usize = 4;
/// Helper threads start only once this many folders are waiting.
const parallel_threshold: usize = 16;
/// Inline scratch buffer size for joining a relative path before copying it
/// into `worker.arena`.
const stack_path_bytes: usize = 2048;

const Rules = struct {
    repository: bool,
    fold_case: bool,
    /// Worktree-relative path of the scan root: empty, or `a/b`.
    prefix: []const u8,
    /// Worktree-relative paths of tracked files, of every folder above a
    /// tracked path, and of gitlinks.
    tracked_files: std.StringHashMapUnmanaged(void) = .empty,
    tracked_dirs: std.StringHashMapUnmanaged(void) = .empty,
    gitlinks: std.StringHashMapUnmanaged(void) = .empty,
    /// The index file's bytes, which the three sets above borrow. Owned by
    /// the scan's allocator rather than an arena, since a large index would
    /// otherwise grow every later arena block.
    index_bytes: []const u8 = &.{},
    skipped_names: []const []const u8,
    max_path_bytes: usize,
    /// Files the rules read or looked for, stamped once the walk ends.
    sources: std.ArrayList(SourceRequest) = .empty,

    fn skipped(self: *const Rules, name: []const u8) bool {
        for (self.skipped_names) |skip| if (std.mem.eql(u8, skip, name)) return true;
        return false;
    }
};

const SourceRequest = struct {
    path: []const u8,
    identity_only: bool,
    /// Stamp the file a final symlink points at: the user's own config may be
    /// a link, and an edit to its target must invalidate the listing.
    follow_symlinks: bool = false,
};

const Job = struct {
    /// Relative to the scan root.
    rel: []const u8,
    /// Path the ignore rules see: worktree-relative in a repository,
    /// root-relative otherwise.
    rule_path: []const u8,
    /// Directory depth relative to the scan root (`0` for the root itself).
    depth: usize,
    lists: []const *const ignore.PatternList,
    excluded: bool,
    tracked: bool,
};

const ChildState = enum { boundary, entered };

const Child = struct { rel: []const u8, state: ChildState };

const Listing = struct {
    rel: []const u8,
    tracked: bool,
    excluded: bool,
    /// An untracked folder that turned out to be a nested repository.
    boundary: bool = false,
    has_entries: bool = false,
    /// Holds content that is not ignored but was not listed (over the path
    /// limit, rejected by `file_filter`, or stopped by `max_visited_files`),
    /// which keeps the folder visible.
    unlisted: bool = false,
    stamp: ?tree_mod.FolderStamp = null,
    /// Absolute path of the folder's `.gitignore`, when it has one.
    ignore_file: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    children: []const Child = &.{},
    /// Entries left out by name, as root-relative paths.
    skipped: []const []const u8 = &.{},
};

const Worker = struct {
    arena: std.heap.ArenaAllocator,
    listings: std.ArrayList(Listing) = .empty,
    thread: ?std.Thread = null,
};

const Shared = struct {
    alloc: Allocator,
    root_dir: std.Io.Dir,
    root_abs: []const u8,
    rules: *const Rules,
    stop: ?*const std.atomic.Value(bool),
    stop_at_ns: ?i64 = null,
    stop_clock: OptionalStopClock = default_stop_clock,
    file_filter: ?FileFilter = null,
    dir_filter: ?FileFilter = null,
    max_depth: ?usize = null,
    caller_policy: ?i32 = null,
    collect_limit: usize,
    max_visited_files: usize,
    scan_started_ns: i64,

    lock: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    /// Queued plus running jobs.
    outstanding: usize = 0,
    failure: ?Error = null,

    collected: std.atomic.Value(usize) = .init(0),
    visited: std.atomic.Value(usize) = .init(0),
    incomplete: std.atomic.Value(bool) = .init(false),
    ignore_unavailable: std.atomic.Value(bool) = .init(false),
    limit_reached: std.atomic.Value(bool) = .init(false),
    visit_limit_reached: std.atomic.Value(bool) = .init(false),
    overlong: std.atomic.Value(usize) = .init(0),
    /// `stop_at_ns` passed; sticky, so every later check agrees.
    expired: std.atomic.Value(bool) = .init(false),
    checks: std.atomic.Value(u32) = .init(0),

    fn stopped(self: *const Shared) bool {
        return self.limit_reached.load(.acquire) or self.visit_limit_reached.load(.acquire);
    }

    fn tryVisitFile(self: *Shared) bool {
        if (self.visit_limit_reached.load(.acquire)) return false;
        if (self.visited.fetchAdd(1, .monotonic) >= self.max_visited_files) {
            if (!self.visit_limit_reached.swap(true, .acq_rel)) {
                debug_trace.logf("indexer", "scan visit limit reached limit={d}", .{self.max_visited_files});
            }
            return false;
        }
        return true;
    }

    fn canceled(self: *Shared) bool {
        if (self.stop) |flag| if (flag.load(.acquire)) return true;
        const at = self.stop_at_ns orelse return false;
        if (self.expired.load(.acquire)) return true;
        // A clock read on every entry would cost more than the entry.
        if (self.checks.fetchAdd(1, .monotonic) % 64 != 0) return false;
        if (nowForStopCheck(self.stop_clock) < at) return false;
        self.expired.store(true, .release);
        return true;
    }

    /// `canceled`, reading the clock every time: for checks made once per
    /// phase or per folder rather than per entry.
    fn canceledNow(self: *Shared) bool {
        if (self.stop) |flag| if (flag.load(.acquire)) return true;
        const at = self.stop_at_ns orelse return false;
        if (self.expired.load(.acquire)) return true;
        if (nowForStopCheck(self.stop_clock) < at) return false;
        self.expired.store(true, .release);
        return true;
    }

    fn fail(self: *Shared, err: Error) void {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.failure == null) self.failure = err;
        self.wake.broadcast(io);
    }

    /// Takes the next job, or null when the walk is finished or failed.
    fn take(self: *Shared) ?Job {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        while (true) {
            if (self.failure != null) return null;
            if (self.queue.pop()) |job| return job;
            if (self.outstanding == 0) return null;
            self.wake.waitUncancelable(io, &self.lock);
        }
    }

    fn finish(self: *Shared, children: []const Job) Allocator.Error!void {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        try self.queue.appendSlice(self.alloc, children);
        self.outstanding = self.outstanding + children.len - 1;
        self.wake.broadcast(io);
    }

    fn queued(self: *Shared) usize {
        const io = io_mod.getIo();
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.queue.items.len;
    }
};

/// Lists `root` (absolute). `alloc` must be safe to use from several threads;
/// the result owns its memory.
pub fn scan(alloc: Allocator, root: []const u8, options: Options, stop: ?*const std.atomic.Value(bool)) Error!Result {
    // Taken before anything is read: a stamp is reusable only if its times
    // are older than this by the granularity margin.
    const scan_started_ns = tree_mod.nowNs();
    var result_arena = std.heap.ArenaAllocator.init(alloc);
    errdefer result_arena.deinit();
    const arena = result_arena.allocator();
    // The rules, the listings and their bookkeeping matter only while
    // scanning; the tree keeps just what it returns.
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    if (!std.Io.Dir.path.isAbsolute(root)) return error.RootUnavailable;
    const io = io_mod.getIo();
    var root_dir = std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true }) catch return error.RootUnavailable;
    defer root_dir.close(io);
    const root_stat = root_dir.stat(io) catch return error.RootUnavailable;

    if (options.max_depth == 0) {
        if (stop) |flag| if (flag.load(.acquire)) return error.Canceled;
        if (options.stop_at_ns) |at| if (nowForStopCheck(options.stop_clock) >= at) return error.Canceled;
        const skipped_names = try dupeStrings(arena, options.skipped_names);
        const root_copy = try arena.dupe(u8, root);
        return .{
            .arena = result_arena,
            .tree = .{
                .root = root_copy,
                .root_inode = @intCast(root_stat.inode),
                .scan_started_ns = scan_started_ns,
                .repository = false,
                .incomplete = false,
                .cap_reached = false,
                .dir_filtered = options.dir_filter != null,
                .skipped_overlong = 0,
                .skipped_names = skipped_names,
                .skipped = &.{},
                .entries = &.{},
                .folders = &.{},
                .sources = &.{},
            },
        };
    }

    var rules: Rules = .{
        .repository = false,
        .fold_case = false,
        .prefix = "",
        .skipped_names = options.skipped_names,
        .max_path_bytes = options.max_path_bytes,
    };
    defer alloc.free(rules.index_bytes);
    var rules_other_incomplete = false;
    var rules_ignore_unavailable = false;
    var root_lists: []const *const ignore.PatternList = &.{};
    if (try repositoryRules(scratch, alloc, root, &rules, &rules_other_incomplete, &rules_ignore_unavailable)) |lists| root_lists = lists;

    var shared: Shared = .{
        .alloc = alloc,
        .root_dir = root_dir,
        .root_abs = root,
        .rules = &rules,
        .stop = stop,
        .stop_at_ns = options.stop_at_ns,
        .stop_clock = options.stop_clock,
        .file_filter = options.file_filter,
        .dir_filter = options.dir_filter,
        .max_depth = options.max_depth,
        .caller_policy = io_mod.dataless_policy.threadValue(),
        .collect_limit = std.math.mul(usize, options.candidate_cap, collect_factor) catch std.math.maxInt(usize),
        .max_visited_files = options.max_visited_files,
        .scan_started_ns = scan_started_ns,
    };
    defer shared.queue.deinit(alloc);
    try shared.queue.append(alloc, .{
        .rel = "",
        .rule_path = rules.prefix,
        .depth = 0,
        .lists = root_lists,
        .excluded = false,
        .tracked = true,
    });
    shared.outstanding = 1;

    const worker_count = @max(1, @min(options.max_workers, std.Thread.getCpuCount() catch 1));
    const workers = try alloc.alloc(Worker, worker_count);
    defer alloc.free(workers);
    for (workers) |*worker| worker.* = .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    defer for (workers) |*worker| {
        worker.listings.deinit(alloc);
        worker.arena.deinit();
    };

    runMain(&shared, workers);
    if (shared.failure) |err| return err;
    if (shared.canceledNow()) return error.Canceled;

    var listing_count: usize = 0;
    for (workers) |*worker| listing_count += worker.listings.items.len;
    const listings = try scratch.alloc(*const Listing, listing_count);
    var cursor: usize = 0;
    for (workers) |*worker| {
        for (worker.listings.items) |*listing| {
            listings[cursor] = listing;
            cursor += 1;
        }
    }

    var entries: std.ArrayList(Entry) = .empty;
    try assemble(arena, scratch, &shared, listings, rules.repository, &entries);
    // Assembling and sorting a large tree can take longer than the walk, so
    // a stop that comes due meanwhile still ends the scan.
    if (shared.canceledNow()) return error.Canceled;
    std.mem.sortUnstable(Entry, entries.items, {}, entryLessThan);
    if (shared.canceledNow()) return error.Canceled;
    var cap_reached = false;
    if (capCut(entries.items, options.candidate_cap)) |len| {
        entries.shrinkRetainingCapacity(len);
        cap_reached = true;
    }
    if (shared.limit_reached.load(.acquire)) cap_reached = true;
    const visit_limit_reached = shared.visit_limit_reached.load(.acquire);
    const ignore_unavailable = rules_ignore_unavailable or shared.ignore_unavailable.load(.acquire);
    const other_incomplete = rules_other_incomplete or shared.limit_reached.load(.acquire) or shared.incomplete.load(.acquire) or visit_limit_reached;
    const incomplete = ignore_unavailable or other_incomplete;

    var folders: std.ArrayList(tree_mod.FolderStamp) = .empty;
    try folders.ensureTotalCapacityPrecise(arena, listings.len);
    for (listings) |listing| {
        const stamp = listing.stamp orelse continue;
        folders.appendAssumeCapacity(.{ .rel = try arena.dupe(u8, stamp.rel), .inode = stamp.inode, .mtime_ns = stamp.mtime_ns, .ctime_ns = stamp.ctime_ns, .reusable = stamp.reusable, .boundary = listing.boundary, .excluded = listing.excluded });
        if (listing.ignore_file) |path| try rules.sources.append(scratch, .{ .path = path, .identity_only = false });
    }
    const stamps = try arena.alloc(tree_mod.SourceStamp, rules.sources.items.len);
    for (rules.sources.items, stamps) |request, *stamp| stamp.* = tree_mod.sourceStamp(try arena.dupe(u8, request.path), request.identity_only, request.follow_symlinks, scan_started_ns);
    const skipped_names = try dupeStrings(arena, options.skipped_names);
    // Each worker kept the skips of the folders it read; sorting makes the
    // list independent of which worker read which folder.
    var skipped_count: usize = 0;
    for (listings) |listing| skipped_count += listing.skipped.len;
    const skipped = try arena.alloc([]const u8, skipped_count);
    var skipped_at: usize = 0;
    for (listings) |listing| {
        for (listing.skipped) |path| {
            skipped[skipped_at] = try arena.dupe(u8, path);
            skipped_at += 1;
        }
    }
    std.mem.sortUnstable([]const u8, skipped, {}, pathLessThan);

    // Every allocation comes before `result_arena` is copied into the result:
    // a block the arena adds after the copy would be missing from it and leak.
    const root_copy = try arena.dupe(u8, root);
    return .{
        .arena = result_arena,
        .tree = .{
            .root = root_copy,
            .root_inode = @intCast(root_stat.inode),
            .scan_started_ns = scan_started_ns,
            .repository = rules.repository,
            .incomplete = incomplete,
            .ignore_unavailable = ignore_unavailable,
            .other_incomplete = other_incomplete,
            .cap_reached = cap_reached,
            .visit_limit_reached = visit_limit_reached,
            .dir_filtered = options.dir_filter != null,
            .skipped_overlong = shared.overlong.load(.acquire),
            .skipped_names = skipped_names,
            .skipped = skipped,
            .entries = entries.items,
            .folders = folders.items,
            .sources = stamps,
        },
    };
}

/// Fills in repository rules when `root` is inside a repository and is not
/// itself ignored, and returns the ignore lists that apply above the root.
/// The index's bytes come from `index_alloc` and are left in `rules`.
fn repositoryRules(arena: Allocator, index_alloc: Allocator, root: []const u8, rules: *Rules, other_incomplete: *bool, ignore_unavailable: *bool) Allocator.Error!?[]const *const ignore.PatternList {
    return repositoryRulesWithLimit(arena, index_alloc, root, rules, other_incomplete, ignore_unavailable, git_index.max_index_bytes, false);
}

fn repositoryRulesWithLimit(
    arena: Allocator,
    index_alloc: Allocator,
    root: []const u8,
    rules: *Rules,
    other_incomplete: *bool,
    ignore_unavailable: *bool,
    max_index_bytes: usize,
    fail_closed_invalid_git: bool,
) Allocator.Error!?[]const *const ignore.PatternList {
    const maybe_found = layout_mod.discover(arena, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGitFile => blk: {
            debug_trace.logf("indexer", "scan uses plain rules reason=invalid_git_file root={s}", .{root});
            if (fail_closed_invalid_git) other_incomplete.* = true;
            break :blk null;
        },
    };
    // A `.git` appearing above the root changes which rules apply. Inside a
    // repository only the folders up to its worktree root matter.
    const top = if (maybe_found) |found| found.worktree_root else "/";
    var ancestor = root;
    while (true) {
        try rules.sources.append(arena, .{ .path = try std.Io.Dir.path.join(arena, &.{ ancestor, ".git" }), .identity_only = true });
        if (std.mem.eql(u8, ancestor, top)) break;
        ancestor = std.Io.Dir.path.dirname(ancestor) orelse break;
    }
    const found = maybe_found orelse return null;
    const context = try git_config.Context.fromEnvironment(arena, found);
    const loaded = try git_config.loadAll(arena, &context);
    const settings = try git_config.ignoreSettings(arena, loaded, &context);
    if (loaded.unavailable.len > 0 or settings.invalid.len > 0) ignore_unavailable.* = true;
    const wide = try sources.loadRepositoryWide(arena, found, settings);
    if (wide.unavailable.len > 0) ignore_unavailable.* = true;
    for (loaded.paths) |read| try rules.sources.append(arena, .{ .path = read.path, .identity_only = false, .follow_symlinks = read.follow_symlinks });
    if (settings.excludes_file) |path| try rules.sources.append(arena, .{ .path = path, .identity_only = false, .follow_symlinks = settings.excludes_file_follows_symlinks });
    try rules.sources.append(arena, .{ .path = try sources.infoExcludePath(arena, found.common_dir), .identity_only = false });
    for ([_][]const u8{ "index", "HEAD", "commondir" }) |name| try rules.sources.append(arena, .{ .path = try std.Io.Dir.path.join(arena, &.{ found.git_dir, name }), .identity_only = false });

    var lists: std.ArrayList(*const ignore.PatternList) = .empty;
    try lists.appendSlice(arena, wide.lists);
    // `.gitignore` files above the root, from the worktree root down. The
    // root's own file is read by its job.
    if (found.prefix.len > 0) {
        var ancestors: std.ArrayList([]const u8) = .empty;
        try ancestors.append(arena, "");
        var start: usize = 0;
        while (std.mem.findScalarPos(u8, found.prefix, start, '/')) |slash| : (start = slash + 1) {
            try ancestors.append(arena, found.prefix[0..slash]);
        }
        for (ancestors.items) |rule_dir| {
            const absolute = if (rule_dir.len == 0) found.worktree_root else try std.Io.Dir.path.join(arena, &.{ found.worktree_root, rule_dir });
            var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), absolute, .{}) catch {
                ignore_unavailable.* = true;
                continue;
            };
            defer dir.close(io_mod.getIo());
            try rules.sources.append(arena, .{ .path = try std.Io.Dir.path.join(arena, &.{ absolute, ".gitignore" }), .identity_only = false });
            switch (try sources.loadDirectory(arena, dir, rule_dir)) {
                .list => |list| try lists.append(arena, list),
                .absent => {},
                .unavailable => ignore_unavailable.* = true,
            }
        }
        // Below an ignored root, plain rules apply.
        if (ignore.isPathExcluded(lists.items, found.prefix, true, settings.ignore_case)) {
            debug_trace.logf("indexer", "scan uses plain rules reason=ignored_root root={s}", .{root});
            return null;
        }
    }

    rules.repository = true;
    rules.fold_case = settings.ignore_case;
    rules.prefix = found.prefix;
    const index_path = try std.Io.Dir.path.join(arena, &.{ found.git_dir, "index" });
    const hash: git_index.HashFormat = if (settings.object_format == .sha256) .sha256 else .sha1;
    switch (try git_index.readBounded(arena, index_alloc, index_path, hash, max_index_bytes)) {
        .missing => {},
        .unavailable => |reason| {
            debug_trace.logf("indexer", "scan index unavailable reason={s} root={s}", .{ reason, root });
            other_incomplete.* = true;
        },
        .index => |index| {
            rules.index_bytes = index.data;
            for (index.entries) |entry| {
                if (entry.gitlink) {
                    try rules.gitlinks.put(arena, entry.path, {});
                } else {
                    try rules.tracked_files.put(arena, entry.path, {});
                }
                var slash = std.mem.findScalarLast(u8, entry.path, '/');
                while (slash) |end| {
                    const parent = entry.path[0..end];
                    const slot = try rules.tracked_dirs.getOrPut(arena, parent);
                    if (slot.found_existing) break;
                    slash = std.mem.findScalarLast(u8, parent, '/');
                }
            }
        },
    }
    return lists.items;
}

fn runMain(shared: *Shared, workers: []Worker) void {
    var started = false;
    while (shared.take()) |job| {
        process(shared, &workers[0], job);
        if (!started and workers.len > 1 and shared.queued() >= parallel_threshold) {
            started = true;
            for (workers[1..]) |*worker| {
                worker.thread = std.Thread.spawn(.{}, runHelper, .{ shared, worker }) catch |err| blk: {
                    debug_trace.logf("indexer", "scan worker not started err={t}", .{err});
                    break :blk null;
                };
            }
        }
    }
    for (workers[1..]) |*worker| if (worker.thread) |thread| thread.join();
}

fn runHelper(shared: *Shared, worker: *Worker) void {
    const policy = io_mod.dataless_policy.adopt(shared.caller_policy);
    defer policy.restore();
    while (shared.take()) |job| process(shared, worker, job);
}

/// Returns the entry's kind, falling back to a non-following `statFile` when
/// the directory iterator leaves it `.unknown`. Returns `null` if the entry
/// vanished or cannot be statted so the caller skips it, matching existing
/// directory-walk behavior without aborting the scan.
fn resolveEntryKind(dir: std.Io.Dir, io: std.Io, name: []const u8, kind: std.Io.File.Kind) ?std.Io.File.Kind {
    if (kind != .unknown) return kind;
    return (dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null).kind;
}

fn process(shared: *Shared, worker: *Worker, job: Job) void {
    var children: std.ArrayList(Job) = .empty;
    listDirectory(shared, worker, job, &children) catch |err| switch (err) {
        error.OutOfMemory => return shared.fail(error.OutOfMemory),
        error.Canceled => return shared.fail(error.Canceled),
    };
    shared.finish(children.items) catch shared.fail(error.OutOfMemory);
}

fn listDirectory(shared: *Shared, worker: *Worker, job: Job, children: *std.ArrayList(Job)) (Allocator.Error || error{Canceled})!void {
    const arena = worker.arena.allocator();
    const io = io_mod.getIo();
    const rules = shared.rules;
    var listing: Listing = .{ .rel = job.rel, .tracked = job.tracked, .excluded = job.excluded };
    defer worker.listings.append(shared.alloc, listing) catch shared.fail(error.OutOfMemory);
    if (shared.canceled()) return error.Canceled;
    if (shared.stopped()) return;

    var dir = shared.root_dir.openDir(io, if (job.rel.len == 0) "." else job.rel, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        debug_trace.logf("indexer", "scan folder unreadable err={t} bytes={d}", .{ err, job.rel.len });
        shared.incomplete.store(true, .release);
        return;
    };
    defer dir.close(io);
    if (dir.stat(io)) |stat| {
        listing.stamp = tree_mod.folderStamp(job.rel, stat, shared.scan_started_ns);
    } else |_| shared.incomplete.store(true, .release);

    var lists = job.lists;
    // Below an excluded folder everything is excluded, as in git, which stops
    // reading `.gitignore` files there.
    if (!job.excluded) {
        const loaded = try sources.loadDirectory(arena, dir, job.rule_path);
        if (loaded != .absent) listing.ignore_file = try std.Io.Dir.path.join(arena, &.{ shared.root_abs, job.rel, ".gitignore" });
        switch (loaded) {
            .list => |list| {
                const extended = try arena.alloc(*const ignore.PatternList, lists.len + 1);
                @memcpy(extended[0..lists.len], lists);
                extended[lists.len] = list;
                lists = extended;
            },
            .absent => {},
            .unavailable => |reason| {
                debug_trace.logf("indexer", "scan ignore file unavailable reason={s} bytes={d}", .{ reason, job.rel.len });
                shared.ignore_unavailable.store(true, .release);
            },
        }
    }

    // At and below the repository root the rule path is the same string.
    const shares_rule_path = !rules.repository or std.mem.eql(u8, job.rule_path, job.rel);
    const can_descend = if (shared.max_depth) |limit| limit > 0 and job.depth < limit - 1 else true;
    var files: std.ArrayList([]const u8) = .empty;
    var child_entries: std.ArrayList(Child) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var saw_dot_git = false;
    var stopped_early = false;
    var rel_scratch: PathScratch = undefined;
    rel_scratch.heap = .empty;
    defer rel_scratch.deinit(shared.alloc);
    var rule_scratch: PathScratch = undefined;
    rule_scratch.heap = .empty;
    defer rule_scratch.deinit(shared.alloc);
    var iterator = dir.iterate();
    while (true) {
        if (shared.canceled()) return error.Canceled;
        const entry = iterator.next(io) catch |err| {
            debug_trace.logf("indexer", "scan folder read stopped err={t} bytes={d}", .{ err, job.rel.len });
            shared.incomplete.store(true, .release);
            stopped_early = true;
            break;
        } orelse break;
        if (std.mem.eql(u8, entry.name, ".git")) {
            saw_dot_git = true;
            continue;
        }
        listing.has_entries = true;
        var kind = entry.kind;
        if (!can_descend) {
            kind = resolveEntryKind(dir, io, entry.name, kind) orelse continue;
            // Skip directories at the depth boundary before allocating,
            // recording `skipped_names` (none of their descendants could be
            // listed at `max_depth`), or counting toward `collect_limit`.
            if (kind == .directory) continue;
        }
        // A path over the limit is not listed, but it still exists and is not
        // ignored, so its folder stays visible.
        const overlong = joinedPathLen(job.rel, entry.name) > rules.max_path_bytes;
        if (!rules.repository and rules.skipped(entry.name)) {
            // Kept so a listing can name what it left out
            // (`tests/tla/indexer/SkipNote.tla` NoteHonest). A path over the
            // limit can't be named, so it counts as overlong instead.
            if (overlong) {
                _ = shared.overlong.fetchAdd(1, .acq_rel);
            } else {
                try skipped.append(arena, try joinPath(arena, job.rel, entry.name));
            }
            continue;
        }

        kind = resolveEntryKind(dir, io, entry.name, kind) orelse continue;
        if (kind != .file and kind != .sym_link and kind != .directory) continue;

        const rel = try rel_scratch.join(shared.alloc, job.rel, entry.name);
        const rule_path = if (shares_rule_path) rel else try rule_scratch.join(shared.alloc, job.rule_path, entry.name);
        switch (kind) {
            .file, .sym_link => {
                const tracked = rules.repository and rules.tracked_files.contains(rule_path);
                if (!tracked and (job.excluded or excludedPath(lists, rule_path, false, rules.fold_case))) continue;
                if (overlong) {
                    _ = shared.overlong.fetchAdd(1, .acq_rel);
                    listing.unlisted = true;
                    continue;
                }
                if (shared.file_filter) |filter| {
                    if (!shared.tryVisitFile()) {
                        listing.unlisted = true;
                        stopped_early = true;
                        break;
                    }
                    if (!filter.matches(filter.context, rel)) {
                        listing.unlisted = true;
                        continue;
                    }
                }
                try files.append(arena, try arena.dupe(u8, rel));
            },
            .directory => {
                const gitlink = rules.repository and rules.gitlinks.contains(rule_path);
                const tracked = rules.repository and rules.tracked_dirs.contains(rule_path);
                const excluded = !gitlink and (job.excluded or excludedPath(lists, rule_path, true, rules.fold_case));
                if (excluded and !tracked) continue;
                if (overlong) {
                    _ = shared.overlong.fetchAdd(1, .acq_rel);
                    listing.unlisted = true;
                    continue;
                }
                if (job.depth == 0) {
                    if (shared.dir_filter) |filter| {
                        if (!filter.matches(filter.context, entry.name)) continue;
                    }
                }
                const owned_rel = try arena.dupe(u8, rel);
                if (gitlink) {
                    try child_entries.append(arena, .{ .rel = owned_rel, .state = .boundary });
                    continue;
                }
                const owned_rule_path = if (shares_rule_path) owned_rel else try arena.dupe(u8, rule_path);
                try children.append(arena, .{ .rel = owned_rel, .rule_path = owned_rule_path, .depth = job.depth + 1, .lists = lists, .excluded = excluded, .tracked = tracked });
                try child_entries.append(arena, .{ .rel = owned_rel, .state = .entered });
            },
            // FIFOs, sockets and devices are filtered out above.
            else => {},
        }
    }

    // An untracked folder with its own repository is a boundary, as in git.
    // When iteration stopped early before reaching `.git`, check it directly.
    if (rules.repository and (saw_dot_git or stopped_early) and !job.tracked and job.rel.len > 0) {
        const absolute = try std.Io.Dir.path.join(arena, &.{ shared.root_abs, job.rel });
        if (try layout_mod.hasOwnRepository(arena, absolute)) {
            listing.boundary = true;
            children.clearRetainingCapacity();
            return;
        }
    }
    listing.files = files.items;
    listing.children = child_entries.items;
    listing.skipped = skipped.items;
    const total = shared.collected.fetchAdd(files.items.len + child_entries.items.len, .acq_rel) + files.items.len + child_entries.items.len;
    if (total > shared.collect_limit) {
        if (!shared.limit_reached.swap(true, .acq_rel)) {
            debug_trace.logf("indexer", "scan collection limit reached limit={d} dropped_folders={d}", .{ shared.collect_limit, children.items.len });
        }
        children.clearRetainingCapacity();
    } else if (shared.visit_limit_reached.load(.acquire)) {
        children.clearRetainingCapacity();
    }
}

fn excludedPath(lists: []const *const ignore.PatternList, path: []const u8, is_dir: bool, fold_case: bool) bool {
    return ignore.decide(lists, path, is_dir, fold_case) == .excluded;
}

fn joinedPathLen(parent: []const u8, name: []const u8) usize {
    return if (parent.len == 0) name.len else parent.len + 1 + name.len;
}

/// Reusable per-directory scratch buffer for formatting a joined path without
/// allocating into `worker.arena` before an entry is retained.
const PathScratch = struct {
    stack: [stack_path_bytes]u8 = undefined,
    heap: std.ArrayList(u8) = .empty,

    fn deinit(self: *PathScratch, alloc: Allocator) void {
        self.heap.deinit(alloc);
    }

    fn join(self: *PathScratch, alloc: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]const u8 {
        if (parent.len == 0) return name;
        const needed = parent.len + 1 + name.len;
        const buf = if (needed <= self.stack.len)
            self.stack[0..needed]
        else blk: {
            try self.heap.ensureTotalCapacity(alloc, needed);
            break :blk self.heap.allocatedSlice()[0..needed];
        };
        @memcpy(buf[0..parent.len], parent);
        buf[parent.len] = '/';
        @memcpy(buf[parent.len + 1 ..], name);
        return buf;
    }
};

fn joinPath(arena: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (parent.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ parent, "/", name });
}

fn dupeStrings(arena: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const copies = try arena.alloc([]const u8, items.len);
    for (items, copies) |item, *copy| copy.* = try arena.dupe(u8, item);
    return copies;
}

fn validRelativeDirectory(parent_rel: []const u8) bool {
    if (parent_rel.len == 0) return true;
    if (parent_rel[0] == '/' or parent_rel[parent_rel.len - 1] == '/') return false;
    if (std.mem.findScalar(u8, parent_rel, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, parent_rel, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn hasHiddenDirectoryPart(parent_rel: []const u8) bool {
    if (parent_rel.len == 0) return false;
    var parts = std.mem.splitScalar(u8, parent_rel, '/');
    while (parts.next()) |part| {
        if (part.len > 0 and part[0] == '.') return true;
    }
    return false;
}

/// Bounds temporary scratch allocations for one immediate-directory lookup so
/// oversized repository metadata falls back safely instead of exhausting memory.
const ScratchBudget = struct {
    child: Allocator,
    limit_bytes: usize,
    used_bytes: usize = 0,
    exceeded: bool = false,

    fn allocator(self: *ScratchBudget) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ScratchBudget = @ptrCast(@alignCast(ctx));
        if (len > self.limit_bytes - self.used_bytes) {
            self.exceeded = true;
            return null;
        }
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used_bytes += len;
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ScratchBudget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and new_len - memory.len > self.limit_bytes - self.used_bytes) {
            self.exceeded = true;
            return false;
        }
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) {
            self.used_bytes += new_len - memory.len;
        } else {
            self.used_bytes -|= memory.len - new_len;
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ScratchBudget = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and new_len - memory.len > self.limit_bytes - self.used_bytes) {
            self.exceeded = true;
            return null;
        }
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            self.used_bytes += new_len - memory.len;
        } else {
            self.used_bytes -|= memory.len - new_len;
        }
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ScratchBudget = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.used_bytes -|= memory.len;
    }
};

const NestedGitCheck = enum { absent, boundary, unavailable };

/// Checks whether `dir` (at absolute path `absolute`) contains a nested `.git`
/// repository boundary, failing closed on unexpected stat errors, symlinks, or
/// malformed `.git` files.
fn checkNestedGitBoundary(scratch: Allocator, dir: std.Io.Dir, absolute: []const u8) Allocator.Error!NestedGitCheck {
    const io = io_mod.getIo();
    const stat = dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .absent,
        else => return .unavailable,
    };
    if (stat.kind == .sym_link) return .unavailable;
    return switch (try layout_mod.nestedRepository(scratch, absolute)) {
        .repository => .boundary,
        .invalid => .unavailable,
        .none => .absent,
    };
}

/// Lists immediate regular files in `parent_rel` under `workspace_root` using
/// the indexer's ignore and skip rules without recursing or following symlinks.
/// Scratch memory comes from `scratch_alloc` under `options.max_scratch_bytes`
/// and is freed before return; only returned names belong to `arena`. Fails
/// closed with `incomplete = true` on unreadable or oversized metadata,
/// unknown `.git` stat failures, or when `options.max_entries` is exceeded.
pub fn listImmediateFiles(
    arena: Allocator,
    scratch_alloc: Allocator,
    workspace_root: []const u8,
    parent_rel: []const u8,
    options: ImmediateOptions,
) Allocator.Error!ImmediateFiles {
    if (!std.Io.Dir.path.isAbsolute(workspace_root) or !validRelativeDirectory(parent_rel)) {
        return .{ .incomplete = true };
    }
    if (hasHiddenDirectoryPart(parent_rel)) {
        return .{ .directory_excluded = true };
    }

    var budget: ScratchBudget = .{ .child = scratch_alloc, .limit_bytes = options.max_scratch_bytes };
    return listImmediateFilesBudgeted(arena, budget.allocator(), workspace_root, parent_rel, options) catch |err| switch (err) {
        error.OutOfMemory => if (budget.exceeded) .{ .incomplete = true } else return error.OutOfMemory,
    };
}

fn listImmediateFilesBudgeted(
    arena: Allocator,
    scratch_alloc: Allocator,
    workspace_root: []const u8,
    parent_rel: []const u8,
    options: ImmediateOptions,
) Allocator.Error!ImmediateFiles {
    var scratch_arena = std.heap.ArenaAllocator.init(scratch_alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var rules: Rules = .{
        .repository = false,
        .fold_case = false,
        .prefix = "",
        .skipped_names = options.skipped_names,
        .max_path_bytes = options.max_path_bytes,
    };
    defer scratch_alloc.free(rules.index_bytes);

    var other_incomplete = false;
    var ignore_unavailable = false;
    var lists: std.ArrayList(*const ignore.PatternList) = .empty;
    if (try repositoryRulesWithLimit(scratch, scratch_alloc, workspace_root, &rules, &other_incomplete, &ignore_unavailable, options.max_index_bytes, true)) |root_lists| {
        try lists.appendSlice(scratch, root_lists);
    }
    if (other_incomplete or ignore_unavailable) return .{ .incomplete = true };

    const io = io_mod.getIo();
    var current_dir = std.Io.Dir.openDirAbsolute(io, workspace_root, .{ .iterate = parent_rel.len == 0 }) catch {
        return .{ .incomplete = true };
    };
    defer current_dir.close(io);

    switch (try sources.loadDirectory(scratch, current_dir, rules.prefix)) {
        .list => |list| try lists.append(scratch, list),
        .absent => {},
        .unavailable => return .{ .incomplete = true },
    }

    var cur_rel: []const u8 = "";
    var cur_rule_path: []const u8 = rules.prefix;
    var parent_excluded = false;

    if (parent_rel.len > 0) {
        var parts = std.mem.splitScalar(u8, parent_rel, '/');
        while (parts.next()) |component| {
            const is_last = parts.rest().len == 0;
            if (!rules.repository and rules.skipped(component)) {
                return .{ .directory_excluded = true };
            }
            cur_rel = try joinPath(scratch, cur_rel, component);
            cur_rule_path = try joinPath(scratch, cur_rule_path, component);

            const dir_tracked = rules.repository and rules.tracked_dirs.contains(cur_rule_path);
            if (rules.repository) {
                if (rules.gitlinks.contains(cur_rule_path)) return .{ .directory_excluded = true };
                const dir_excluded = parent_excluded or excludedPath(lists.items, cur_rule_path, true, rules.fold_case);
                if (dir_excluded and !dir_tracked) return .{ .directory_excluded = true };
                parent_excluded = dir_excluded;
            } else if (excludedPath(lists.items, cur_rule_path, true, false)) {
                return .{ .directory_excluded = true };
            }

            const next_dir = current_dir.openDir(io, component, .{ .iterate = is_last, .follow_symlinks = false }) catch {
                return .{ .incomplete = true };
            };
            current_dir.close(io);
            current_dir = next_dir;

            if (!dir_tracked) {
                const absolute = try std.Io.Dir.path.join(scratch, &.{ workspace_root, cur_rel });
                switch (try checkNestedGitBoundary(scratch, current_dir, absolute)) {
                    .absent => {},
                    .boundary => return .{ .directory_excluded = true },
                    .unavailable => return .{ .incomplete = true },
                }
            }

            if (!parent_excluded) {
                switch (try sources.loadDirectory(scratch, current_dir, cur_rule_path)) {
                    .list => |list| try lists.append(scratch, list),
                    .absent => {},
                    .unavailable => return .{ .incomplete = true },
                }
            }
        }
    }

    var entries_seen: usize = 0;
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = current_dir.iterate();
    while (true) {
        const entry = (iterator.next(io) catch return .{ .incomplete = true }) orelse break;
        entries_seen += 1;
        if (entries_seen > options.max_entries) return .{ .incomplete = true };
        if (std.mem.eql(u8, entry.name, ".git")) continue;
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (!rules.repository and rules.skipped(entry.name)) continue;

        var kind = entry.kind;
        if (kind == .unknown) {
            kind = (current_dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue).kind;
        }
        if (kind != .file) continue;

        const rel_len = if (parent_rel.len == 0) entry.name.len else parent_rel.len + 1 + entry.name.len;
        if (rel_len > options.max_path_bytes) continue;

        const file_rule_path = try joinPath(scratch, cur_rule_path, entry.name);
        const tracked = rules.repository and rules.tracked_files.contains(file_rule_path);
        if (!tracked) {
            if (parent_excluded) continue;
            if (excludedPath(lists.items, file_rule_path, false, rules.fold_case)) continue;
        }
        try names.append(scratch, try scratch.dupe(u8, entry.name));
    }

    std.mem.sortUnstable([]const u8, names.items, {}, pathLessThan);
    const owned = try arena.alloc([]const u8, names.items.len);
    for (names.items, owned) |name, *slot| {
        slot.* = try arena.dupe(u8, name);
    }
    return .{ .names = owned };
}

/// Applies git's folder rules bottom-up and gathers the visible entries.
/// `out` and its paths use `arena`; the bookkeeping uses `scratch`.
fn assemble(arena: Allocator, scratch: Allocator, shared: *Shared, listings: []const *const Listing, repository: bool, out: *std.ArrayList(Entry)) (Allocator.Error || error{Canceled})!void {
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    try by_path.ensureTotalCapacity(scratch, @intCast(listings.len));
    for (listings, 0..) |listing, index| by_path.putAssumeCapacity(listing.rel, index);

    // Deeper folders first, so each folder sees its children's visibility.
    const order = try scratch.alloc(usize, listings.len);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sortUnstable(usize, order, listings, struct {
        fn deeper(items: []const *const Listing, a: usize, b: usize) bool {
            return std.mem.count(u8, items[a].rel, "/") > std.mem.count(u8, items[b].rel, "/");
        }
    }.deeper);
    const visible = try scratch.alloc(bool, listings.len);
    for (order) |index| {
        const listing = listings[index];
        visible[index] = if (!repository or listing.tracked or listing.boundary or !listing.has_entries) true else blk: {
            if (listing.excluded) break :blk false;
            if (listing.files.len > 0 or listing.unlisted) break :blk true;
            for (listing.children) |child| {
                if (child.state == .boundary) break :blk true;
                // A folder that could not be read counts as visible, as in git.
                const child_index = by_path.get(child.rel) orelse break :blk true;
                if (visible[child_index]) break :blk true;
            }
            break :blk false;
        };
    }

    // Reserve exactly once: growing the list inside the arena would leave every
    // smaller copy behind.
    var count: usize = 0;
    for (listings, 0..) |listing, index| {
        if (!visible[index]) continue;
        count += listing.files.len;
        for (listing.children) |child| count += @intFromBool(childShown(child, &by_path, visible));
    }
    try out.ensureTotalCapacityPrecise(arena, out.items.len + count);
    for (listings, 0..) |listing, index| {
        if (shared.canceledNow()) return error.Canceled;
        if (!visible[index]) continue;
        for (listing.files) |path| out.appendAssumeCapacity(.{ .path = try arena.dupe(u8, path), .kind = .file });
        for (listing.children) |child| {
            if (childShown(child, &by_path, visible)) out.appendAssumeCapacity(.{ .path = try arena.dupe(u8, child.rel), .kind = .directory });
        }
    }
}

fn childShown(child: Child, by_path: *const std.StringHashMapUnmanaged(usize), visible: []const bool) bool {
    return switch (child.state) {
        .boundary => true,
        .entered => if (by_path.get(child.rel)) |child_index| visible[child_index] else true,
    };
}

fn pathLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => @backingInt(a.kind) < @backingInt(b.kind),
    };
}

/// Length of the sorted prefix that holds the first `cap` files, or null when
/// `entries` has no more than `cap` files. Folder rows do not count.
fn capCut(entries: []const Entry, cap: usize) ?usize {
    var files: usize = 0;
    for (entries, 0..) |entry, index| {
        if (entry.kind != .file) continue;
        if (files == cap) return index;
        files += 1;
    }
    return null;
}

fn testFileCount(entries: []const Entry) usize {
    var files: usize = 0;
    for (entries) |entry| files += @intFromBool(entry.kind == .file);
    return files;
}

test "the cap counts files and keeps the folder rows before the next file" {
    const entries = [_]Entry{
        .{ .path = "a", .kind = .directory },
        .{ .path = "a/1", .kind = .file },
        .{ .path = "b", .kind = .directory },
        .{ .path = "b/2", .kind = .file },
        .{ .path = "c", .kind = .directory },
    };
    try std.testing.expectEqual(@as(?usize, 1), capCut(&entries, 0));
    try std.testing.expectEqual(@as(?usize, 3), capCut(&entries, 1));
    try std.testing.expectEqual(@as(?usize, null), capCut(&entries, 2));
    try std.testing.expectEqual(@as(?usize, null), capCut(&entries, 3));
    try std.testing.expectEqual(@as(?usize, null), capCut(entries[4..], 0));
}

test "folder rows the cap does not count stay within the collection limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    const folders_per_listing = 20;
    for (0..folders_per_listing) |i| {
        for (0..folders_per_listing) |j| try tree.dir(try arena.print("plain/d{d:0>2}/s{d:0>2}", .{ i, j }));
    }
    const root = try std.Io.Dir.path.join(arena, &.{ tree.root, "plain" });
    const cap = 10;
    // The walk stops after the listing that crosses the limit; each worker
    // may finish one listing it already started.
    for ([_]usize{ 1, 8 }) |workers| {
        var result = try scan(std.testing.allocator, root, .{ .candidate_cap = cap, .max_workers = workers }, null);
        defer result.deinit();
        try std.testing.expect(result.tree.incomplete and result.tree.cap_reached);
        try std.testing.expectEqual(@as(usize, 0), testFileCount(result.tree.entries));
        try std.testing.expect(result.tree.entries.len <= collect_factor * cap + workers * folders_per_listing);
    }
}

test "root dir filter skips folders whose names cannot start a match" {
    const KeepOnly = struct {
        fn matches(_: ?*const anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "kept");
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    try tree.file("kept/a/x.txt", "x");
    try tree.file("kept/other/c/z.txt", "z");
    try tree.file("skipped/b/y.txt", "y");
    var result = try scan(alloc, tree.root, .{ .dir_filter = .{ .matches = KeepOnly.matches } }, null);
    defer result.deinit();
    try std.testing.expect(result.tree.dir_filtered);
    var saw_kept_other = false;
    for (result.tree.entries) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.path, "skipped"));
        if (std.mem.eql(u8, entry.path, "kept/other/c/z.txt")) saw_kept_other = true;
    }
    try std.testing.expect(saw_kept_other);
    try std.testing.expectEqual(@as(usize, 2), testFileCount(result.tree.entries));
}

const TestTree = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,

    fn init(arena: Allocator) !TestTree {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".") };
    }

    fn file(self: *TestTree, path: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn dir(self: *TestTree, path: []const u8) !void {
        try self.tmp.dir.createDirPath(std.testing.io, path);
    }

    /// A repository whose index tracks `tracked`.
    fn repo(self: *TestTree, arena: Allocator, name: []const u8, tracked: []const git_index.TestEntry) !void {
        try self.file(try arena.print("{s}/.git/HEAD", .{name}), "ref: refs/heads/main\n");
        try self.dir(try arena.print("{s}/.git/objects", .{name}));
        try self.dir(try arena.print("{s}/.git/refs", .{name}));
        try self.file(try arena.print("{s}/.git/index", .{name}), try git_index.buildForTest(arena, 2, .sha1, tracked, ""));
    }
};

fn expectEntries(result: Result, expected: []const Entry) !void {
    errdefer for (result.tree.entries) |entry| std.debug.print("  got {s} {s}\n", .{ @tagName(entry.kind), entry.path });
    try std.testing.expectEqual(expected.len, result.tree.entries.len);
    for (expected, result.tree.entries) |want, have| {
        try std.testing.expectEqualStrings(want.path, have.path);
        try std.testing.expectEqual(want.kind, have.kind);
    }
}

test "repository scan follows git: index, ignore rules, folder rules and boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    try tree.repo(arena, "repo", &.{
        .{ .path = "a.txt" },
        .{ .path = "c.log" },
        .{ .path = "deleted.txt" },
        .{ .path = "dist/keep.txt" },
        .{ .path = "mod", .mode = 0o160000 },
    });
    try tree.file("repo/.gitignore", "*.log\ndist/\n*.tmp\n");
    try tree.file("repo/a.txt", "a");
    try tree.file("repo/b.log", "b");
    try tree.file("repo/c.log", "c");
    try tree.file("repo/dist/keep.txt", "k");
    try tree.file("repo/dist/new.txt", "n");
    try tree.file("repo/dist/sub/deep.txt", "d");
    try tree.file("repo/mod/inner.txt", "i");
    try tree.file("repo/nested/.git/HEAD", "ref: refs/heads/main\n");
    try tree.dir("repo/nested/.git/objects");
    try tree.dir("repo/nested/.git/refs");
    try tree.file("repo/nested/file.txt", "f");
    try tree.file("repo/onlyignored/x.tmp", "x");
    try tree.dir("repo/onlyignored/deeper");
    try tree.file("repo/onlyignored/deeper/y.tmp", "y");
    try tree.dir("repo/empty");
    try tree.file("repo/.hidden/h.txt", "h");
    try tree.tmp.dir.symLink(std.testing.io, "a.txt", "repo/link", .{});
    try tree.tmp.dir.symLink(std.testing.io, "dist", "repo/dirlink", .{});

    var result = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" }), .{}, null);
    defer result.deinit();
    try std.testing.expect(result.tree.repository);
    try std.testing.expect(!result.tree.incomplete);
    try expectEntries(result, &.{
        .{ .path = ".gitignore", .kind = .file },
        .{ .path = ".hidden", .kind = .directory },
        .{ .path = ".hidden/h.txt", .kind = .file },
        .{ .path = "a.txt", .kind = .file },
        .{ .path = "c.log", .kind = .file },
        .{ .path = "dirlink", .kind = .file },
        .{ .path = "dist", .kind = .directory },
        .{ .path = "dist/keep.txt", .kind = .file },
        .{ .path = "empty", .kind = .directory },
        .{ .path = "link", .kind = .file },
        .{ .path = "mod", .kind = .directory },
        .{ .path = "nested", .kind = .directory },
    });

    // Scanning a subfolder applies the rules above it, with paths relative to it.
    try tree.file("repo/.hidden/skip.log", "s");
    var sub = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo/.hidden" }), .{}, null);
    defer sub.deinit();
    try std.testing.expect(sub.tree.repository);
    try expectEntries(sub, &.{.{ .path = "h.txt", .kind = .file }});

    // A root that is itself ignored is listed with plain rules.
    var ignored_root = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo/dist" }), .{}, null);
    defer ignored_root.deinit();
    try std.testing.expect(!ignored_root.tree.repository);
    try expectEntries(ignored_root, &.{
        .{ .path = "keep.txt", .kind = .file },
        .{ .path = "new.txt", .kind = .file },
        .{ .path = "sub", .kind = .directory },
        .{ .path = "sub/deep.txt", .kind = .file },
    });
}

test "plain scan applies .gitignore files and the skipped names, also below an ignored root" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    try tree.repo(arena, "repo", &.{.{ .path = "plain/tracked.txt" }});
    try tree.file("repo/.gitignore", "plain/\n");
    try tree.file("repo/plain/.gitignore", "*.log\n");
    try tree.file("repo/plain/tracked.txt", "t");
    try tree.file("repo/plain/a.log", "a");
    try tree.file("repo/plain/src/main.zig", "m");
    try tree.file("repo/plain/node_modules/pkg/index.js", "p");
    try tree.file("repo/plain/build/out.o", "o");
    try tree.file("repo/plain/sub/dist", "named like a skipped folder");

    var result = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo/plain" }), .{}, null);
    defer result.deinit();
    try std.testing.expect(!result.tree.repository);
    try expectEntries(result, &.{
        .{ .path = ".gitignore", .kind = .file },
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/main.zig", .kind = .file },
        .{ .path = "sub", .kind = .directory },
        .{ .path = "tracked.txt", .kind = .file },
    });
    // What the names left out, a file named like a skipped folder included,
    // so a listing can say so.
    try expectSkipped(result, &.{ "build", "node_modules", "sub/dist" });

    var custom = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo/plain" }), .{ .skipped_names = &.{"src"} }, null);
    defer custom.deinit();
    try expectSkipped(custom, &.{"src"});
    try expectEntries(custom, &.{
        .{ .path = ".gitignore", .kind = .file },
        .{ .path = "build", .kind = .directory },
        .{ .path = "build/out.o", .kind = .file },
        .{ .path = "node_modules", .kind = .directory },
        .{ .path = "node_modules/pkg", .kind = .directory },
        .{ .path = "node_modules/pkg/index.js", .kind = .file },
        .{ .path = "sub", .kind = .directory },
        .{ .path = "sub/dist", .kind = .file },
        .{ .path = "tracked.txt", .kind = .file },
    });
}

test "default_skipped_names includes target" {
    for (default_skipped_names) |name| {
        if (std.mem.eql(u8, name, "target")) return;
    }
    return error.TestExpectedTargetSkipped;
}

fn expectSkipped(result: Result, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, result.tree.skipped.len);
    for (expected, result.tree.skipped) |want, have| try std.testing.expectEqualStrings(want, have);
}

test "a plain scan records each entry it skipped by name, the same with one worker or many" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The temporary folder sits below an ignored path, so plain rules apply.
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    for (0..200) |i| {
        try tree.file(try arena.print("w/p{d:0>3}/src/a.js", .{i}), "x");
        try tree.file(try arena.print("w/p{d:0>3}/dist/b.js", .{i}), "x");
        // Inside a skipped folder, so never read.
        try tree.file(try arena.print("w/p{d:0>3}/dist/build/c.js", .{i}), "x");
        try tree.file(try arena.print("w/p{d:0>3}/node_modules/m/d.js", .{i}), "x");
    }
    const root = try std.Io.Dir.path.join(arena, &.{ tree.root, "w" });

    var serial = try scan(std.testing.allocator, root, .{ .max_workers = 1 }, null);
    defer serial.deinit();
    try std.testing.expect(!serial.tree.repository);
    try std.testing.expectEqual(@as(usize, 400), serial.tree.skipped.len);
    try std.testing.expectEqualStrings("p000/dist", serial.tree.skipped[0]);
    try std.testing.expectEqualStrings("p000/node_modules", serial.tree.skipped[1]);
    try std.testing.expectEqualStrings("p199/node_modules", serial.tree.skipped[399]);
    // Workers take the folders in any order; the list never changes.
    for (0..20) |_| {
        var parallel = try scan(std.testing.allocator, root, .{ .max_workers = 8 }, null);
        defer parallel.deinit();
        try std.testing.expectEqual(serial.tree.skipped.len, parallel.tree.skipped.len);
        for (serial.tree.skipped, parallel.tree.skipped) |a, b| try std.testing.expectEqualStrings(a, b);
    }

    // A skipped entry whose path is over the limit can't be named, so it
    // counts as overlong: `p000/node_modules` here, and each `src/a.js`.
    var short = try scan(std.testing.allocator, root, .{ .max_path_bytes = 10 }, null);
    defer short.deinit();
    try std.testing.expectEqual(@as(usize, 200), short.tree.skipped.len);
    for (short.tree.skipped) |path| try std.testing.expect(std.mem.endsWith(u8, path, "/dist"));
    try std.testing.expectEqual(@as(usize, 400), short.tree.skipped_overlong);

    // Inside a repository git's rules decide and nothing is skipped by name.
    try tree.repo(arena, "w", &.{});
    var repository = try scan(std.testing.allocator, root, .{}, null);
    defer repository.deinit();
    try std.testing.expect(repository.tree.repository);
    try std.testing.expectEqual(@as(usize, 0), repository.tree.skipped.len);
}

test "scan caps, skips overlong paths, cancels and is the same with one worker or many" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    try tree.repo(arena, "repo", &.{});
    for (0..60) |i| {
        for (0..3) |j| try tree.file(try arena.print("repo/d{d:0>2}/s{d}/f.txt", .{ i, j }), "x");
    }
    const root = try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" });

    var serial = try scan(std.testing.allocator, root, .{ .max_workers = 1 }, null);
    defer serial.deinit();
    var parallel = try scan(std.testing.allocator, root, .{ .max_workers = 8 }, null);
    defer parallel.deinit();
    try std.testing.expectEqual(@as(usize, 60 * 7), serial.tree.entries.len);
    try std.testing.expectEqual(serial.tree.entries.len, parallel.tree.entries.len);
    for (serial.tree.entries, parallel.tree.entries) |a, b| {
        try std.testing.expectEqualStrings(a.path, b.path);
        try std.testing.expectEqual(a.kind, b.kind);
    }
    for (serial.tree.entries[1..], serial.tree.entries[0 .. serial.tree.entries.len - 1]) |later, earlier| {
        try std.testing.expect(entryLessThan({}, earlier, later));
    }

    // The cap counts files only: 180 files and 240 folder rows fit a cap of
    // 180, though the entries outnumber it.
    var exact = try scan(std.testing.allocator, root, .{ .candidate_cap = 180 }, null);
    defer exact.deinit();
    try std.testing.expect(!exact.tree.incomplete and !exact.tree.cap_reached);
    try std.testing.expectEqual(serial.tree.entries.len, exact.tree.entries.len);
    // Within the collection limit the cap keeps the sorted prefix that holds
    // the first files, ending just before the next file.
    var capped = try scan(std.testing.allocator, root, .{ .candidate_cap = 120 }, null);
    defer capped.deinit();
    // Below it the walk read everything, so only the cap was reached.
    try std.testing.expect(!capped.tree.incomplete and capped.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 120), testFileCount(capped.tree.entries));
    const kept = capped.tree.entries.len;
    for (capped.tree.entries, serial.tree.entries[0..kept]) |a, b| try std.testing.expectEqualStrings(b.path, a.path);
    try std.testing.expectEqual(tree_mod.Kind.file, serial.tree.entries[kept].kind);
    // Past it, reading stops early: still capped, sorted and incomplete.
    var tiny = try scan(std.testing.allocator, root, .{ .candidate_cap = 10 }, null);
    defer tiny.deinit();
    try std.testing.expect(tiny.tree.incomplete and tiny.tree.cap_reached);
    try std.testing.expect(testFileCount(tiny.tree.entries) <= 10);
    for (tiny.tree.entries[1..], tiny.tree.entries[0 .. tiny.tree.entries.len - 1]) |later, earlier| try std.testing.expect(entryLessThan({}, earlier, later));

    var short = try scan(std.testing.allocator, root, .{ .max_path_bytes = 6 }, null);
    defer short.deinit();
    // Folders whose only files are over the limit stay listed.
    try std.testing.expectEqual(@as(usize, 60 * 4), short.tree.entries.len);
    for (short.tree.entries) |entry| try std.testing.expectEqual(tree_mod.Kind.directory, entry.kind);
    try std.testing.expectEqual(@as(usize, 60 * 3), short.tree.skipped_overlong);

    var stop: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, scan(std.testing.allocator, root, .{}, &stop));
    // A stop time already past cancels the same way, with no flag.
    try std.testing.expectError(error.Canceled, scan(std.testing.allocator, root, .{ .stop_at_ns = tree_mod.nowNs() - 1 }, null));
    try std.testing.expectError(error.RootUnavailable, scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ root, "missing" }), .{}, null));
}

test "between-phase stop checks cancel a scan whose deadline passes after the directory walk" {
    const ThresholdClock = struct {
        reads: std.atomic.Value(u32) = .init(0),
        expire_at_read: u32,
        const base_ns: i64 = 1_000_000_000_000;

        fn nowNs(raw: *anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const call = self.reads.fetchAdd(1, .acq_rel);
            return if (call >= self.expire_at_read) base_ns + 1 else base_ns;
        }

        fn hook(self: *@This()) StopClock {
            return .{ .context = self, .now_ns = nowNs };
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    // Three folders with < 64 total entries so the walk reads the clock once
    // (on check 0) and the remaining reads are exclusively the between-phase
    // `shared.canceledNow()` checks: post-walk, per-listing assemble, post-
    // assemble, and post-sort.
    try tree.file("a/one.txt", "1");
    try tree.file("b/two.txt", "2");

    var baseline_clock: ThresholdClock = .{ .expire_at_read = std.math.maxInt(u32) };
    var baseline = try scan(std.testing.allocator, tree.root, .{
        .max_workers = 1,
        .stop_at_ns = ThresholdClock.base_ns + 1,
        .stop_clock = baseline_clock.hook(),
    }, null);
    defer baseline.deinit();
    try std.testing.expectEqual(@as(usize, 2), testFileCount(baseline.tree.entries));
    // 1 walk check + 1 post-walk + 3 assemble listings + 1 post-assemble + 1 post-sort = 7.
    const total_reads = baseline_clock.reads.load(.acquire);
    try std.testing.expectEqual(@as(u32, 7), total_reads);

    // Crossing `stop_at_ns` on every post-walk check (reads 1..total_reads-1)
    // must cancel the scan right at that check.
    for (1..total_reads) |expire_on| {
        var clock: ThresholdClock = .{ .expire_at_read = @intCast(expire_on) };
        try std.testing.expectError(error.Canceled, scan(std.testing.allocator, tree.root, .{
            .max_workers = 1,
            .stop_at_ns = ThresholdClock.base_ns + 1,
            .stop_clock = clock.hook(),
        }, null));
        try std.testing.expectEqual(@as(u32, @intCast(expire_on + 1)), clock.reads.load(.acquire));
    }
}

test "per-scan stop clocks stay isolated across concurrent scans" {
    const FixedClock = struct {
        value_ns: i64,
        reads: std.atomic.Value(u32) = .init(0),

        fn nowNs(raw: *anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.reads.fetchAdd(1, .acq_rel);
            return self.value_ns;
        }

        fn hook(self: *@This()) StopClock {
            return .{ .context = self, .now_ns = nowNs };
        }
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    try tree.file("sub/file.txt", "ok");

    var live_clock: FixedClock = .{ .value_ns = 1_000_000_000_000 };
    var expired_clock: FixedClock = .{ .value_ns = 2_000_000_000_000 };
    const stop_at_ns: i64 = 1_500_000_000_000;

    const Runner = struct {
        root: []const u8,
        stop_at_ns: i64,
        clock: StopClock,
        expect_cancel: bool,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            for (0..16) |_| {
                const res = scan(std.testing.allocator, self.root, .{
                    .max_workers = 2,
                    .stop_at_ns = self.stop_at_ns,
                    .stop_clock = self.clock,
                }, null);
                if (self.expect_cancel) {
                    if (res) |*ok| {
                        var owned = ok.*;
                        owned.deinit();
                        self.failed.store(true, .release);
                        return;
                    } else |err| if (err != error.Canceled) {
                        self.failed.store(true, .release);
                        return;
                    }
                } else {
                    if (res) |*ok| {
                        var owned = ok.*;
                        defer owned.deinit();
                        if (testFileCount(owned.tree.entries) != 1) {
                            self.failed.store(true, .release);
                            return;
                        }
                    } else |_| {
                        self.failed.store(true, .release);
                        return;
                    }
                }
            }
        }
    };

    var live: Runner = .{ .root = tree.root, .stop_at_ns = stop_at_ns, .clock = live_clock.hook(), .expect_cancel = false };
    var expired: Runner = .{ .root = tree.root, .stop_at_ns = stop_at_ns, .clock = expired_clock.hook(), .expect_cancel = true };
    const t1 = try std.Thread.spawn(.{}, Runner.run, .{&live});
    const t2 = try std.Thread.spawn(.{}, Runner.run, .{&expired});
    t1.join();
    t2.join();
    try std.testing.expect(!live.failed.load(.acquire));
    try std.testing.expect(!expired.failed.load(.acquire));
    try std.testing.expect(live_clock.reads.load(.acquire) >= 16);
    try std.testing.expect(expired_clock.reads.load(.acquire) >= 16);
}

test "repository scan reports an unusable index as incomplete and keeps untracked files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    try tree.repo(arena, "repo", &.{});
    try tree.file("repo/.git/index", "DIRC garbage");
    try tree.file("repo/.gitignore", "*.log\n");
    try tree.file("repo/kept.txt", "k");
    try tree.file("repo/committed.log", "c");
    var result = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" }), .{}, null);
    defer result.deinit();
    try std.testing.expect(result.tree.incomplete);
    try expectEntries(result, &.{
        .{ .path = ".gitignore", .kind = .file },
        .{ .path = "kept.txt", .kind = .file },
    });
}

test "refresh trusts an old unchanged tree and rejects every kind of change" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    const cases = [_][]const u8{ "unchanged", "new_file", "ignore_edit", "index", "config", "replaced", "future" };
    for (cases) |name| {
        try tree.repo(arena, name, &.{.{ .path = "src/a.txt" }});
        try tree.file(try arena.print("{s}/.gitignore", .{name}), "*.log\n");
        try tree.file(try arena.print("{s}/src/a.txt", .{name}), "a");
        try tree.file(try arena.print("{s}/docs/b.md", .{name}), "b");
    }
    const future: std.Io.Timestamp = .{ .nanoseconds = @as(i96, tree_mod.nowNs()) + 3600 * std.time.ns_per_s };
    try tree.tmp.dir.setTimestamps(std.testing.io, "future/docs", .{ .modify_timestamp = .{ .new = future } });
    // Folders above a searched one that have no `.gitignore` yet.
    const first_rules = [_][]const u8{ "root_rules", "parent_rules" };
    for (first_rules) |name| {
        try tree.repo(arena, name, &.{.{ .path = "a/b/x.txt" }});
        try tree.file(try arena.print("{s}/a/b/x.txt", .{name}), "x");
        try tree.file(try arena.print("{s}/a/b/y.secret", .{name}), "y");
    }

    // A tree scanned right after its files changed is never reused.
    {
        const root = try std.Io.Dir.path.join(arena, &.{ tree.root, "unchanged" });
        var racy = try scan(std.testing.allocator, root, .{}, null);
        defer racy.deinit();
        try std.testing.expect(!tree_mod.isCurrent(&racy.tree, root, &default_skipped_names, null));
    }

    io_mod.sleep(@intCast(tree_mod.granularity_margin_ns + std.time.ns_per_s / 2));
    var results: [cases.len]Result = undefined;
    var roots: [cases.len][]const u8 = undefined;
    for (cases, 0..) |name, i| {
        roots[i] = try std.Io.Dir.path.join(arena, &.{ tree.root, name });
        results[i] = try scan(std.testing.allocator, roots[i], .{}, null);
    }
    defer for (&results) |*result| result.deinit();
    var rule_results: [first_rules.len]Result = undefined;
    var rule_roots: [first_rules.len][]const u8 = undefined;
    for (first_rules, 0..) |name, i| {
        rule_roots[i] = try std.Io.Dir.path.join(arena, &.{ tree.root, name });
        rule_results[i] = try scan(std.testing.allocator, rule_roots[i], .{}, null);
    }
    defer for (&rule_results) |*result| result.deinit();
    for (&rule_results, rule_roots) |*result, root| try std.testing.expect(tree_mod.isCurrent(&result.tree, root, &default_skipped_names, "a/b"));

    try std.testing.expect(tree_mod.isCurrent(&results[0].tree, roots[0], &default_skipped_names, null));
    try std.testing.expect(!tree_mod.isCurrent(&results[0].tree, roots[0], &.{"node_modules"}, null));

    try tree.file("new_file/src/c.txt", "c");
    try tree.file("ignore_edit/.gitignore", "*.md\n");
    try tree.file("index/.git/index", try git_index.buildForTest(arena, 2, .sha1, &.{ .{ .path = "src/a.txt" }, .{ .path = "docs/b.md" } }, ""));
    try tree.file("config/.git/config", "[core]\n\tignorecase = true\n");
    try tree.tmp.dir.rename("replaced", tree.tmp.dir, "replaced-old", std.testing.io);
    try tree.repo(arena, "replaced", &.{.{ .path = "src/a.txt" }});

    // A change in `src` leaves a check of `docs` alone.
    try std.testing.expect(tree_mod.isCurrent(&results[1].tree, roots[1], &default_skipped_names, "docs"));
    // A first `.gitignore` above a searched folder makes it stale.
    try tree.file("root_rules/.gitignore", "*.secret\n");
    try tree.file("parent_rules/a/.gitignore", "*.secret\n");
    for (&rule_results, rule_roots, first_rules) |*result, root, name| {
        if (tree_mod.isCurrent(&result.tree, root, &default_skipped_names, "a/b")) {
            std.debug.print("subtree reported current after a new .gitignore above it: {s}\n", .{name});
            return error.TestExpectedStale;
        }
    }
    for (results[1..], roots[1..], cases[1..]) |*result, root, name| {
        if (tree_mod.isCurrent(&result.tree, root, &default_skipped_names, null)) {
            std.debug.print("stale tree reported current: {s}\n", .{name});
            return error.TestExpectedStale;
        }
    }
}

test "listImmediateFiles bounds work, skips symlinks and hidden or ignored files, and never recurses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    // Non-repo workspace with .gitignore, hidden file, symlink, subdir, ignored dir, and skipped dir.
    try tree.file("plain/.gitignore", "ignored.rs\nignored_dir/\n");
    try tree.file("plain/src/branch_store.rs", "ok");
    try tree.file("plain/src/memory_store.rs", "ok");
    try tree.file("plain/src/ignored.rs", "no");
    try tree.file("plain/src/.hidden_store.rs", "no");
    try tree.file("plain/src/sub/deep_store.rs", "no");
    try tree.file("plain/ignored_dir/secret.rs", "no");
    try tree.file("plain/node_modules/pkg.rs", "no");
    try tree.tmp.dir.symLink(std.testing.io, "branch_store.rs", "plain/src/link_store.rs", .{});
    try tree.tmp.dir.symLink(std.testing.io, "src", "plain/link_src", .{ .is_directory = true });

    const plain_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "plain" });
    const src_files = try listImmediateFiles(arena, std.testing.allocator, plain_root, "src", .{});
    try std.testing.expect(!src_files.incomplete);
    try std.testing.expect(!src_files.directory_excluded);
    try std.testing.expectEqual(@as(usize, 2), src_files.names.len);
    try std.testing.expectEqualStrings("branch_store.rs", src_files.names[0]);
    try std.testing.expectEqualStrings("memory_store.rs", src_files.names[1]);

    // Ignored directory, skipped directory, hidden directory, symlinked parent, and entry cap.
    const ignored_dir = try listImmediateFiles(arena, std.testing.allocator, plain_root, "ignored_dir", .{});
    try std.testing.expect(ignored_dir.directory_excluded);
    try std.testing.expectEqual(@as(usize, 0), ignored_dir.names.len);

    const skipped_dir = try listImmediateFiles(arena, std.testing.allocator, plain_root, "node_modules", .{});
    try std.testing.expect(skipped_dir.directory_excluded);

    const link_parent = try listImmediateFiles(arena, std.testing.allocator, plain_root, "link_src", .{});
    try std.testing.expect(link_parent.incomplete);
    try std.testing.expectEqual(@as(usize, 0), link_parent.names.len);

    const capped = try listImmediateFiles(arena, std.testing.allocator, plain_root, "src", .{ .max_entries = 1 });
    try std.testing.expect(capped.incomplete);
    try std.testing.expectEqual(@as(usize, 0), capped.names.len);

    // Git repository: tracked ignored file stays visible, untracked ignored file stays excluded.
    try tree.repo(arena, "repo", &.{.{ .path = "src/tracked_ignored.rs" }});
    try tree.file("repo/.gitignore", "*_ignored.rs\n");
    try tree.file("repo/src/tracked_ignored.rs", "tracked");
    try tree.file("repo/src/untracked_ignored.rs", "ignored");
    try tree.file("repo/src/branch_store.rs", "ok");
    const repo_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" });
    const repo_files = try listImmediateFiles(arena, std.testing.allocator, repo_root, "src", .{});
    try std.testing.expect(!repo_files.incomplete);
    try std.testing.expect(!repo_files.directory_excluded);
    try std.testing.expectEqual(@as(usize, 2), repo_files.names.len);
    try std.testing.expectEqualStrings("branch_store.rs", repo_files.names[0]);
    try std.testing.expectEqualStrings("tracked_ignored.rs", repo_files.names[1]);

    // Nested git repository under a non-repo parent is excluded as a boundary.
    try tree.repo(arena, "plain/nested_repo", &.{.{ .path = "src/branch_store.rs" }});
    try tree.file("plain/nested_repo/src/branch_store.rs", "nested");
    const nested = try listImmediateFiles(arena, std.testing.allocator, plain_root, "nested_repo/src", .{});
    try std.testing.expect(nested.directory_excluded);
    try std.testing.expectEqual(@as(usize, 0), nested.names.len);

    // Malformed `.git` file under a nested directory fails closed.
    try tree.file("plain/bad_git/.git", "not-a-gitdir-pointer\n");
    try tree.file("plain/bad_git/branch_store.rs", "bad");
    const bad_git = try listImmediateFiles(arena, std.testing.allocator, plain_root, "bad_git", .{});
    try std.testing.expect(bad_git.incomplete);
    try std.testing.expectEqual(@as(usize, 0), bad_git.names.len);

    // Oversized `.git/index` and tight scratch budget both fall back safely to incomplete.
    const index_capped = try listImmediateFiles(arena, std.testing.allocator, repo_root, "src", .{ .max_index_bytes = 8 });
    try std.testing.expect(index_capped.incomplete);
    try std.testing.expectEqual(@as(usize, 0), index_capped.names.len);

    const scratch_capped = try listImmediateFiles(arena, std.testing.allocator, repo_root, "src", .{ .max_scratch_bytes = 64 });
    try std.testing.expect(scratch_capped.incomplete);
    try std.testing.expectEqual(@as(usize, 0), scratch_capped.names.len);
}

const CountingAllocator = struct {
    child: Allocator,
    total_bytes: std.atomic.Value(usize) = .init(0),
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            // Refuse in-place resize and remap so `SafeAllocator` bucket state
            // does not alter counts between identical runs (cannot import
            // `testing_allocator.zig` across the indexer boundary).
            .vtable = &.{
                .alloc = alloc,
                .resize = std.mem.Allocator.noResize,
                .remap = std.mem.Allocator.noRemap,
                .free = free,
            },
        };
    }

    fn recordPeak(self: *CountingAllocator, live: usize) void {
        var cur = self.peak_bytes.load(.monotonic);
        while (live > cur) {
            cur = self.peak_bytes.cmpxchgWeak(cur, live, .monotonic, .monotonic) orelse break;
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        _ = self.total_bytes.fetchAdd(len, .monotonic);
        const live = self.live_bytes.fetchAdd(len, .monotonic) + len;
        self.recordPeak(live);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        _ = self.live_bytes.fetchSub(memory.len, .monotonic);
    }
};

fn testMatchTxt(_: ?*const anyopaque, rel: []const u8) bool {
    return std.mem.endsWith(u8, rel, ".txt");
}

test "scan max_depth bounds traversal without marking pruned results incomplete" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    try tree.file("plain/top.txt", "1");
    try tree.file("plain/a/mid.txt", "2");
    try tree.file("plain/dev/fx/build.zig", "3");
    try tree.file("plain/aaa/b/c/d/deep.txt", "5");
    try tree.tmp.dir.symLink(std.testing.io, "a", "plain/dirlink", .{ .is_directory = true });
    const root = try std.Io.Dir.path.join(arena, &.{ tree.root, "plain" });

    // Depth 0 returns an empty tree immediately without traversing `root`.
    {
        var depth0 = try scan(std.testing.allocator, root, .{ .max_depth = 0, .candidate_cap = 0 }, null);
        defer depth0.deinit();
        try std.testing.expect(!depth0.tree.incomplete);
        try std.testing.expect(!depth0.tree.cap_reached);
        try std.testing.expectEqual(@as(usize, 0), depth0.tree.entries.len);
        try std.testing.expectEqual(@as(usize, 0), depth0.tree.folders.len);
        try std.testing.expectEqual(@as(usize, 0), depth0.tree.skipped.len);
        var stop: std.atomic.Value(bool) = .init(true);
        try std.testing.expectError(error.Canceled, scan(std.testing.allocator, root, .{ .max_depth = 0 }, &stop));
        try std.testing.expectError(error.RootUnavailable, scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ root, "missing" }), .{ .max_depth = 0 }, null));
    }

    // Depth 1 keeps direct files and directory symlinks (unfollowed), never subdirectories.
    {
        var depth1 = try scan(std.testing.allocator, root, .{ .max_depth = 1 }, null);
        defer depth1.deinit();
        try std.testing.expect(!depth1.tree.incomplete);
        try std.testing.expect(!depth1.tree.cap_reached);
        try expectEntries(depth1, &.{
            .{ .path = "dirlink", .kind = .file },
            .{ .path = "top.txt", .kind = .file },
        });
    }

    // Depth 2 includes depth-2 files and traversed depth-1 directories, excluding depth 3+.
    {
        var depth2 = try scan(std.testing.allocator, root, .{ .max_depth = 2 }, null);
        defer depth2.deinit();
        try std.testing.expect(!depth2.tree.incomplete);
        try std.testing.expect(!depth2.tree.cap_reached);
        try expectEntries(depth2, &.{
            .{ .path = "a", .kind = .directory },
            .{ .path = "a/mid.txt", .kind = .file },
            .{ .path = "aaa", .kind = .directory },
            .{ .path = "dev", .kind = .directory },
            .{ .path = "dirlink", .kind = .file },
            .{ .path = "top.txt", .kind = .file },
        });
    }

    // Depth 3 reaches `dev/fx/build.zig` and excludes depth-4+ entries.
    {
        var depth3 = try scan(std.testing.allocator, root, .{ .max_depth = 3 }, null);
        defer depth3.deinit();
        try std.testing.expect(!depth3.tree.incomplete);
        try std.testing.expect(!depth3.tree.cap_reached);
        try expectEntries(depth3, &.{
            .{ .path = "a", .kind = .directory },
            .{ .path = "a/mid.txt", .kind = .file },
            .{ .path = "aaa", .kind = .directory },
            .{ .path = "aaa/b", .kind = .directory },
            .{ .path = "dev", .kind = .directory },
            .{ .path = "dev/fx", .kind = .directory },
            .{ .path = "dev/fx/build.zig", .kind = .file },
            .{ .path = "dirlink", .kind = .file },
            .{ .path = "top.txt", .kind = .file },
        });
    }

    // Nested git repository at depth 1 remains a boundary at depth 2.
    try tree.repo(arena, "repo", &.{});
    try tree.file("repo/nested/.git/HEAD", "ref: refs/heads/main\n");
    try tree.dir("repo/nested/.git/objects");
    try tree.dir("repo/nested/.git/refs");
    try tree.file("repo/nested/secret.txt", "s");
    try tree.file("repo/ok/keep.txt", "k");
    {
        var repo_depth2 = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" }), .{ .max_depth = 2 }, null);
        defer repo_depth2.deinit();
        try std.testing.expect(!repo_depth2.tree.incomplete);
        try std.testing.expect(!repo_depth2.tree.cap_reached);
        try expectEntries(repo_depth2, &.{
            .{ .path = "nested", .kind = .directory },
            .{ .path = "ok", .kind = .directory },
            .{ .path = "ok/keep.txt", .kind = .file },
        });
    }
}

test "scan max_depth does not open unreadable directory at the depth boundary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    try tree.dir("blocked");
    try tree.file("top.txt", "ok");
    tree.tmp.dir.setFilePermissions(std.testing.io, "blocked", .fromMode(0), .{}) catch return error.SkipZigTest;
    // Restore inside defer so tmpDir cleanup can remove the directory; if chmod fails,
    // no error can be returned from defer and the test assertions are already done.
    defer tree.tmp.dir.setFilePermissions(std.testing.io, "blocked", .fromMode(0o700), .{}) catch {};

    var shallow_perm = try scan(std.testing.allocator, tree.root, .{ .max_depth = 1 }, null);
    defer shallow_perm.deinit();
    try std.testing.expect(!shallow_perm.tree.incomplete);
    try std.testing.expectEqual(@as(usize, 1), testFileCount(shallow_perm.tree.entries));
}

test "scan max_depth omits skipped directories at the boundary but keeps skipped files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    try tree.file("node_modules/pkg/index.js", "x");
    try tree.file("build", "regular file");
    try tree.file("top.zig", "ok");
    const names = [_][]const u8{ "node_modules", "build" };

    var depth1 = try scan(std.testing.allocator, tree.root, .{ .max_depth = 1, .skipped_names = &names }, null);
    defer depth1.deinit();
    try std.testing.expectEqual(@as(usize, 1), depth1.tree.skipped.len);
    try std.testing.expectEqualStrings("build", depth1.tree.skipped[0]);
    try std.testing.expectEqual(@as(usize, 1), testFileCount(depth1.tree.entries));

    var depth2 = try scan(std.testing.allocator, tree.root, .{ .max_depth = 2, .skipped_names = &names }, null);
    defer depth2.deinit();
    try std.testing.expectEqual(@as(usize, 2), depth2.tree.skipped.len);
    try std.testing.expectEqualStrings("build", depth2.tree.skipped[0]);
    try std.testing.expectEqualStrings("node_modules", depth2.tree.skipped[1]);
}

test "scan max_depth skips deep files and pruned directories for cap and allocation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    // 20 deep files plus 20 pruned depth-3 subdirs exceed collect_limit (2 * 4 = 8)
    // if they were retained, while only 2 files exist at depth <= 3.
    for (0..20) |i| {
        try tree.file(try arena.print("cap/aaa/b/c/d/f{d:0>2}.txt", .{i}), "d");
        try tree.dir(try arena.print("cap/aaa/b/p{d:0>2}", .{i}));
    }
    try tree.file("cap/top.txt", "1");
    try tree.file("cap/dev/fx/build.zig", "3");
    const cap_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "cap" });

    var result = try scan(std.testing.allocator, cap_root, .{ .max_depth = 3, .candidate_cap = 2, .max_workers = 1 }, null);
    defer result.deinit();
    try std.testing.expect(!result.tree.incomplete);
    try std.testing.expect(!result.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 2), testFileCount(result.tree.entries));

    // Adding a third shallow file exceeds candidate_cap = 2.
    try tree.file("cap/dev/fx/extra.zig", "3");
    var capped = try scan(std.testing.allocator, cap_root, .{ .max_depth = 3, .candidate_cap = 2, .max_workers = 1 }, null);
    defer capped.deinit();
    try std.testing.expect(!capped.tree.incomplete);
    try std.testing.expect(capped.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 2), testFileCount(capped.tree.entries));

    // Pruned subdirectories at depth 1 allocate no extra worker bytes.
    const pad: [180]u8 = @splat('d');
    try tree.file("alloc/top.txt", "1");
    for (0..10) |i| try tree.dir(try arena.print("alloc/x{d:0>3}-{s}", .{ i, pad }));
    const alloc_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "alloc" });

    var before_counter: CountingAllocator = .{ .child = std.testing.allocator };
    var before_scan = try scan(before_counter.allocator(), alloc_root, .{ .max_depth = 1, .candidate_cap = 2, .max_workers = 1 }, null);
    before_scan.deinit();

    for (10..200) |i| try tree.dir(try arena.print("alloc/x{d:0>3}-{s}", .{ i, pad }));
    var after_counter: CountingAllocator = .{ .child = std.testing.allocator };
    var after_scan = try scan(after_counter.allocator(), alloc_root, .{ .max_depth = 1, .candidate_cap = 2, .max_workers = 1 }, null);
    defer after_scan.deinit();
    try std.testing.expect(!after_scan.tree.incomplete);
    try std.testing.expect(!after_scan.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 1), testFileCount(after_scan.tree.entries));
    try std.testing.expectEqual(before_counter.total_bytes.load(.monotonic), after_counter.total_bytes.load(.monotonic));
}

test "file_filter does not retain memory for rejected files" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    const pad: [60]u8 = @splat('x');
    try tree.file("small/sub/keep.txt", "k");
    for (0..10) |i| {
        try tree.file(try arena.print("small/sub/rejected_{d:0>3}_{s}.bin", .{ i, &pad }), "r");
    }
    try tree.file("large/sub/keep.txt", "k");
    for (0..200) |i| {
        try tree.file(try arena.print("large/sub/rejected_{d:0>3}_{s}.bin", .{ i, &pad }), "r");
    }

    const small_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "small" });
    const large_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "large" });
    const filter: FileFilter = .{ .matches = testMatchTxt };

    var small_counter: CountingAllocator = .{ .child = std.testing.allocator };
    var small_res = try scan(small_counter.allocator(), small_root, .{ .max_workers = 1, .file_filter = filter }, null);
    defer small_res.deinit();

    var large_counter: CountingAllocator = .{ .child = std.testing.allocator };
    var large_res = try scan(large_counter.allocator(), large_root, .{ .max_workers = 1, .file_filter = filter }, null);
    defer large_res.deinit();

    try std.testing.expectEqual(@as(usize, 1), testFileCount(small_res.tree.entries));
    try std.testing.expectEqual(@as(usize, 1), testFileCount(large_res.tree.entries));
    try std.testing.expectEqual(small_counter.total_bytes.load(.monotonic), large_counter.total_bytes.load(.monotonic));
    try std.testing.expectEqual(small_counter.peak_bytes.load(.monotonic), large_counter.peak_bytes.load(.monotonic));

    var scratch: PathScratch = .{};
    defer scratch.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("b", try scratch.join(std.testing.allocator, "", "b"));
    try std.testing.expectEqualStrings("a/b", try scratch.join(std.testing.allocator, "a", "b"));
    const long_parent: [stack_path_bytes]u8 = @splat('a');
    const first_long = try scratch.join(std.testing.allocator, &long_parent, "file.txt");
    try std.testing.expectEqual(stack_path_bytes + 1 + "file.txt".len, first_long.len);
    const heap_cap = scratch.heap.capacity;
    const second_long = try scratch.join(std.testing.allocator, &long_parent, "next.txt");
    try std.testing.expectEqual(heap_cap, scratch.heap.capacity);
    try std.testing.expect(std.mem.endsWith(u8, second_long, "/next.txt"));
}

test "file_filter preserves untracked git folder visibility and filters symlinks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    try tree.repo(arena, "repo", &.{});
    try tree.file("repo/.gitignore", "*.log\n");
    try tree.file("repo/keep.txt", "k");
    try tree.file("repo/drop.bin", "d");
    try tree.file("repo/untracked/drop.bin", "d");
    try tree.file("repo/ignored_only/skip.log", "s");
    try tree.file("repo/sub/inner.txt", "i");
    try tree.file("repo/sub/inner.bin", "b");
    try tree.tmp.dir.symLink(std.testing.io, "keep.txt", "repo/link_keep.txt", .{});
    try tree.tmp.dir.symLink(std.testing.io, "keep.txt", "repo/link_drop.bin", .{});

    const filter: FileFilter = .{ .matches = testMatchTxt };
    const repo_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" });
    var result = try scan(std.testing.allocator, repo_root, .{ .file_filter = filter }, null);
    defer result.deinit();
    try std.testing.expect(result.tree.repository);
    try std.testing.expect(!result.tree.incomplete and !result.tree.cap_reached);
    try expectEntries(result, &.{
        .{ .path = "keep.txt", .kind = .file },
        .{ .path = "link_keep.txt", .kind = .file },
        .{ .path = "sub", .kind = .directory },
        .{ .path = "sub/inner.txt", .kind = .file },
        .{ .path = "untracked", .kind = .directory },
    });

    // Scanning a subfolder exercises distinct `rel` and `rule_path` scratch buffers.
    var sub_res = try scan(std.testing.allocator, try std.Io.Dir.path.join(arena, &.{ repo_root, "sub" }), .{ .file_filter = filter }, null);
    defer sub_res.deinit();
    try expectEntries(sub_res, &.{.{ .path = "inner.txt", .kind = .file }});
}

test "file_filter handles parallel walks, zero cap, and non-matching files past collect_limit" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    const filter: FileFilter = .{ .matches = testMatchTxt };

    // Above `parallel_threshold` (16): serial and parallel results match.
    for (0..24) |i| {
        try tree.file(try arena.print("wide/d{d:0>2}/drop.bin", .{i}), "d");
        if (i % 2 == 0) try tree.file(try arena.print("wide/d{d:0>2}/keep.txt", .{i}), "k");
    }
    const wide_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "wide" });
    var serial = try scan(std.testing.allocator, wide_root, .{ .max_workers = 1, .file_filter = filter }, null);
    defer serial.deinit();
    var parallel = try scan(std.testing.allocator, wide_root, .{ .max_workers = 8, .file_filter = filter }, null);
    defer parallel.deinit();
    try std.testing.expect(!parallel.tree.incomplete and !parallel.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 12), testFileCount(parallel.tree.entries));
    try std.testing.expectEqual(serial.tree.entries.len, parallel.tree.entries.len);
    for (serial.tree.entries, parallel.tree.entries) |a, b| {
        try std.testing.expectEqualStrings(a.path, b.path);
        try std.testing.expectEqual(a.kind, b.kind);
    }

    // `candidate_cap = 0` stays uncapped when every file is filtered out, and
    // triggers the cap once a matching file exists.
    try tree.file("zero/drop1.bin", "d");
    try tree.file("zero/drop2.bin", "d");
    const zero_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "zero" });
    var zero_empty = try scan(std.testing.allocator, zero_root, .{ .candidate_cap = 0, .file_filter = filter }, null);
    defer zero_empty.deinit();
    try std.testing.expect(!zero_empty.tree.incomplete and !zero_empty.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 0), zero_empty.tree.entries.len);

    try tree.file("zero/keep.txt", "k");
    var zero_hit = try scan(std.testing.allocator, zero_root, .{ .candidate_cap = 0, .file_filter = filter }, null);
    defer zero_hit.deinit();
    try std.testing.expect(zero_hit.tree.cap_reached and zero_hit.tree.incomplete);
    try std.testing.expectEqual(@as(usize, 0), testFileCount(zero_hit.tree.entries));

    // More than `collect_factor * candidate_cap` non-matching files still yield
    // the matching file without hitting `cap_reached`.
    for (0..10) |i| try tree.file(try arena.print("flat/a{d}.bin", .{i}), "d");
    try tree.file("flat/zzz.txt", "k");
    const flat_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "flat" });
    var flat = try scan(std.testing.allocator, flat_root, .{ .candidate_cap = 1, .file_filter = filter }, null);
    defer flat.deinit();
    try std.testing.expect(!flat.tree.incomplete and !flat.tree.cap_reached and !flat.tree.visit_limit_reached);
    try expectEntries(flat, &.{.{ .path = "zzz.txt", .kind = .file }});
}

test "file_filter stops cleanly at max_visited_files" {
    const Counter = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn matches(ctx: ?*const anyopaque, rel: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            _ = @constCast(&self.calls).fetchAdd(1, .monotonic);
            return std.mem.endsWith(u8, rel, ".txt");
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    for (0..4) |i| try tree.file(try arena.print("flat/a{d}.bin", .{i}), "d");
    try tree.file("flat/zzz.txt", "k");
    const flat_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "flat" });

    var exact_counter: Counter = .{};
    var exact = try scan(std.testing.allocator, flat_root, .{
        .candidate_cap = 10,
        .max_visited_files = 5,
        .file_filter = .{ .context = &exact_counter, .matches = Counter.matches },
    }, null);
    defer exact.deinit();
    try std.testing.expect(!exact.tree.incomplete and !exact.tree.visit_limit_reached and !exact.tree.cap_reached);
    try expectEntries(exact, &.{.{ .path = "zzz.txt", .kind = .file }});
    try std.testing.expectEqual(@as(usize, 5), exact_counter.calls.load(.monotonic));

    var over_counter: Counter = .{};
    var over = try scan(std.testing.allocator, flat_root, .{
        .candidate_cap = 10,
        .max_visited_files = 4,
        .file_filter = .{ .context = &over_counter, .matches = Counter.matches },
    }, null);
    defer over.deinit();
    try std.testing.expect(over.tree.incomplete and over.tree.visit_limit_reached and !over.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 4), over_counter.calls.load(.monotonic));

    var zero_counter: Counter = .{};
    var zero = try scan(std.testing.allocator, flat_root, .{
        .candidate_cap = 10,
        .max_visited_files = 0,
        .file_filter = .{ .context = &zero_counter, .matches = Counter.matches },
    }, null);
    defer zero.deinit();
    try std.testing.expect(zero.tree.incomplete and zero.tree.visit_limit_reached and !zero.tree.cap_reached);
    try std.testing.expectEqual(@as(usize, 0), zero_counter.calls.load(.monotonic));

    for (0..2) |d| {
        for (0..3) |f| try tree.file(try arena.print("nested/d{d}/f{d}.bin", .{ d, f }), "d");
    }
    const nested_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "nested" });
    var nested_counter: Counter = .{};
    var nested = try scan(std.testing.allocator, nested_root, .{
        .candidate_cap = 10,
        .max_visited_files = 2,
        .file_filter = .{ .context = &nested_counter, .matches = Counter.matches },
    }, null);
    defer nested.deinit();
    try std.testing.expect(nested.tree.incomplete and nested.tree.visit_limit_reached and !nested.tree.cap_reached);
    try std.testing.expect(nested_counter.calls.load(.monotonic) <= 2);
}

test "scan max_depth prunes deep subtrees before file_filter and max_visited_files" {
    const Counter = struct {
        calls: std.atomic.Value(usize) = .init(0),
        fn matches(ctx: ?*const anyopaque, rel: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            _ = @constCast(&self.calls).fetchAdd(1, .monotonic);
            return std.mem.endsWith(u8, rel, "build.zig");
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    // 20 deep files past max_depth=3 must not consume max_visited_files=5.
    for (0..20) |i| try tree.file(try arena.print("aaa/b/c/d/deep_{d:0>2}.txt", .{i}), "d");
    // 4 shallow non-matching files + 1 matching file at depth <= 3 = 5 total shallow files.
    for (0..4) |i| try tree.file(try arena.print("dev/fx/drop_{d}.bin", .{i}), "x");
    try tree.file("dev/fx/build.zig", "ok");

    var counter: Counter = .{};
    var res = try scan(std.testing.allocator, tree.root, .{
        .candidate_cap = 2,
        .max_depth = 3,
        .max_visited_files = 5,
        .file_filter = .{ .context = &counter, .matches = Counter.matches },
    }, null);
    defer res.deinit();
    try std.testing.expect(!res.tree.incomplete);
    try std.testing.expect(!res.tree.cap_reached);
    try std.testing.expect(!res.tree.visit_limit_reached);
    try std.testing.expectEqual(@as(usize, 5), counter.calls.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), testFileCount(res.tree.entries));
}

test "file_filter preserves nested repository boundary when max_visited_files stops early" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();

    const filter: FileFilter = .{ .matches = testMatchTxt };

    // Untracked nested repository: create files and a subdirectory that sort
    // before `.git` (and before `.git` is created) so `max_visited_files = 1`
    // stops iteration before reaching `.git`.
    try tree.repo(arena, "repo", &.{});
    try tree.file("repo/nested/!dir/deep.txt", "d");
    for (0..16) |i| {
        try tree.file(try arena.print("repo/nested/!{d:0>2}.txt", .{i}), "secret");
    }
    try tree.file("repo/nested/.git/HEAD", "ref: refs/heads/main\n");
    try tree.dir("repo/nested/.git/objects");
    try tree.dir("repo/nested/.git/refs");

    const repo_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "repo" });
    var nested_res = try scan(std.testing.allocator, repo_root, .{
        .max_workers = 1,
        .max_visited_files = 1,
        .file_filter = filter,
    }, null);
    defer nested_res.deinit();
    try std.testing.expect(nested_res.tree.repository);
    try std.testing.expect(nested_res.tree.incomplete);
    try std.testing.expect(nested_res.tree.visit_limit_reached);
    try std.testing.expect(!nested_res.tree.cap_reached);
    try expectEntries(nested_res, &.{
        .{ .path = "nested", .kind = .directory },
    });
    var saw_nested_boundary = false;
    for (nested_res.tree.folders) |folder| {
        if (std.mem.eql(u8, folder.rel, "nested")) {
            try std.testing.expect(folder.boundary);
            saw_nested_boundary = true;
        }
    }
    try std.testing.expect(saw_nested_boundary);

    // Ordinary untracked folder still keeps matches discovered before the visit limit.
    try tree.repo(arena, "repo_plain", &.{});
    for (0..4) |i| {
        try tree.file(try arena.print("repo_plain/untracked/!{d:0>2}.txt", .{i}), "ok");
    }
    const plain_repo_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "repo_plain" });
    var plain_res = try scan(std.testing.allocator, plain_repo_root, .{
        .max_workers = 1,
        .max_visited_files = 1,
        .file_filter = filter,
    }, null);
    defer plain_res.deinit();
    try std.testing.expect(plain_res.tree.incomplete and plain_res.tree.visit_limit_reached);
    try std.testing.expectEqual(@as(usize, 1), testFileCount(plain_res.tree.entries));
    for (plain_res.tree.folders) |folder| {
        if (std.mem.eql(u8, folder.rel, "untracked")) try std.testing.expect(!folder.boundary);
    }

    // Empty `.git` directory is not a repository, so matches before the limit stay listed.
    try tree.repo(arena, "repo_fake", &.{});
    for (0..4) |i| {
        try tree.file(try arena.print("repo_fake/fake/!{d:0>2}.txt", .{i}), "ok");
    }
    try tree.dir("repo_fake/fake/.git");
    const fake_repo_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "repo_fake" });
    var fake_res = try scan(std.testing.allocator, fake_repo_root, .{
        .max_workers = 1,
        .max_visited_files = 1,
        .file_filter = filter,
    }, null);
    defer fake_res.deinit();
    try std.testing.expect(fake_res.tree.incomplete and fake_res.tree.visit_limit_reached);
    try std.testing.expectEqual(@as(usize, 1), testFileCount(fake_res.tree.entries));
    for (fake_res.tree.folders) |folder| {
        if (std.mem.eql(u8, folder.rel, "fake")) try std.testing.expect(!folder.boundary);
    }

    // Plain scan outside a repository keeps the `rules.repository` guard unchanged.
    for (0..4) |i| {
        try tree.file(try arena.print("outside/nested/!{d:0>2}.txt", .{i}), "ok");
    }
    try tree.file("outside/nested/.git/HEAD", "ref: refs/heads/main\n");
    try tree.dir("outside/nested/.git/objects");
    try tree.dir("outside/nested/.git/refs");
    const outside_root = try std.Io.Dir.path.join(arena, &.{ tree.root, "outside" });
    var outside_res = try scan(std.testing.allocator, outside_root, .{
        .max_workers = 1,
        .max_visited_files = 1,
        .file_filter = filter,
    }, null);
    defer outside_res.deinit();
    try std.testing.expect(!outside_res.tree.repository);
    try std.testing.expect(outside_res.tree.incomplete and outside_res.tree.visit_limit_reached);
    try std.testing.expectEqual(@as(usize, 1), testFileCount(outside_res.tree.entries));
}

test "scan sets ignore_unavailable only for unreadable ignore or config sources" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree = try TestTree.init(arena);
    defer tree.tmp.cleanup();
    const pjoin = std.Io.Dir.path.join;

    // Symlinked .gitignore in repo root -> ignore_unavailable only.
    try tree.repo(arena, "bad_gi", &.{});
    try tree.file("target", "*.log\n");
    try tree.file("bad_gi/a.txt", "a");
    try tree.tmp.dir.symLink(std.testing.io, "../target", "bad_gi/.gitignore", .{});
    var r1 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "bad_gi" }), .{}, null);
    defer r1.deinit();
    try std.testing.expect(r1.tree.incomplete and r1.tree.ignore_unavailable and !r1.tree.other_incomplete);

    // Unreadable repo config -> ignore_unavailable only.
    try tree.repo(arena, "bad_cfg", &.{});
    try tree.file("bad_cfg/.git/config", "[broken\n");
    try tree.file("bad_cfg/a.txt", "a");
    var r2 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "bad_cfg" }), .{}, null);
    defer r2.deinit();
    try std.testing.expect(r2.tree.incomplete and r2.tree.ignore_unavailable and !r2.tree.other_incomplete);

    // Symlinked info/exclude (wide.unavailable) -> ignore_unavailable only.
    try tree.repo(arena, "bad_wide", &.{});
    try tree.dir("bad_wide/.git/info");
    try tree.tmp.dir.symLink(std.testing.io, "../../../target", "bad_wide/.git/info/exclude", .{});
    try tree.file("bad_wide/a.txt", "a");
    var r3 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "bad_wide" }), .{}, null);
    defer r3.deinit();
    try std.testing.expect(r3.tree.incomplete and r3.tree.ignore_unavailable and !r3.tree.other_incomplete);

    // Ancestor symlinked .gitignore when scanning a subdirectory -> ignore_unavailable only.
    try tree.repo(arena, "anc", &.{});
    try tree.tmp.dir.symLink(std.testing.io, "../target", "anc/.gitignore", .{});
    try tree.file("anc/sub/a.txt", "a");
    var r4 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "anc/sub" }), .{}, null);
    defer r4.deinit();
    try std.testing.expect(r4.tree.incomplete and r4.tree.ignore_unavailable and !r4.tree.other_incomplete);

    // Corrupt .git/index alone -> other_incomplete only (NOT ignore_unavailable).
    try tree.repo(arena, "bad_idx", &.{});
    try tree.file("bad_idx/.git/index", "DIRC garbage");
    try tree.file("bad_idx/a.txt", "a");
    var r5 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "bad_idx" }), .{}, null);
    defer r5.deinit();
    try std.testing.expect(r5.tree.incomplete and !r5.tree.ignore_unavailable and r5.tree.other_incomplete);

    // Both symlinked .gitignore AND corrupt .git/index -> both flags set.
    try tree.tmp.dir.symLink(std.testing.io, "../target", "bad_idx/.gitignore", .{});
    var r6 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "bad_idx" }), .{}, null);
    defer r6.deinit();
    try std.testing.expect(r6.tree.incomplete and r6.tree.ignore_unavailable and r6.tree.other_incomplete);

    // cap_reached and visit_limit_reached alone -> NOT ignore_unavailable.
    try tree.repo(arena, "cap", &.{});
    for (0..10) |i| try tree.file(try arena.print("cap/f{d}.txt", .{i}), "x");
    var r7 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "cap" }), .{ .candidate_cap = 1 }, null);
    defer r7.deinit();
    try std.testing.expect(r7.tree.cap_reached and !r7.tree.ignore_unavailable and r7.tree.other_incomplete);

    const all_filter: FileFilter = .{ .matches = struct {
        fn m(_: ?*const anyopaque, _: []const u8) bool {
            return true;
        }
    }.m };
    var r8 = try scan(std.testing.allocator, try pjoin(arena, &.{ tree.root, "cap" }), .{ .file_filter = all_filter, .max_visited_files = 1, .max_workers = 1 }, null);
    defer r8.deinit();
    try std.testing.expect(r8.tree.visit_limit_reached and !r8.tree.ignore_unavailable and r8.tree.other_incomplete);
}
