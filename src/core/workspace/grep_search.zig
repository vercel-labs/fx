const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const glob_pattern = @import("glob_pattern.zig");
const io_mod = @import("../shared/io.zig");
const pathing = @import("pathing.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_files = @import("tool_files.zig");

const Allocator = std.mem.Allocator;

fn cancellationRequested(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |flag| flag.load(.acquire) else false;
}

/// Maximum number of matches rendered to model-visible output.
pub const output_cap: usize = 200;

/// Maximum number of matching lines collected before grep stops scanning.
pub const collection_cap: usize = 2000;

/// Maximum number of unique matching files collected before `files_with_matches`
/// stops scanning (`RULES.md` D8).
pub const file_collection_cap: usize = collection_cap;

/// Bytes read from a file at a time. A line up to this long is matched in
/// place; a longer one is matched piece by piece, and a match keeps only its
/// first `chunk_bytes` bytes plus one, enough for the output to mark the cut.
/// Files of any size are searched with this one buffer.
pub const chunk_bytes: usize = 64 * 1024;

/// Filesystem match collected by grep search.
pub const Match = struct {
    absolute_path: []const u8,
    line_number: usize,
    line: []const u8,
};

/// Reason a grep collection stopped before exhausting the search root.
const TruncatedReason = enum {
    collection_cap,
    file_collection_cap,
};

/// Owned-in-arena result of a grep search collection pass.
pub const Result = struct {
    matches: []const Match,
    truncated_reason: ?TruncatedReason = null,
    candidate_count: usize = 0,
    candidate_cap: usize = tool_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    candidate_cap_reached: bool = false,
    candidate_visit_limit_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},
};

/// Owned-in-arena result of a grep `files_with_matches` pass.
pub const FilesResult = struct {
    files: []const []const u8,
    truncated_reason: ?TruncatedReason = null,
    candidate_count: usize = 0,
    candidate_cap: usize = tool_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    candidate_cap_reached: bool = false,
    candidate_visit_limit_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},
};

/// Owned-in-arena summary of a grep search count pass.
pub const CountResult = struct {
    matching_lines: usize = 0,
    matching_files: usize = 0,
    candidate_count: usize = 0,
    candidate_cap: usize = tool_files.default_candidate_cap,
    candidate_incomplete: bool = false,
    candidate_cap_reached: bool = false,
    candidate_visit_limit_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},
};

/// Collects literal line matches below a directory root. Returned slices are
/// owned by `arena`, which only the calling thread uses. `scratch` must be
/// thread-safe; it backs the listing and the content scan and is released
/// before return, so retained memory grows with matches, not scanned bytes.
/// The parallel search and its merge are modeled in `tests/tla/indexer/GrepCut.tla`.
pub fn collectDirectoryMatches(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
) !Result {
    return collectDirectoryMatchesWithIgnored(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, tool_files.default_skipped_names, include, null);
}

pub fn collectDirectoryMatchesWithIgnored(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
) !Result {
    return collectDirectoryMatchesWithOptions(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{ .cancel = cancel });
}

pub fn collectDirectoryFilesWithIgnored(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
) !FilesResult {
    return collectDirectoryFilesWithOptions(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{ .cancel = cancel });
}

pub fn countDirectoryMatchesWithIgnored(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
) !CountResult {
    return countDirectoryMatchesWithOptions(scratch, arena, workspace_root, absolute_root, pattern, case_insensitive, ignored_names, include, .{ .cancel = cancel });
}

fn collectDirectoryMatchesWithOptions(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    list_options: tool_files.Options,
) !Result {
    const listing = try listCandidates(scratch, arena, workspace_root, absolute_root, ignored_names, include, list_options);
    var matches: std.ArrayList(Match) = .empty;
    errdefer matches.deinit(arena);
    var stats = CandidateStats.fromListing(listing);
    const truncated_reason = try scanCandidateList(scratch, arena, workspace_root, absolute_root, listing.files, pattern, case_insensitive, include, list_options.cancel, &matches, &stats.incomplete);
    return finishMatches(arena, &matches, truncated_reason, stats);
}

fn collectDirectoryFilesWithOptions(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    list_options: tool_files.Options,
) !FilesResult {
    const listing = try listCandidates(scratch, arena, workspace_root, absolute_root, ignored_names, include, list_options);
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(arena);
    var stats = CandidateStats.fromListing(listing);
    const truncated_reason = try scanCandidateFiles(scratch, arena, workspace_root, absolute_root, listing.files, pattern, case_insensitive, include, list_options.cancel, &files, &stats.incomplete);
    return finishFiles(arena, &files, truncated_reason, stats);
}

fn countDirectoryMatchesWithOptions(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    list_options: tool_files.Options,
) !CountResult {
    const listing = try listCandidates(scratch, arena, workspace_root, absolute_root, ignored_names, include, list_options);
    var stats = CandidateStats.fromListing(listing);
    var count_result: CountResult = .{ .candidate_cap = listing.candidate_cap };
    try countCandidateList(scratch, workspace_root, absolute_root, listing.files, pattern, case_insensitive, include, list_options.cancel, &count_result, &stats.incomplete);
    return finishCount(count_result, stats);
}

fn listCandidates(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    absolute_root: []const u8,
    ignored_names: []const []const u8,
    include: ?glob_pattern.Pattern,
    list_options: tool_files.Options,
) !tool_files.Listing {
    var options = list_options;
    options.skipped_names = ignored_names;
    options.include_hidden_in_repository = true;
    if (options.file_filter == null) {
        if (include) |*pattern| options.file_filter = tool_files.patternFilter(pattern);
    }
    if (options.max_depth == null) {
        options.max_depth = if (include) |pattern| pattern.maxDepth() else null;
    }
    return tool_files.list(scratch, arena, workspace_root, absolute_root, options);
}

/// Collects literal line matches from a single regular-file root.
pub fn collectRegularFileRoot(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
) !Result {
    if (cancellationRequested(cancel)) return error.Cancelled;
    var matches: std.ArrayList(Match) = .empty;
    errdefer matches.deinit(arena);

    if (!try fileRootIncluded(arena, workspace_root, absolute_path, include)) {
        return finishMatches(arena, &matches, null, .{
            .cap = tool_files.default_candidate_cap,
        });
    }

    const file = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow);
    defer file.close(io_mod.getIo());
    var buffers: ScanBuffers = undefined;
    buffers.init();
    defer buffers.deinit(arena);
    const truncated_reason = try scanFileAt(arena, absolute_path, file, pattern, case_insensitive, cancel, &buffers, &matches);

    return finishMatches(arena, &matches, truncated_reason, .{
        .count = 1,
        .cap = tool_files.default_candidate_cap,
    });
}

/// Checks whether a single regular-file root contains at least one literal match.
pub fn collectRegularFileRootMatch(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
) !FilesResult {
    if (cancellationRequested(cancel)) return error.Cancelled;
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(arena);

    if (!try fileRootIncluded(arena, workspace_root, absolute_path, include)) {
        return finishFiles(arena, &files, null, .{
            .cap = tool_files.default_candidate_cap,
        });
    }

    const file = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow);
    defer file.close(io_mod.getIo());
    var buffers: ScanBuffers = undefined;
    buffers.init();
    defer buffers.deinit(arena);
    if (try fileHasMatchAt(arena, absolute_path, file, pattern, case_insensitive, cancel, &buffers)) {
        try files.append(arena, try arena.dupe(u8, absolute_path));
    }

    return finishFiles(arena, &files, null, .{
        .count = 1,
        .cap = tool_files.default_candidate_cap,
    });
}

/// Counts literal line matches from a single regular-file root.
pub fn countRegularFileRoot(
    arena: Allocator,
    workspace_root: []const u8,
    absolute_path: []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
) !CountResult {
    if (cancellationRequested(cancel)) return error.Cancelled;
    if (!try fileRootIncluded(arena, workspace_root, absolute_path, include)) {
        return finishCount(.{}, .{ .cap = tool_files.default_candidate_cap });
    }

    const file = try io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), absolute_path, .follow);
    defer file.close(io_mod.getIo());
    var buffers: ScanBuffers = undefined;
    buffers.init();
    defer buffers.deinit(arena);
    const file_count = try countFileAt(arena, absolute_path, file, pattern, case_insensitive, cancel, &buffers);
    return finishCount(.{
        .matching_lines = file_count.matching_lines,
        .matching_files = if (file_count.matching_lines > 0) 1 else 0,
    }, .{
        .count = 1,
        .cap = tool_files.default_candidate_cap,
    });
}

/// Whether a file named as the search root passes `include`. A pattern with
/// a slash matches the file's path relative to the workspace, as it would in
/// a search of the whole workspace; one without matches the base name.
fn fileRootIncluded(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8, include: ?glob_pattern.Pattern) Allocator.Error!bool {
    const include_pattern = include orelse return true;
    if (!include_pattern.has_path_separator) return include_pattern.matchesBasename(std.Io.Dir.path.basename(absolute_path));
    return include_pattern.matchesPath(try pathing.workspaceRelativePath(arena, workspace_root, absolute_path));
}

const CandidateStats = struct {
    count: usize = 0,
    cap: usize = tool_files.default_candidate_cap,
    incomplete: bool = false,
    cap_reached: bool = false,
    visit_limit_reached: bool = false,
    skipped_overlong: usize = 0,
    skipped_by_name: tool_files.SkippedByName = .{},

    fn fromListing(listing: tool_files.Listing) CandidateStats {
        return .{
            .count = listing.files.len,
            .cap = listing.candidate_cap,
            .incomplete = listing.incomplete,
            .cap_reached = listing.cap_reached,
            .visit_limit_reached = listing.visit_limit_reached,
            .skipped_overlong = listing.skipped_overlong,
            .skipped_by_name = listing.skipped_by_name,
        };
    }
};

fn finishMatches(arena: Allocator, matches: *std.ArrayList(Match), truncated_reason: ?TruncatedReason, stats: CandidateStats) !Result {
    return .{
        .matches = try matches.toOwnedSlice(arena),
        .truncated_reason = truncated_reason,
        .candidate_count = stats.count,
        .candidate_cap = stats.cap,
        .candidate_incomplete = stats.incomplete,
        .candidate_cap_reached = stats.cap_reached,
        .candidate_visit_limit_reached = stats.visit_limit_reached,
        .skipped_overlong = stats.skipped_overlong,
        .skipped_by_name = stats.skipped_by_name,
    };
}

fn finishFiles(arena: Allocator, files: *std.ArrayList([]const u8), truncated_reason: ?TruncatedReason, stats: CandidateStats) !FilesResult {
    return .{
        .files = try files.toOwnedSlice(arena),
        .truncated_reason = truncated_reason,
        .candidate_count = stats.count,
        .candidate_cap = stats.cap,
        .candidate_incomplete = stats.incomplete,
        .candidate_cap_reached = stats.cap_reached,
        .candidate_visit_limit_reached = stats.visit_limit_reached,
        .skipped_overlong = stats.skipped_overlong,
        .skipped_by_name = stats.skipped_by_name,
    };
}

fn finishCount(result: CountResult, stats: CandidateStats) CountResult {
    var out = result;
    out.candidate_count = stats.count;
    out.candidate_cap = stats.cap;
    out.candidate_incomplete = stats.incomplete;
    out.candidate_cap_reached = stats.cap_reached;
    out.candidate_visit_limit_reached = stats.visit_limit_reached;
    out.skipped_overlong += stats.skipped_overlong;
    out.skipped_by_name = stats.skipped_by_name;
    return out;
}

fn candidateKind(absolute_path: []const u8) !std.Io.File.Kind {
    const stat = try std.Io.Dir.cwd().statFile(io_mod.getIo(), absolute_path, .{ .follow_symlinks = false });
    return stat.kind;
}

const OpenedCandidate = struct {
    display_path: []const u8,
    /// The caller closes the file.
    file: std.Io.File,
};

fn openCandidateFile(
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidate: []const u8,
    absolute_match_buf: []u8,
) Allocator.Error!?OpenedCandidate {
    const absolute_match = joinAbsolutePathScratch(absolute_match_buf, provider_root, candidate) catch |err| {
        debug_trace.logf("core", "grep_files scan skipped root={s} path={s} err={t}", .{ provider_root, candidate, err });
        return null;
    };
    const file = (try openCandidateAt(arena, workspace_root, absolute_match)) orelse return null;
    return .{ .display_path = absolute_match, .file = file };
}

fn openCandidateAt(arena: Allocator, workspace_root: []const u8, absolute_match: []const u8) Allocator.Error!?std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        const entry_kind = candidateKind(absolute_match) catch |err| {
            logScanSkipped(absolute_match, err);
            return null;
        };
        if (entry_kind != .file and entry_kind != .sym_link) return null;
        return openResolvedCandidate(arena, workspace_root, absolute_match, entry_kind);
    }
    return openNoFollowCandidate(arena, workspace_root, absolute_match);
}

fn openNoFollowCandidate(arena: Allocator, workspace_root: []const u8, absolute_match: []const u8) Allocator.Error!?std.Io.File {
    // O_NONBLOCK keeps the open from waiting on a FIFO, and reads of a regular file ignore it.
    var flags: std.posix.O = .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOFOLLOW = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = io_mod.openat(std.Io.Dir.cwd().handle, absolute_match, flags, 0) catch |err| {
        if (err == error.SymLinkLoop) return openResolvedCandidate(arena, workspace_root, absolute_match, .sym_link);
        logScanSkipped(absolute_match, err);
        return null;
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    const stat = file.stat(io_mod.getIo()) catch |err| {
        file.close(io_mod.getIo());
        logScanSkipped(absolute_match, err);
        return null;
    };
    if (stat.kind != .file) {
        file.close(io_mod.getIo());
        return null;
    }
    return file;
}

/// Resolves a listed entry to the path it reads, then opens that path.
fn openResolvedCandidate(arena: Allocator, workspace_root: []const u8, absolute_match: []const u8, entry_kind: std.Io.File.Kind) Allocator.Error!?std.Io.File {
    const read_path = resolveDirectoryEntryTarget(arena, workspace_root, absolute_match, entry_kind) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        logScanSkipped(absolute_match, err);
        return null;
    } orelse return null;
    const file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), read_path, .follow) catch |err| {
        logScanSkipped(absolute_match, err);
        return null;
    };
    return file;
}

fn logScanSkipped(absolute_path: []const u8, err: anyerror) void {
    debug_trace.logf("core", "grep_files scan skipped path={s} err={t}", .{ absolute_path, err });
}

/// Files per unit of parallel work. Workers take batches in candidate order.
const batch_files: usize = 16;
/// Fewer selected files than this are scanned on the calling thread.
const parallel_min_files: usize = 64;
const max_scan_workers: usize = 8;

const ScanMode = enum { matches, files_with_matches, count };

/// One selected candidate's outcome, written only by the worker that owns its
/// batch and read only after every worker has joined.
const FileOutcome = struct {
    matches: []const Match = &.{},
    matched: bool = false,
    matching_lines: usize = 0,
    dataless: bool = false,
};

/// Shared state of one parallel content scan. Merging in candidate order makes
/// the output identical to a single-threaded scan, including where the
/// collection cap truncates it. Batches are handed out in candidate order, so
/// once finished batches hold the cap, no batch that has not started can
/// reach the merged result.
const ParallelScan = struct {
    workspace_root: []const u8,
    provider_root: []const u8,
    files: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    mode: ScanMode,
    cancel: ?*const std.atomic.Value(bool) = null,
    outcomes: []FileOutcome,
    /// Candidate resolution and per-file matches, one arena per worker over
    /// the thread-safe scratch allocator. Threads never share an arena: a
    /// shared `std.heap.ArenaAllocator` can hand one thread bytes that another
    /// thread's in-place resize read, with nothing ordering the two.
    worker_arenas: [max_scan_workers]std.heap.ArenaAllocator,
    next_batch: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    /// Guarded by `mutex`: the matches every finished batch holds, and the
    /// first file of the earliest batch that ran out of memory.
    done_matches: usize = 0,
    out_of_memory_from: ?usize = null,
    caller_policy: ?i32 = null,

    /// Frees every worker's matches. Call after the merge.
    fn deinit(self: *ParallelScan) void {
        for (&self.worker_arenas) |*worker_arena| worker_arena.deinit();
    }

    fn canceled(self: *const ParallelScan) bool {
        return cancellationRequested(self.cancel);
    }

    fn run(self: *ParallelScan, worker: usize) void {
        const policy = io_mod.dataless_policy.adopt(self.caller_policy);
        defer policy.restore();
        const work = self.worker_arenas[worker].allocator();
        var buffers: ScanBuffers = undefined;
        buffers.init();
        defer buffers.deinit(work);
        while (!self.stop.load(.acquire)) {
            if (self.canceled()) return;
            const batch = self.next_batch.fetchAdd(1, .monotonic);
            const first = batch * batch_files;
            if (first >= self.files.len) return;
            const last = @min(first + batch_files, self.files.len);
            for (first..last) |index| {
                if (self.canceled()) return;
                self.scanOne(work, &buffers, index) catch |err| switch (err) {
                    error.Cancelled => return,
                    error.OutOfMemory => {
                        self.mutex.lockUncancelable(io_mod.getIo());
                        self.out_of_memory_from = @min(self.out_of_memory_from orelse first, first);
                        self.mutex.unlock(io_mod.getIo());
                        self.stop.store(true, .release);
                        return;
                    },
                };
            }
            self.finishBatch(first, last);
        }
    }

    fn scanOne(self: *ParallelScan, work: Allocator, buffers: *ScanBuffers, index: usize) (Allocator.Error || error{Cancelled})!void {
        if (self.canceled()) return error.Cancelled;
        var absolute_match_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const candidate = try openCandidateFile(work, self.workspace_root, self.provider_root, self.files[index], absolute_match_buf[0..]) orelse return;
        defer candidate.file.close(io_mod.getIo());
        switch (self.mode) {
            .matches => {
                var local: std.ArrayList(Match) = .empty;
                _ = scanFileAt(work, candidate.display_path, candidate.file, self.pattern, self.case_insensitive, self.cancel, buffers, &local) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.Cancelled) return error.Cancelled;
                    if (io_mod.dataless_policy.handleIsDataless(candidate.file)) self.outcomes[index].dataless = true;
                    logScanSkipped(candidate.display_path, err);
                    return;
                };
                self.outcomes[index] = .{ .matches = local.items };
            },
            .files_with_matches => {
                const matched = fileHasMatchAt(work, candidate.display_path, candidate.file, self.pattern, self.case_insensitive, self.cancel, buffers) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.Cancelled) return error.Cancelled;
                    if (io_mod.dataless_policy.handleIsDataless(candidate.file)) self.outcomes[index].dataless = true;
                    logScanSkipped(candidate.display_path, err);
                    return;
                };
                self.outcomes[index] = .{ .matched = matched };
            },
            .count => {
                const file_count = countFileAt(work, candidate.display_path, candidate.file, self.pattern, self.case_insensitive, self.cancel, buffers) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.Cancelled) return error.Cancelled;
                    if (io_mod.dataless_policy.handleIsDataless(candidate.file)) self.outcomes[index].dataless = true;
                    logScanSkipped(candidate.display_path, err);
                    return;
                };
                self.outcomes[index] = .{ .matching_lines = file_count.matching_lines };
            },
        }
    }

    /// Every finished batch came before any batch not yet started, so once
    /// they hold the collection cap the remaining work stops. Matches past the
    /// cut are never buffered beyond the batches already running.
    fn finishBatch(self: *ParallelScan, first: usize, last: usize) void {
        const cap: ?usize = switch (self.mode) {
            .matches => collection_cap,
            .files_with_matches => file_collection_cap,
            .count => null,
        };
        const limit = cap orelse return;
        var batch_matches: usize = 0;
        for (self.outcomes[first..last]) |outcome| {
            batch_matches += switch (self.mode) {
                .matches => outcome.matches.len,
                .files_with_matches => @intFromBool(outcome.matched),
                .count => unreachable,
            };
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.done_matches += batch_matches;
        if (self.done_matches >= limit) self.stop.store(true, .release);
    }

    fn hasDatalessSkipped(self: *const ParallelScan) bool {
        for (self.outcomes) |outcome| if (outcome.dataless) return true;
        return false;
    }
};

/// Keeps a skipped cloud file in the incomplete note, and lets a cancel raised
/// during the scan win over the partial result.
fn finishParallelScan(scan: *const ParallelScan, incomplete: *bool) !void {
    if (scan.hasDatalessSkipped()) incomplete.* = true;
    if (scan.canceled()) return error.Cancelled;
}

fn workerCount(files: usize) usize {
    if (builtin.single_threaded or files < parallel_min_files) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(1, @min(@min(max_scan_workers, cpus), std.math.divCeil(usize, files, batch_files) catch 1));
}

/// Scans `files` with up to `max_scan_workers` threads, the calling thread
/// included. A helper that cannot start leaves its share to the others. Running
/// out of memory is recorded in `out_of_memory_from` for the caller to judge.
fn runParallelScan(scan: *ParallelScan) void {
    scan.caller_policy = io_mod.dataless_policy.threadValue();
    const helpers = workerCount(scan.files.len) - 1;
    var threads: [max_scan_workers]std.Thread = undefined;
    var started: usize = 0;
    if (!builtin.single_threaded) {
        while (started < helpers) : (started += 1) {
            threads[started] = std.Thread.spawn(.{}, ParallelScan.run, .{ scan, started + 1 }) catch break;
        }
    }
    scan.run(0);
    for (threads[0..started]) |thread| thread.join();
}

fn selectCandidates(work: Allocator, candidates: []const []const u8, include: ?glob_pattern.Pattern) ![]const []const u8 {
    const include_pattern = include orelse return candidates;
    var selected: std.ArrayList([]const u8) = .empty;
    for (candidates) |candidate| {
        if (include_pattern.matchesPath(candidate)) try selected.append(work, candidate);
    }
    return selected.toOwnedSlice(work);
}

/// `work` holds the outcomes and is used only by the calling thread. `scratch`
/// must be thread-safe; it backs each worker's arena. The caller calls `deinit`
/// once it has merged the outcomes.
fn initParallelScan(
    work: Allocator,
    scratch: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    files: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    mode: ScanMode,
    cancel: ?*const std.atomic.Value(bool),
) !ParallelScan {
    const outcomes = try work.alloc(FileOutcome, files.len);
    @memset(outcomes, .{});
    return .{
        .worker_arenas = @splat(std.heap.ArenaAllocator.init(scratch)),
        .workspace_root = workspace_root,
        .provider_root = provider_root,
        .files = files,
        .pattern = pattern,
        .case_insensitive = case_insensitive,
        .mode = mode,
        .cancel = cancel,
        .outcomes = outcomes,
    };
}

fn scanCandidateList(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
    matches: *std.ArrayList(Match),
    incomplete: *bool,
) !?TruncatedReason {
    if (cancellationRequested(cancel)) return error.Cancelled;
    var work_state = std.heap.ArenaAllocator.init(scratch);
    defer work_state.deinit();
    const work = work_state.allocator();
    const files = try selectCandidates(work, candidates, include);
    var scan = try initParallelScan(work, scratch, workspace_root, provider_root, files, pattern, case_insensitive, .matches, cancel);
    defer scan.deinit();
    runParallelScan(&scan);
    try finishParallelScan(&scan, incomplete);
    return mergeMatches(arena, &scan, matches);
}

/// Appends the scanned matches in candidate order up to the collection cap.
/// Running out of memory fails the search only when the cut is not reached
/// before the file where it happened.
fn mergeMatches(arena: Allocator, scan: *const ParallelScan, matches: *std.ArrayList(Match)) (Allocator.Error || error{Cancelled})!?TruncatedReason {
    for (scan.outcomes, 0..) |outcome, index| {
        if (scan.canceled()) return error.Cancelled;
        if (scan.out_of_memory_from) |from| if (index >= from) return error.OutOfMemory;
        var retained_path: ?[]const u8 = null;
        for (outcome.matches) |match| {
            if (matches.items.len >= collection_cap) return .collection_cap;
            try appendMatch(arena, matches, &retained_path, match.absolute_path, match.line_number, match.line);
            if (matches.items.len >= collection_cap) return .collection_cap;
        }
    }
    return null;
}

fn scanCandidateFiles(
    scratch: Allocator,
    arena: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
    files: *std.ArrayList([]const u8),
    incomplete: *bool,
) !?TruncatedReason {
    if (cancellationRequested(cancel)) return error.Cancelled;
    var work_state = std.heap.ArenaAllocator.init(scratch);
    defer work_state.deinit();
    const work = work_state.allocator();
    const selected = try selectCandidates(work, candidates, include);
    var scan = try initParallelScan(work, scratch, workspace_root, provider_root, selected, pattern, case_insensitive, .files_with_matches, cancel);
    defer scan.deinit();
    runParallelScan(&scan);
    try finishParallelScan(&scan, incomplete);
    return mergeFiles(arena, &scan, files);
}

/// Appends matching file paths in candidate order up to `file_collection_cap`.
/// Running out of memory fails the search only when the cut is not reached
/// before the file where it happened.
fn mergeFiles(arena: Allocator, scan: *const ParallelScan, files: *std.ArrayList([]const u8)) (Allocator.Error || error{Cancelled})!?TruncatedReason {
    for (scan.outcomes, 0..) |outcome, index| {
        if (scan.canceled()) return error.Cancelled;
        if (scan.out_of_memory_from) |from| if (index >= from) return error.OutOfMemory;
        if (!outcome.matched) continue;
        if (files.items.len >= file_collection_cap) return .file_collection_cap;
        const absolute = try std.Io.Dir.path.join(arena, &.{ scan.provider_root, scan.files[index] });
        try files.append(arena, absolute);
        if (files.items.len >= file_collection_cap) return .file_collection_cap;
    }
    return null;
}

fn countCandidateList(
    scratch: Allocator,
    workspace_root: []const u8,
    provider_root: []const u8,
    candidates: []const []const u8,
    pattern: []const u8,
    case_insensitive: bool,
    include: ?glob_pattern.Pattern,
    cancel: ?*const std.atomic.Value(bool),
    count_result: *CountResult,
    incomplete: *bool,
) !void {
    if (cancellationRequested(cancel)) return error.Cancelled;
    var work_state = std.heap.ArenaAllocator.init(scratch);
    defer work_state.deinit();
    const work = work_state.allocator();
    const files = try selectCandidates(work, candidates, include);
    var scan = try initParallelScan(work, scratch, workspace_root, provider_root, files, pattern, case_insensitive, .count, cancel);
    defer scan.deinit();
    runParallelScan(&scan);
    if (scan.canceled()) return error.Cancelled;
    // A count needs every file.
    if (scan.out_of_memory_from != null) return error.OutOfMemory;
    if (scan.hasDatalessSkipped()) incomplete.* = true;
    for (scan.outcomes) |outcome| {
        if (scan.canceled()) return error.Cancelled;
        if (outcome.matching_lines == 0) continue;
        count_result.matching_files += 1;
        count_result.matching_lines += outcome.matching_lines;
    }
}

const FileCount = struct {
    matching_lines: usize = 0,
};

fn joinAbsolutePathScratch(buffer: []u8, absolute_root: []const u8, entry_path: []const u8) ![]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(buffer);
    return std.Io.Dir.path.join(fba.allocator(), &.{ absolute_root, entry_path }) catch |err| switch (err) {
        error.OutOfMemory => error.NameTooLong,
    };
}

fn resolveDirectoryEntryTarget(arena: Allocator, workspace_root: []const u8, absolute_path: []const u8, entry_kind: std.Io.File.Kind) !?[]const u8 {
    const resolved = try io_mod.realpathAlloc(arena, absolute_path);
    if (entry_kind == .sym_link and !pathing.pathInside(workspace_root, resolved)) {
        debug_trace.logf("core", "grep_files skipped external symlink target path={s} target={s}", .{ absolute_path, resolved });
        return null;
    }
    return resolved;
}

/// Returns whether `file` is model-safe text containing at least one matching
/// line, scanning through EOF so later binary bytes still skip it.
fn fileHasMatchAt(
    scratch: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    cancel: ?*const std.atomic.Value(bool),
    buffers: *ScanBuffers,
) !bool {
    var finder: struct {
        matched: bool = false,

        pub fn line(self: *@This(), number: usize, text: []const u8) Allocator.Error!bool {
            _ = number;
            _ = text;
            self.matched = true;
            return false;
        }
    } = .{};
    return switch (try scanLines(scratch, display_path, file, pattern, case_insensitive, cancel, buffers, &finder)) {
        .done, .stopped => finder.matched,
        .not_text => false,
    };
}

/// `scratch` holds the window for matching across the pieces of a line
/// longer than `chunk_bytes`, and only when such a line appears.
fn countFileAt(
    scratch: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    cancel: ?*const std.atomic.Value(bool),
    buffers: *ScanBuffers,
) !FileCount {
    var counter: struct {
        matching_lines: usize = 0,

        pub fn line(self: *@This(), number: usize, text: []const u8) Allocator.Error!bool {
            _ = number;
            _ = text;
            self.matching_lines += 1;
            return false;
        }
    } = .{};
    return switch (try scanLines(scratch, display_path, file, pattern, case_insensitive, cancel, buffers, &counter)) {
        .done, .stopped => .{ .matching_lines = counter.matching_lines },
        .not_text => .{},
    };
}

fn scanFileAt(
    arena: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    cancel: ?*const std.atomic.Value(bool),
    buffers: *ScanBuffers,
    matches: *std.ArrayList(Match),
) !?TruncatedReason {
    var collector: struct {
        arena: Allocator,
        matches: *std.ArrayList(Match),
        display_path: []const u8,
        retained_path: ?[]const u8 = null,

        pub fn line(self: *@This(), number: usize, text: []const u8) Allocator.Error!bool {
            try appendMatch(self.arena, self.matches, &self.retained_path, self.display_path, number, text);
            return self.matches.items.len >= collection_cap;
        }
    } = .{ .arena = arena, .matches = matches, .display_path = display_path };
    const first = matches.items.len;
    return switch (try scanLines(arena, display_path, file, pattern, case_insensitive, cancel, buffers, &collector)) {
        .done => null,
        .stopped => .collection_cap,
        .not_text => {
            // The whole file is skipped, so drop the lines already taken from it.
            matches.shrinkRetainingCapacity(first);
            return null;
        },
    };
}

const ScanEnd = enum { done, stopped, not_text };

const FillResult = enum { whole_file, more };

/// Buffers `file_reader` until its buffer is full or the file ends.
fn fillChunk(file_reader: *std.Io.File.Reader) !FillResult {
    const reader = &file_reader.interface;
    while (reader.bufferedLen() < reader.buffer.len) {
        reader.fillMore() catch |err| switch (err) {
            error.EndOfStream => return .whole_file,
            error.ReadFailed => return file_reader.err.?,
        };
    }
    return .more;
}

/// Streams the open regular file `file` with one `chunk_bytes` buffer,
/// whatever its size, and calls `sink.line(number, text)` for each line that
/// contains `pattern`; `sink.line` returns true to stop. Lines are split at
/// '\n' as `std.mem.splitScalar` splits a whole file, so the text after the
/// last newline is a final line, even when empty. A NUL byte or invalid UTF-8
/// anywhere ends the scan as `.not_text`.
fn scanLines(
    scratch: Allocator,
    display_path: []const u8,
    file: std.Io.File,
    pattern: []const u8,
    case_insensitive: bool,
    cancel: ?*const std.atomic.Value(bool),
    buffers: *ScanBuffers,
    sink: anytype,
) !ScanEnd {
    if (cancellationRequested(cancel)) return error.Cancelled;
    // A file that ends inside a long line leaves that state set, so each file starts clean.
    buffers.long.reset();
    var file_reader = file.reader(io_mod.getIo(), &buffers.read);
    const reader = &file_reader.interface;
    // A file with no match gives no output, text or not, so skipping its text check is safe.
    const filled = try fillChunk(&file_reader);
    if (cancellationRequested(cancel)) return error.Cancelled;
    if (filled == .whole_file and !lineMatchesPattern(reader.buffered(), pattern, case_insensitive)) return .done;
    const long = &buffers.long;

    var number: usize = 1;
    while (true) {
        if (cancellationRequested(cancel)) return error.Cancelled;
        const line: []const u8, const last = if (reader.peekDelimiterInclusive('\n')) |with_newline|
            .{ with_newline[0 .. with_newline.len - 1], false }
        else |err| switch (err) {
            error.EndOfStream => .{ reader.buffered(), true },
            error.StreamTooLong => {
                // The line is longer than the buffer. Take what is buffered,
                // up to the last whole UTF-8 sequence, and keep reading it.
                const buffered = reader.buffered();
                const piece = buffered[0 .. buffered.len - text_utils.incompleteUtf8Tail(buffered)];
                if (!isLineText(display_path, piece)) return .not_text;
                try long.add(scratch, piece, pattern, case_insensitive);
                reader.toss(piece.len);
                continue;
            },
            error.ReadFailed => return file_reader.err.?,
        };
        if (!isLineText(display_path, line)) return .not_text;
        const matched, const text = if (long.len == 0)
            .{ lineMatchesPattern(line, pattern, case_insensitive), line }
        else blk: {
            try long.add(scratch, line, pattern, case_insensitive);
            break :blk .{ long.matched, long.kept() };
        };
        if (matched and try sink.line(number, text)) return .stopped;
        if (last) return .done;
        long.reset();
        reader.toss(line.len + 1);
        number += 1;
    }
}

/// A line longer than `chunk_bytes`, matched piece by piece.
const LongLine = struct {
    /// Bytes seen so far.
    len: usize = 0,
    matched: bool = false,
    /// The first `chunk_bytes` bytes plus one, allocated lazily only when a
    /// line actually exceeds `chunk_bytes`. Owned by `scratch`.
    head: []u8 = &.{},
    head_len: usize = 0,
    /// The last `pattern.len - 1` bytes seen, followed by room for as many
    /// from the next piece, so a match across two pieces is found.
    window: []u8 = &.{},
    carry_len: usize = 0,

    fn deinit(self: *LongLine, scratch: Allocator) void {
        scratch.free(self.head);
        scratch.free(self.window);
    }

    fn reset(self: *LongLine) void {
        self.len = 0;
        self.matched = false;
        self.head_len = 0;
        self.carry_len = 0;
    }

    fn kept(self: *const LongLine) []const u8 {
        return self.head[0..self.head_len];
    }

    fn add(self: *LongLine, scratch: Allocator, piece: []const u8, pattern: []const u8, case_insensitive: bool) Allocator.Error!void {
        if (self.head.len == 0) self.head = try scratch.alloc(u8, chunk_bytes + 1);
        const take = @min(piece.len, self.head.len - self.head_len);
        @memcpy(self.head[self.head_len..][0..take], piece[0..take]);
        self.head_len += take;
        self.len += piece.len;
        if (self.matched) return;
        if (lineMatchesPattern(piece, pattern, case_insensitive)) {
            self.matched = true;
            return;
        }
        // A pattern of one byte or less cannot span two pieces.
        if (pattern.len <= 1) return;
        const carry_cap = pattern.len - 1;
        if (self.window.len == 0) self.window = try scratch.alloc(u8, 2 * carry_cap);
        const prefix = piece[0..@min(piece.len, carry_cap)];
        @memcpy(self.window[self.carry_len..][0..prefix.len], prefix);
        if (lineMatchesPattern(self.window[0 .. self.carry_len + prefix.len], pattern, case_insensitive)) {
            self.matched = true;
            return;
        }
        // Carry the last `carry_cap` bytes of the line so far.
        if (piece.len >= carry_cap) {
            @memcpy(self.window[0..carry_cap], piece[piece.len - carry_cap ..]);
            self.carry_len = carry_cap;
        } else {
            const total = self.carry_len + piece.len;
            const keep = @min(total, carry_cap);
            @memmove(self.window[0..keep], self.window[total - keep .. total]);
            self.carry_len = keep;
        }
    }
};

/// One worker's scan buffers, reused for every file it scans. Initialized via
/// `init` so Zig does not materialize or copy a 64 KiB struct literal on start.
const ScanBuffers = struct {
    read: [chunk_bytes]u8,
    long: LongLine,

    fn init(self: *ScanBuffers) void {
        self.long = .{};
    }

    /// Frees the buffers that `long` allocated from `scratch`, the allocator the scans used.
    fn deinit(self: *ScanBuffers, scratch: Allocator) void {
        self.long.deinit(scratch);
    }
};

fn isLineText(display_path: []const u8, line: []const u8) bool {
    if (text_utils.isModelSafeText(line)) return true;
    debug_trace.logf("core", "grep_files skipped non-text file path={s} reason={s}", .{ display_path, modelUnsafeReason(line) });
    return false;
}

fn appendMatch(
    arena: Allocator,
    matches: *std.ArrayList(Match),
    retained_path: *?[]const u8,
    absolute_path: []const u8,
    line_number: usize,
    line: []const u8,
) !void {
    try matches.ensureUnusedCapacity(arena, 1);
    const path = retained_path.* orelse path: {
        const owned_path = try arena.dupe(u8, absolute_path);
        retained_path.* = owned_path;
        break :path owned_path;
    };
    const owned_line = try arena.dupe(u8, line);
    matches.appendAssumeCapacity(.{
        .absolute_path = path,
        .line_number = line_number,
        .line = owned_line,
    });
}

fn modelUnsafeReason(content: []const u8) []const u8 {
    if (std.mem.findScalar(u8, content, 0) != null) return "contains_nul";
    if (!std.unicode.utf8ValidateSlice(content)) return "invalid_utf8";
    return "not_model_safe";
}

fn lineMatchesPattern(line: []const u8, pattern: []const u8, case_insensitive: bool) bool {
    return if (case_insensitive)
        text_utils.containsIgnoreCase(line, pattern)
    else
        std.mem.find(u8, line, pattern) != null;
}

fn writeTempFile(alloc: Allocator, tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) ![]u8 {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, sub_path);
}

fn workspaceRoot(alloc: Allocator, tmp: std.testing.TmpDir) ![]u8 {
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
}

fn createBrokenSymlinkOrSkip(tmp: *std.testing.TmpDir, target_path: []const u8, link_path: []const u8) !void {
    tmp.dir.symLink(std.testing.io, target_path, link_path, .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) return error.SkipZigTest;
        return err;
    };
}

fn createSymlinkOrSkip(tmp: *std.testing.TmpDir, target_path: []const u8, link_path: []const u8) !void {
    tmp.dir.symLink(std.testing.io, target_path, link_path, .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) return error.SkipZigTest;
        return err;
    };
}

fn contentWithPrefix(alloc: Allocator, len: usize, prefix: []const u8) ![]u8 {
    const content = try alloc.alloc(u8, len);
    @memset(content, 'x');
    const prefix_len = @min(prefix.len, content.len);
    @memcpy(content[0..prefix_len], prefix[0..prefix_len]);
    return content;
}

fn readTrace(alloc: Allocator, trace_path: []const u8) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(io_mod.getIo());
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    return reader.interface.allocRemaining(alloc, std.Io.Limit.limited(4096));
}

test "grep search preserves explicitly requested ignored directory roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const ignored = try writeTempFile(alloc, &tmp, "node_modules/pkg/ignored.txt", "needle ignored\n");
    defer alloc.free(ignored);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, try io_mod.dirRealpathAlloc(arena_state.allocator(), tmp.dir, "node_modules/pkg"), "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "node_modules/pkg/ignored.txt"));
    try std.testing.expectEqualStrings("needle ignored", result.matches[0].line);
}

test "grep search preserves explicitly requested ignored file roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const ignored = try writeTempFile(alloc, &tmp, "node_modules/pkg/ignored.txt", "needle ignored\n");
    defer alloc.free(ignored);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, ignored, "needle", false, null, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "node_modules/pkg/ignored.txt"));
    try std.testing.expectEqualStrings("needle ignored", result.matches[0].line);
}

test "grep search returns Cancelled when the cancel flag is raised" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file = try writeTempFile(alloc, &tmp, "corpus/needle.txt", "needle\n");
    defer alloc.free(file);

    var cancel = std.atomic.Value(bool).init(true);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try std.testing.expectError(error.Cancelled, collectRegularFileRoot(arena_state.allocator(), workspace, file, "needle", false, null, &cancel));
    try std.testing.expectError(error.Cancelled, collectDirectoryMatchesWithOptions(alloc, arena_state.allocator(), workspace, workspace, "needle", false, tool_files.default_skipped_names, null, .{ .cancel = &cancel }));
}

test "a skipped cloud file marks incomplete, and a cancel raised after it wins" {
    var flag = std.atomic.Value(bool).init(false);
    var outcomes = [_]FileOutcome{.{ .dataless = true }};
    var scan: ParallelScan = undefined;
    scan.outcomes = &outcomes;
    scan.cancel = &flag;
    var incomplete = false;
    try finishParallelScan(&scan, &incomplete);
    try std.testing.expect(incomplete);
    flag.store(true, .release);
    incomplete = false;
    try std.testing.expectError(error.Cancelled, finishParallelScan(&scan, &incomplete));
    try std.testing.expect(incomplete);
}

test "grep search does not ignore workspace because ignored name is outside workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTempFile(alloc, &tmp, "build/workspace/src/file.txt", "needle kept\n");
    defer alloc.free(path);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "build/workspace");
    defer alloc.free(workspace);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "src/file.txt"));
}

test "grep search falls back to Zig scanner outside git repositories" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file_path = try writeTempFile(alloc, &tmp, "src/main.zig", "needle fallback\n");
    defer alloc.free(file_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "src/main.zig"));
    try std.testing.expectEqualStrings("needle fallback", result.matches[0].line);
}

test "grep search scans untracked files after git grep tracked backend" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    try runGitForTest(alloc, workspace, &.{"init"});
    const tracked = try writeTempFile(alloc, &tmp, "tracked.txt", "no match\n");
    defer alloc.free(tracked);
    try runGitForTest(alloc, workspace, &.{ "add", "tracked.txt" });
    const untracked = try writeTempFile(alloc, &tmp, "untracked.txt", "needle untracked\n");
    defer alloc.free(untracked);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "untracked.txt"));
    try std.testing.expectEqualStrings("needle untracked", result.matches[0].line);
}

test "grep search git grep backend skips files with unsafe bytes outside matched line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    try runGitForTest(alloc, workspace, &.{"init"});
    const unsafe = try writeTempFile(alloc, &tmp, "unsafe.txt", "needle safe\ninvalid \xff bytes\n");
    defer alloc.free(unsafe);
    try runGitForTest(alloc, workspace, &.{ "add", "unsafe.txt" });

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 0), result.matches.len);
}

test "grep search logs skipped non-model-safe files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const binary = try writeTempFile(alloc, &tmp, "binary.txt", "needle\x00binary\n");
    defer alloc.free(binary);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, binary, "needle", false, null, null);
    try std.testing.expectEqual(@as(usize, 0), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);

    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped non-text file path=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "binary.txt") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=contains_nul") != null);
}

test "grep search logs skipped per-file scan errors during directory traversal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const good = try writeTempFile(alloc, &tmp, "good.txt", "needle good\n");
    defer alloc.free(good);
    try createBrokenSymlinkOrSkip(&tmp, "missing-target.txt", "broken.txt");
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var pattern = try glob_pattern.Pattern.compile(alloc, "*.txt");
    defer pattern.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, pattern);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);

    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files scan skipped path=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "broken.txt") != null);
}

test "grep search never lists a Unix socket, and an open of one, as after a swap, logs NoDevice" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const sys = std.posix.system;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const good = try writeTempFile(alloc, &tmp, "good.txt", "needle good\n");
    defer alloc.free(good);

    const rc = sys.socket(sys.AF.UNIX, sys.SOCK.STREAM, 0);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const sock: std.posix.fd_t = @intCast(rc);
    defer _ = sys.close(sock);
    // The path is relative to the working folder, so it fits macOS's 104-byte socket name.
    var addr: sys.sockaddr.un = .{ .path = @splat(0) };
    _ = try std.mem.print(addr.path[0 .. addr.path.len - 1], ".zig-cache/tmp/{s}/sock", .{&tmp.sub_path});
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.bind(sock, @ptrCast(&addr), @sizeOf(sys.sockaddr.un))));

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "good.txt"));
    try std.testing.expect(result.truncated_reason == null);

    // The scanner lists no socket, so the scan never opens it.
    const scan_trace = try readTrace(alloc, trace_path);
    defer alloc.free(scan_trace);
    try std.testing.expect(std.mem.find(u8, scan_trace, "/sock err=") == null);

    // A socket can replace a listed file before its open, so the open itself must skip it with its cause.
    const sock_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "sock" });
    defer alloc.free(sock_path);
    if (try openCandidateAt(arena_state.allocator(), workspace, sock_path)) |file| {
        file.close(io_mod.getIo());
        return error.TestUnexpectedResult;
    }
    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    const expected = try alloc.print("path={s} err=NoDevice", .{sock_path});
    defer alloc.free(expected);
    try std.testing.expect(std.mem.find(u8, trace, expected) != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=Unexpected") == null);
}

test "grep search directory traversal skips external symlink targets with trace" {
    const alloc = std.testing.allocator;
    var workspace_tmp = std.testing.tmpDir(.{});
    defer workspace_tmp.cleanup();
    var external_tmp = std.testing.tmpDir(.{});
    defer external_tmp.cleanup();

    const workspace = try workspaceRoot(alloc, workspace_tmp);
    defer alloc.free(workspace);
    const internal_target = try writeTempFile(alloc, &workspace_tmp, "target/internal.txt", "needle internal\n");
    defer alloc.free(internal_target);
    const external_target = try writeTempFile(alloc, &external_tmp, "outside.txt", "needle external\n");
    defer alloc.free(external_target);
    try workspace_tmp.dir.createDirPath(io_mod.getIo(), "links");
    try createSymlinkOrSkip(&workspace_tmp, "../target/internal.txt", "links/internal.txt");
    try createSymlinkOrSkip(&workspace_tmp, external_target, "links/external.txt");

    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const links_root = try io_mod.dirRealpathAlloc(arena_state.allocator(), workspace_tmp.dir, "links");
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, links_root, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "links/internal.txt"));
    try std.testing.expectEqualStrings("needle internal", result.matches[0].line);

    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped external symlink target path=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "links/external.txt") != null);
    try std.testing.expect(std.mem.find(u8, trace, external_target) != null);
}

test "grep search skips a symlink to a FIFO instead of waiting for a writer" {
    const alloc = std.testing.allocator;
    var workspace_tmp = std.testing.tmpDir(.{});
    defer workspace_tmp.cleanup();
    const workspace = try workspaceRoot(alloc, workspace_tmp);
    defer alloc.free(workspace);
    const real = try writeTempFile(alloc, &workspace_tmp, "docs/real.txt", "needle real\n");
    defer alloc.free(real);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ workspace, "pipe" });
    defer alloc.free(fifo);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try createSymlinkOrSkip(&workspace_tmp, "../pipe", "docs/trap.txt");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    // A blocking open of the FIFO would wait here forever for a writer.
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "docs/real.txt"));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "grep search scans a file root of any size" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    // 3,000 lines of 100 bytes put the match past 290 KiB, several chunks in.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    for (0..3000) |_| try content.appendSlice(alloc, text_utils.repeat("x", 99) ++ "\n");
    try content.appendSlice(alloc, "needle late\n");
    const large = try writeTempFile(alloc, &tmp, "large.txt", content.items);
    defer alloc.free(large);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, large, "needle", false, null, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expectEqual(@as(usize, 3001), result.matches[0].line_number);
    try std.testing.expectEqualStrings("needle late", result.matches[0].line);

    const counted = try countRegularFileRoot(arena_state.allocator(), workspace, large, "needle", false, null, null);
    try std.testing.expectEqual(@as(usize, 1), counted.matching_lines);
}

test "grep search searches large files during directory traversal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const good = try writeTempFile(alloc, &tmp, "good.txt", "needle good\n");
    defer alloc.free(good);
    const content = try contentWithPrefix(alloc, 300 * 1024, "needle first\n");
    defer alloc.free(content);
    const large = try writeTempFile(alloc, &tmp, "large.txt", content);
    defer alloc.free(large);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 2), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
}

test "grep search finds a match split across the chunks of a long line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    // One line of three chunks, with "needle" starting three bytes before
    // the first chunk edge, so neither piece holds all of it.
    const content = try alloc.alloc(u8, 3 * chunk_bytes + 1);
    defer alloc.free(content);
    @memset(content, 'x');
    @memcpy(content[chunk_bytes - 3 ..][0..6], "needle");
    content[content.len - 1] = '\n';
    const long = try writeTempFile(alloc, &tmp, "long.txt", content);
    defer alloc.free(long);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    for ([_]struct { pattern: []const u8, case_insensitive: bool }{
        .{ .pattern = "needle", .case_insensitive = false },
        .{ .pattern = "NEEDLE", .case_insensitive = true },
    }) |case| {
        const result = try collectRegularFileRoot(arena_state.allocator(), workspace, long, case.pattern, case.case_insensitive, null, null);
        try std.testing.expectEqual(@as(usize, 1), result.matches.len);
        try std.testing.expectEqual(@as(usize, 1), result.matches[0].line_number);
        // The match keeps the line's first chunk plus one byte to mark the cut.
        try std.testing.expectEqual(chunk_bytes + 1, result.matches[0].line.len);
    }
    const missing = try collectRegularFileRoot(arena_state.allocator(), workspace, long, "needles", false, null, null);
    try std.testing.expectEqual(@as(usize, 0), missing.matches.len);
}

test "grep search keeps a UTF-8 character cut by a chunk edge as text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    // A long line of two-byte characters offset by one byte, so a chunk edge
    // falls inside a character, then a match on the next line.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    try content.append(alloc, 'a');
    for (0..chunk_bytes) |_| try content.appendSlice(alloc, "\u{e9}");
    try content.appendSlice(alloc, "\nneedle after\n");
    const wide = try writeTempFile(alloc, &tmp, "wide.txt", content.items);
    defer alloc.free(wide);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, wide, "needle", false, null, null);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expectEqual(@as(usize, 2), result.matches[0].line_number);
}

test "grep search resets the long-line state between files" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    // a.txt ends inside its long line, so "nee" is the carried tail. One worker
    // scans both files in sorted order, so b.txt must not join that tail with its "dle".
    const long_line = try alloc.alloc(u8, chunk_bytes + 1 + "nee".len);
    defer alloc.free(long_line);
    @memset(long_line, 'x');
    @memcpy(long_line[chunk_bytes + 1 ..], "nee");
    const first = try writeTempFile(alloc, &tmp, "a.txt", long_line);
    defer alloc.free(first);
    const second = try writeTempFile(alloc, &tmp, "b.txt", "dle at start\nneedle here\n");
    defer alloc.free(second);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "b.txt"));
    try std.testing.expectEqual(@as(usize, 2), result.matches[0].line_number);
    try std.testing.expectEqualStrings("needle here", result.matches[0].line);
}

test "grep search skips a file whose NUL byte comes after a match" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const content = try contentWithPrefix(alloc, 2 * chunk_bytes, "needle early\n");
    defer alloc.free(content);
    content[content.len - 2] = 0;
    const binary = try writeTempFile(alloc, &tmp, "binary.dat", content);
    defer alloc.free(binary);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, binary, "needle", false, null, null);
    try std.testing.expectEqual(@as(usize, 0), result.matches.len);
    const counted = try countRegularFileRoot(arena_state.allocator(), workspace, binary, "needle", false, null, null);
    try std.testing.expectEqual(@as(usize, 0), counted.matching_lines);
    const matched_files = try collectRegularFileRootMatch(arena_state.allocator(), workspace, binary, "needle", false, null, null);
    try std.testing.expectEqual(@as(usize, 0), matched_files.files.len);

    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "grep_files skipped non-text file path=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=contains_nul") != null);
}

test "grep search files_with_matches skips binary and invalid UTF-8 files after a match" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const doc_pdf = try writeTempFile(alloc, &tmp, "scan/doc.pdf", "\x25PDF-1.4\n\x25\xe2\xe3\xcf\xd3\n1 0 obj\n%%EOF\n");
    defer alloc.free(doc_pdf);
    const tiny_bin = try writeTempFile(alloc, &tmp, "scan/tiny.bin", "MATCH_LINE\n\x00\n");
    defer alloc.free(tiny_bin);
    const tiny_badutf8 = try writeTempFile(alloc, &tmp, "scan/tiny_badutf8.bin", "MATCH_LINE\n\xff\xfe\n");
    defer alloc.free(tiny_badutf8);
    const eof_trunc = try writeTempFile(alloc, &tmp, "scan/eof_trunc_utf8.bin", "MATCH_LINE\n\xe2\x82");
    defer alloc.free(eof_trunc);

    const late_nul_buf = try contentWithPrefix(alloc, 2 * chunk_bytes + 64, "LATE_NUL_HIT\n");
    defer alloc.free(late_nul_buf);
    late_nul_buf[late_nul_buf.len - 2] = 0;
    late_nul_buf[late_nul_buf.len - 1] = '\n';
    const late_nul = try writeTempFile(alloc, &tmp, "scan/late_nul.txt", late_nul_buf);
    defer alloc.free(late_nul);

    const long_same_nul_buf = try contentWithPrefix(alloc, chunk_bytes + 128, "MATCH_LINE ");
    defer alloc.free(long_same_nul_buf);
    long_same_nul_buf[long_same_nul_buf.len - 2] = 0;
    long_same_nul_buf[long_same_nul_buf.len - 1] = '\n';
    const long_same_nul = try writeTempFile(alloc, &tmp, "scan/long_same_nul.txt", long_same_nul_buf);
    defer alloc.free(long_same_nul);

    const long_same_bad_buf = try contentWithPrefix(alloc, chunk_bytes + 128, "MATCH_LINE ");
    defer alloc.free(long_same_bad_buf);
    long_same_bad_buf[long_same_bad_buf.len - 2] = 0xff;
    long_same_bad_buf[long_same_bad_buf.len - 1] = '\n';
    const long_same_bad = try writeTempFile(alloc, &tmp, "scan/long_same_badutf8.txt", long_same_bad_buf);
    defer alloc.free(long_same_bad);

    const long_next_nul_buf = try contentWithPrefix(alloc, chunk_bytes + 128, "MATCH_LINE\n");
    defer alloc.free(long_next_nul_buf);
    long_next_nul_buf[long_next_nul_buf.len - 2] = 0;
    long_next_nul_buf[long_next_nul_buf.len - 1] = '\n';
    const long_next_nul = try writeTempFile(alloc, &tmp, "scan/long_next_nul.txt", long_next_nul_buf);
    defer alloc.free(long_next_nul);

    const long_next_bad_buf = try contentWithPrefix(alloc, chunk_bytes + 128, "MATCH_LINE\n");
    defer alloc.free(long_next_bad_buf);
    long_next_bad_buf[long_next_bad_buf.len - 2] = 0xff;
    long_next_bad_buf[long_next_bad_buf.len - 1] = '\n';
    const long_next_bad = try writeTempFile(alloc, &tmp, "scan/long_next_badutf8.txt", long_next_bad_buf);
    defer alloc.free(long_next_bad);

    var split_utf8: std.ArrayList(u8) = .empty;
    defer split_utf8.deinit(alloc);
    try split_utf8.appendSlice(alloc, "MATCH_LINE\na");
    try split_utf8.appendNTimes(alloc, 'x', chunk_bytes - 1);
    try split_utf8.appendSlice(alloc, "\u{e9}b\n");
    const long_split_good = try writeTempFile(alloc, &tmp, "scan/long_split_utf8_good.txt", split_utf8.items);
    defer alloc.free(long_split_good);

    const utf8_good = try writeTempFile(alloc, &tmp, "scan/utf8_good.txt", "MATCH_LINE caf\u{e9} \u{1f600}\n");
    defer alloc.free(utf8_good);

    const scan_dir = try std.Io.Dir.path.join(alloc, &.{ workspace, "scan" });
    defer alloc.free(scan_dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "files-only-trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Regular-file root checks (trace stays strictly from files_with_matches).
    try std.testing.expectEqual(@as(usize, 0), (try collectRegularFileRootMatch(arena, workspace, doc_pdf, "%PDF-1.4", false, null, null)).files.len);
    try std.testing.expectEqual(@as(usize, 0), (try collectRegularFileRootMatch(arena, workspace, late_nul, "LATE_NUL_HIT", false, null, null)).files.len);

    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "reason=invalid_utf8") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reason=contains_nul") != null);
    debug_trace.resetForTest();

    for ([_][]const u8{ tiny_bin, tiny_badutf8, eof_trunc, long_same_nul, long_same_bad, long_next_nul, long_next_bad }) |bad_path| {
        try std.testing.expectEqual(@as(usize, 0), (try collectRegularFileRootMatch(arena, workspace, bad_path, "MATCH_LINE", false, null, null)).files.len);
        try std.testing.expectEqual(@as(usize, 0), (try collectRegularFileRootMatch(arena, workspace, bad_path, "match_line", true, null, null)).files.len);
    }
    try std.testing.expectEqual(@as(usize, 1), (try collectRegularFileRootMatch(arena, workspace, long_split_good, "MATCH_LINE", false, null, null)).files.len);
    try std.testing.expectEqual(@as(usize, 1), (try collectRegularFileRootMatch(arena, workspace, utf8_good, "match_line", true, null, null)).files.len);

    // Directory root checks across case-sensitive and case-insensitive queries.
    for ([_]struct { pattern: []const u8, ci: bool }{
        .{ .pattern = "MATCH_LINE", .ci = false },
        .{ .pattern = "match_line", .ci = true },
    }) |query| {
        const dir_res = try collectDirectoryFilesWithIgnored(alloc, arena, workspace, scan_dir, query.pattern, query.ci, &.{}, null, null);
        try std.testing.expectEqual(@as(usize, 2), dir_res.files.len);
        try std.testing.expectEqualStrings("long_split_utf8_good.txt", std.Io.Dir.path.basename(dir_res.files[0]));
        try std.testing.expectEqualStrings("utf8_good.txt", std.Io.Dir.path.basename(dir_res.files[1]));
    }
}

test "grep search skips a file without a match before checking it as text" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const match = try writeTempFile(alloc, &tmp, "match.txt", "needle here\n");
    defer alloc.free(match);
    const nomatch = try writeTempFile(alloc, &tmp, "nomatch.bin", "plain\x00bytes\n");
    defer alloc.free(nomatch);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);
    defer debug_trace.resetForTest();

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);

    const trace = try readTrace(alloc, trace_path);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "nomatch.bin") == null);
}

test "grep search case-insensitive search matches inside a file that fits the buffer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const title = try writeTempFile(alloc, &tmp, "title.txt", "Needle Here\n");
    defer alloc.free(title);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", true, null);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expectEqualStrings("Needle Here", result.matches[0].line);
}

test "grep search pattern with a newline matches no line" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const lines = try writeTempFile(alloc, &tmp, "lines.txt", "a\nb\n");
    defer alloc.free(lines);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "a\nb", false, null);
    try std.testing.expectEqual(@as(usize, 0), result.matches.len);
}

test "grep search include matches a file root by its workspace path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const file = try writeTempFile(alloc, &tmp, "src/main.zig", "needle\n");
    defer alloc.free(file);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { include: []const u8, matches: usize }{
        .{ .include = "src/*.zig", .matches = 1 },
        .{ .include = "src/main.zig", .matches = 1 },
        .{ .include = "main.zig", .matches = 1 },
        .{ .include = "lib/*.zig", .matches = 0 },
        .{ .include = "*.ts", .matches = 0 },
    }) |case| {
        var include = try glob_pattern.Pattern.compile(arena, case.include);
        defer include.deinit(arena);
        const result = try collectRegularFileRoot(arena, workspace, file, "needle", false, include, null);
        try std.testing.expectEqual(case.matches, result.matches.len);
        const counted = try countRegularFileRoot(arena, workspace, file, "needle", false, include, null);
        try std.testing.expectEqual(case.matches, counted.matching_lines);
    }
}

test "grep search retained allocations scale with matches not scanned bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    const nonmatching_content = try contentWithPrefix(alloc, 12 * 1024, "not here\n");
    defer alloc.free(nonmatching_content);

    var i: usize = 0;
    while (i < 4) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "large/file-{d}.txt", .{i});
        const path = try writeTempFile(alloc, &tmp, name, nonmatching_content);
        alloc.free(path);
    }
    const matching = try writeTempFile(alloc, &tmp, "large/match.txt", "needle kept\n");
    defer alloc.free(matching);

    var retained_buf: [8 * 1024]u8 = undefined;
    var retained_fba = std.heap.FixedBufferAllocator.init(&retained_buf);
    const result = try collectDirectoryMatches(std.testing.allocator, retained_fba.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "large/match.txt"));
    try std.testing.expectEqualStrings("needle kept", result.matches[0].line);
}

test "grep search finds match beyond former traversal cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    var i: usize = 0;
    while (i < 2050) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "many/file-{d:0>4}.txt", .{i});
        const path = try writeTempFile(alloc, &tmp, name, "not here\n");
        alloc.free(path);
    }
    const late = try writeTempFile(alloc, &tmp, "zzzz/match.txt", "needle late\n");
    defer alloc.free(late);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(result.truncated_reason == null);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "zzzz/match.txt"));
}

test "grep_files include filter applies before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const b1 = try writeTempFile(alloc, &tmp, "aaa/blob1.bin", "needle ignored\n");
    defer alloc.free(b1);
    const b2 = try writeTempFile(alloc, &tmp, "aaa/blob2.bin", "needle ignored\n");
    defer alloc.free(b2);
    const target = try writeTempFile(alloc, &tmp, "zzz/log.jsonl", "needle target\n");
    defer alloc.free(target);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var include = try glob_pattern.Pattern.compile(arena_state.allocator(), "log.jsonl");
    defer include.deinit(arena_state.allocator());

    const result = try collectDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        include,
        .{ .candidate_cap = 1 },
    );

    try std.testing.expectEqual(@as(usize, 1), result.candidate_count);
    try std.testing.expect(!result.candidate_cap_reached);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "zzz/log.jsonl"));

    const count_res = try countDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        include,
        .{ .candidate_cap = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), count_res.matching_files);
    try std.testing.expect(!count_res.candidate_cap_reached);

    // Matching files still trigger the cap once they exceed it.
    const extra = try writeTempFile(alloc, &tmp, "mmm/log.jsonl", "needle earlier\n");
    defer alloc.free(extra);
    const capped = try collectDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        include,
        .{ .candidate_cap = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), capped.candidate_count);
    try std.testing.expect(capped.candidate_cap_reached);
    try std.testing.expectEqual(@as(usize, 1), capped.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, capped.matches[0].absolute_path, "mmm/log.jsonl"));

    const count_capped = try countDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        include,
        .{ .candidate_cap = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), count_capped.candidate_count);
    try std.testing.expectEqual(@as(usize, 1), count_capped.matching_files);
    try std.testing.expectEqual(@as(usize, 1), count_capped.matching_lines);
    try std.testing.expect(count_capped.candidate_cap_reached);

    // A slash-containing include matches relative paths and avoids capping on sibling matches.
    var slash_include = try glob_pattern.Pattern.compile(arena_state.allocator(), "zzz/*.jsonl");
    defer slash_include.deinit(arena_state.allocator());
    const slash_res = try collectDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        slash_include,
        .{ .candidate_cap = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), slash_res.candidate_count);
    try std.testing.expect(!slash_res.candidate_cap_reached);
    try std.testing.expectEqual(@as(usize, 1), slash_res.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, slash_res.matches[0].absolute_path, "zzz/log.jsonl"));

    const slash_count = try countDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        slash_include,
        .{ .candidate_cap = 1 },
    );
    try std.testing.expectEqual(@as(usize, 1), slash_count.candidate_count);
    try std.testing.expectEqual(@as(usize, 1), slash_count.matching_files);
    try std.testing.expect(!slash_count.candidate_cap_reached);
}

test "grep_files path narrowing applies before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    const outside = try writeTempFile(alloc, &tmp, "aaa/outside.txt", "needle outside\n");
    defer alloc.free(outside);
    const target = try writeTempFile(alloc, &tmp, "src/core/target.txt", "needle target\n");
    defer alloc.free(target);
    const narrowed_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src/core");
    defer alloc.free(narrowed_root);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatchesWithOptions(
        std.testing.allocator,
        arena_state.allocator(),
        workspace,
        narrowed_root,
        "needle",
        false,
        tool_files.default_skipped_names,
        null,
        .{ .candidate_cap = 1 },
    );

    try std.testing.expectEqual(@as(usize, 1), result.candidate_count);
    try std.testing.expect(!result.candidate_incomplete);
    try std.testing.expectEqual(@as(usize, 1), result.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, result.matches[0].absolute_path, "src/core/target.txt"));
    try std.testing.expectEqualStrings("needle target", result.matches[0].line);
}

test "grep_files prunes recursion by include pattern depth before candidate cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);
    for ([_][]const u8{
        "aaa/b/c/d/e/f0.zig",
        "aaa/b/c/d/e/f1.zig",
        "aaa/b/c/d/e/f2.zig",
        "aaa/b/c/d/e/f3.zig",
        "aaa/b/c/d/e/f4.zig",
        "dev/fx/build.zig",
    }) |sub_path| {
        alloc.free(try writeTempFile(alloc, &tmp, sub_path, "needle\n"));
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shallow = try glob_pattern.Pattern.compile(arena, "*/fx*/build.zig");

    const collected = try collectDirectoryMatchesWithOptions(
        alloc,
        arena,
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        shallow,
        .{ .candidate_cap = 2 },
    );
    try std.testing.expectEqual(@as(usize, 1), collected.candidate_count);
    try std.testing.expect(!collected.candidate_incomplete);
    try std.testing.expect(!collected.candidate_cap_reached);
    try std.testing.expectEqual(@as(usize, 1), collected.matches.len);
    try std.testing.expect(std.mem.endsWith(u8, collected.matches[0].absolute_path, "dev/fx/build.zig"));

    const counted = try countDirectoryMatchesWithOptions(
        alloc,
        arena,
        workspace,
        workspace,
        "needle",
        false,
        tool_files.default_skipped_names,
        shallow,
        .{ .candidate_cap = 2 },
    );
    try std.testing.expectEqual(@as(usize, 1), counted.candidate_count);
    try std.testing.expect(!counted.candidate_incomplete);
    try std.testing.expect(!counted.candidate_cap_reached);
    try std.testing.expectEqual(@as(usize, 1), counted.matching_files);
    try std.testing.expectEqual(@as(usize, 1), counted.matching_lines);

    // Recursive `**` and slash-free includes remain unbounded.
    for ([_][]const u8{ "**/*.zig", "*.zig" }) |raw| {
        const include = try glob_pattern.Pattern.compile(arena, raw);
        const all = try countDirectoryMatchesWithOptions(alloc, arena, workspace, workspace, "needle", false, tool_files.default_skipped_names, include, .{});
        try std.testing.expectEqual(@as(usize, 6), all.matching_files);
    }

    // Caller-supplied `max_depth` in `list_options` is preserved.
    const explicit = try countDirectoryMatchesWithOptions(alloc, arena, workspace, workspace, "needle", false, tool_files.default_skipped_names, null, .{ .max_depth = 3 });
    try std.testing.expectEqual(@as(usize, 1), explicit.matching_files);
}

test "grep search collection cap saturation reports metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var content: std.Io.Writer.Allocating = .init(alloc);
    defer content.deinit();
    var i: usize = 0;
    while (i < collection_cap + 1) : (i += 1) {
        try content.writer.writeAll("needle\n");
    }
    const path = try writeTempFile(alloc, &tmp, "many.txt", content.written());
    defer alloc.free(path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectRegularFileRoot(arena_state.allocator(), workspace, path, "needle", false, null, null);

    try std.testing.expectEqual(collection_cap, result.matches.len);
    try std.testing.expectEqual(TruncatedReason.collection_cap, result.truncated_reason.?);
}

test "grep search collection cap takes precedence at traversal boundary" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "file-{d:0>4}.txt", .{i});
        const path = try writeTempFile(alloc, &tmp, name, "not here\n");
        alloc.free(path);
    }

    var content: std.Io.Writer.Allocating = .init(alloc);
    defer content.deinit();
    i = 0;
    while (i < collection_cap + 1) : (i += 1) {
        try content.writer.writeAll("needle\n");
    }
    const match_path = try writeTempFile(alloc, &tmp, "zzzz/many.txt", content.written());
    defer alloc.free(match_path);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);

    try std.testing.expectEqual(collection_cap, result.matches.len);
    try std.testing.expectEqual(TruncatedReason.collection_cap, result.truncated_reason.?);
}

test "grep search does not import tool dispatch layer" {
    const alloc = std.testing.allocator;
    var file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), "src/core/workspace/grep_search.zig", .{});
    defer file.close(io_mod.getIo());
    const source = try io_mod.readFileToEnd(alloc, &file, 128 * 1024);
    defer alloc.free(source);

    const forbidden = "tool_" ++ "dispatch.zig";
    try std.testing.expect(std.mem.find(u8, source, forbidden) == null);
}

fn runGitForTest(alloc: Allocator, cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, "git");
    try argv.appendSlice(alloc, args);

    const result = std.process.run(alloc, std.testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return error.SkipZigTest;
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}

test "grep search parallel scan matches single-threaded order and cap truncation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    // 1500 files of 2 matches each exceed the collection cap, so the first
    // 1000 files in sorted order must fill it exactly. Many more batches than
    // workers means a premature stop would leave files unscanned.
    const content = "needle one\nother\nneedle two\n";
    for (0..1500) |index| {
        var name_buf: [64]u8 = undefined;
        const name = try std.mem.print(&name_buf, "many/file-{d:0>4}.txt", .{index});
        alloc.free(try writeTempFile(alloc, &tmp, name, content));
    }

    for (0..5) |_| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const result = try collectDirectoryMatches(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, null);
        try std.testing.expectEqual(TruncatedReason.collection_cap, result.truncated_reason.?);
        try std.testing.expectEqual(collection_cap, result.matches.len);
        for (result.matches, 0..) |match, position| {
            var want_buf: [64]u8 = undefined;
            const want = try std.mem.print(&want_buf, "many/file-{d:0>4}.txt", .{position / 2});
            try std.testing.expect(std.mem.endsWith(u8, match.absolute_path, want));
            try std.testing.expectEqual(2 * (position % 2) + 1, match.line_number);
        }

        const counted = try countDirectoryMatchesWithIgnored(std.testing.allocator, arena_state.allocator(), workspace, workspace, "needle", false, tool_files.default_skipped_names, null, null);
        try std.testing.expectEqual(@as(usize, 3000), counted.matching_lines);
        try std.testing.expectEqual(@as(usize, 1500), counted.matching_files);
    }
}

test "parallel grep stops once finished batches hold the cap, even with an earlier batch still running" {
    var work_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer work_state.deinit();
    const work = work_state.allocator();
    const files = try work.alloc([]const u8, batch_files * 4);
    for (files) |*file| file.* = "f";
    var scan = try initParallelScan(work, std.testing.allocator, "/w", "/w", files, "x", false, .matches, null);
    defer scan.deinit();
    const many = try work.alloc(Match, collection_cap);
    for (many) |*match| match.* = .{ .absolute_path = "/w/f", .line_number = 1, .line = "x" };

    // Batch 0 is still running; batch 1 finishes holding the cap.
    scan.outcomes[batch_files] = .{ .matches = many };
    scan.finishBatch(batch_files, batch_files * 2);
    try std.testing.expect(scan.stop.load(.acquire));

    // Below the cap the scan keeps going.
    var short = try initParallelScan(work, std.testing.allocator, "/w", "/w", files, "x", false, .matches, null);
    defer short.deinit();
    short.outcomes[batch_files] = .{ .matches = many[0 .. collection_cap - 1] };
    short.finishBatch(batch_files, batch_files * 2);
    try std.testing.expect(!short.stop.load(.acquire));
}

test "grep fails for running out of memory only before the cut" {
    var work_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer work_state.deinit();
    const work = work_state.allocator();
    const files = try work.alloc([]const u8, batch_files * 3);
    for (files) |*file| file.* = "f";
    const many = try work.alloc(Match, collection_cap);
    for (many) |*match| match.* = .{ .absolute_path = "/w/f", .line_number = 1, .line = "x" };

    // The cut lands in the first file, so a later batch running out of
    // memory changes nothing.
    var past = try initParallelScan(work, std.testing.allocator, "/w", "/w", files, "x", false, .matches, null);
    defer past.deinit();
    past.outcomes[0] = .{ .matches = many };
    past.out_of_memory_from = batch_files * 2;
    var kept: std.ArrayList(Match) = .empty;
    try std.testing.expectEqual(@as(?TruncatedReason, .collection_cap), try mergeMatches(work, &past, &kept));
    try std.testing.expectEqual(collection_cap, kept.items.len);

    // Before the cut, the missing matches would change the result.
    var before = try initParallelScan(work, std.testing.allocator, "/w", "/w", files, "x", false, .matches, null);
    defer before.deinit();
    before.outcomes[0] = .{ .matches = many[0..10] };
    before.out_of_memory_from = batch_files;
    var partial: std.ArrayList(Match) = .empty;
    try std.testing.expectError(error.OutOfMemory, mergeMatches(work, &before, &partial));
}

test "files_with_matches stops at file_collection_cap and respects OOM order" {
    var work_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer work_state.deinit();
    const work = work_state.allocator();
    const total = file_collection_cap + batch_files;
    const files = try work.alloc([]const u8, total);
    for (files, 0..) |*file, i| {
        file.* = try work.print("f-{d:0>4}.txt", .{i});
    }

    var scan = try initParallelScan(work, std.testing.allocator, "/w", "/w", files, "x", false, .files_with_matches, null);
    defer scan.deinit();
    for (0..file_collection_cap) |i| scan.outcomes[i] = .{ .matched = true };
    scan.finishBatch(0, file_collection_cap);
    try std.testing.expect(scan.stop.load(.acquire));

    // OOM past the file cap leaves the truncated result intact.
    scan.out_of_memory_from = file_collection_cap;
    var kept: std.ArrayList([]const u8) = .empty;
    try std.testing.expectEqual(@as(?TruncatedReason, .file_collection_cap), try mergeFiles(work, &scan, &kept));
    try std.testing.expectEqual(file_collection_cap, kept.items.len);

    // Below the cap, finishBatch does not stop and OOM fails the merge.
    var short = try initParallelScan(work, std.testing.allocator, "/w", "/w", files, "x", false, .files_with_matches, null);
    defer short.deinit();
    for (0..file_collection_cap - 1) |i| short.outcomes[i] = .{ .matched = true };
    short.finishBatch(0, file_collection_cap - 1);
    try std.testing.expect(!short.stop.load(.acquire));
    short.out_of_memory_from = file_collection_cap - 1;
    var partial: std.ArrayList([]const u8) = .empty;
    try std.testing.expectError(error.OutOfMemory, mergeFiles(work, &short, &partial));
}
test "grep helper threads keep the calling thread's dataless read policy" {
    const probe = @import("../shared/dataless_policy_probe.zig");
    if (!probe.is_macos) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    alloc.free(try writeTempFile(alloc, &tmp, "target.txt", "needle\n"));
    for (0..80) |i| {
        var buf: [32]u8 = undefined;
        try tmp.dir.symLink(std.testing.io, "target.txt", try std.mem.print(&buf, "f{d:0>4}.txt", .{i}), .{});
    }
    const root = try workspaceRoot(alloc, tmp);
    defer alloc.free(root);
    const keep = probe.threadPolicy();
    defer _ = probe.setThreadPolicy(keep);
    _ = probe.setThreadPolicy(1);
    probe.Probe.start(1);
    defer probe.Probe.stop();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    _ = try collectDirectoryMatches(alloc, arena_state.allocator(), root, root, "needle", false, null);
    probe.Probe.stop();
    try probe.Probe.verify(true);
}

test "grep search files_with_matches fixed-seed fuzz" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try workspaceRoot(alloc, tmp);
    defer alloc.free(workspace);

    var prng = std.Random.DefaultPrng.init(0x5f3759df);
    const rng = prng.random();

    const tokens = [_][]const u8{
        "alpha ",
        "beta\n",
        "gamma\r\n",
        "\n",
        "\r",
        "needle",
        "NEEDLE",
        "caf\u{e9}",
        "\u{20ac}",
        "\u{1f600}",
        "\x00",
        "\xe2\x82",
    };

    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const single_path = try writeTempFile(alloc, &tmp, "case.dat", "");
    defer alloc.free(single_path);

    for (0..250) |iter| {
        content.clearRetainingCapacity();
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        const long_case = iter % 10 == 0;
        const target_len: usize = if (long_case)
            chunk_bytes + rng.uintLessThan(usize, chunk_bytes + 128) -| 4
        else
            rng.uintLessThan(usize, 512);

        while (content.items.len < target_len) {
            if (long_case and rng.uintLessThan(u8, 4) == 0) {
                try content.appendNTimes(alloc, 'x', 1 + rng.uintLessThan(usize, 2048));
                continue;
            }
            const pick = rng.uintLessThan(usize, tokens.len + 2);
            if (pick < tokens.len) {
                // Keep random NUL/invalid bytes rare enough that ~half of files remain valid text.
                if (pick >= 10 and rng.uintLessThan(u8, 12) != 0) continue;
                try content.appendSlice(alloc, tokens[pick]);
            } else if (pick == tokens.len) {
                try content.append(alloc, if (rng.boolean()) 'a' else 'z');
            } else if (rng.uintLessThan(u8, 16) == 0) {
                try content.append(alloc, rng.intRangeAtMost(u8, 0x80, 0xff));
            }
        }
        // Bias toward placing a match early followed by an optional late binary byte.
        if (rng.uintLessThan(u8, 3) != 0) {
            const early = if (rng.boolean()) "needle\n" else "NEEDLE\n";
            try content.insertSlice(alloc, 0, early);
        }
        if (rng.uintLessThan(u8, 3) == 0) {
            switch (rng.uintLessThan(u8, 3)) {
                0 => try content.append(alloc, 0x00),
                1 => try content.append(alloc, rng.intRangeAtMost(u8, 0x80, 0xff)),
                else => try content.appendSlice(alloc, "\xe2\x82"),
            }
        }

        const written = try writeTempFile(alloc, &tmp, "case.dat", content.items);
        alloc.free(written);

        const safe = text_utils.isModelSafeText(content.items);
        for ([_]bool{ false, true }) |ci| {
            const oracle = safe and lineMatchesPattern(content.items, "needle", ci);
            const has = try collectRegularFileRootMatch(arena, workspace, single_path, "needle", ci, null, null);
            const counted = try countRegularFileRoot(arena, workspace, single_path, "needle", ci, null, null);
            try std.testing.expectEqual(oracle, has.files.len == 1);
            try std.testing.expectEqual(oracle, counted.matching_lines > 0);
        }
    }

    // Also verify directory-level scan matches per-file count and oracle.
    var expected_names: std.ArrayList([]const u8) = .empty;
    defer {
        for (expected_names.items) |name| alloc.free(name);
        expected_names.deinit(alloc);
    }
    for (0..24) |i| {
        content.clearRetainingCapacity();
        if (rng.uintLessThan(u8, 5) != 0) {
            try content.appendSlice(alloc, "needle early\n");
        }
        if (i % 2 == 1) {
            try content.appendNTimes(alloc, 'x', chunk_bytes + rng.uintLessThan(usize, 4096));
            try content.appendSlice(alloc, "caf\u{e9}\n");
        } else {
            try content.appendSlice(alloc, "plain \u{20ac} \u{1f600}\n");
        }
        switch (rng.uintLessThan(u8, 4)) {
            0 => try content.append(alloc, 0x00),
            1 => try content.append(alloc, 0xff),
            2 => try content.appendSlice(alloc, "\xe2\x82"),
            else => {},
        }
        var rel_buf: [32]u8 = undefined;
        const rel = try std.mem.print(&rel_buf, "batch/f{d:0>2}.dat", .{i});
        const full = try writeTempFile(alloc, &tmp, rel, content.items);
        defer alloc.free(full);

        _ = arena_state.reset(.retain_capacity);
        const counted = try countRegularFileRoot(arena_state.allocator(), workspace, full, "needle", false, null, null);
        const oracle = text_utils.isModelSafeText(content.items) and lineMatchesPattern(content.items, "needle", false);
        try std.testing.expectEqual(oracle, counted.matching_lines > 0);
        if (oracle) {
            try expected_names.append(alloc, try alloc.dupe(u8, std.Io.Dir.path.basename(full)));
        }
    }

    const batch_dir = try std.Io.Dir.path.join(alloc, &.{ workspace, "batch" });
    defer alloc.free(batch_dir);
    _ = arena_state.reset(.retain_capacity);
    const dir_res = try collectDirectoryFilesWithIgnored(alloc, arena_state.allocator(), workspace, batch_dir, "needle", false, &.{}, null, null);
    try std.testing.expectEqual(expected_names.items.len, dir_res.files.len);
    for (expected_names.items, dir_res.files) |want, got| {
        try std.testing.expectEqualStrings(want, std.Io.Dir.path.basename(got));
    }
}
