const std = @import("std");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const file_index = @import("../workspace/file_index.zig");
const path_completion = @import("../workspace/path_completion.zig");
const recent_files = @import("../input/recent_files.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const directory_completion_job = @import("../workspace/directory_completion_job.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

pub const Access = workspace_access.WorkspaceAccess;
pub const AccessScope = workspace_access.AccessScope;
pub const Error = workspace_access.Error;
const UpgradeLaunchError = workspace_access.UpgradeLaunchError;
pub const FileCompletionError = file_index.SearchError || path_completion.Error;

pub const State = struct {
    /// Safe to copy by value only while unlocked and unshared (before worker threads start).
    mutex: std.Io.Mutex = .init,
    swap_gen: u32 = 0,
    access: Access = .{},
    scope_epoch: u64 = 0,
    directory_completion: directory_completion_job.Job = .{},
    /// True once a `--add-dir` entry from startup is removed or cleared at runtime,
    /// so an update restart does not replay the removed launch flag.
    launch_dir_removed: bool = false,
};

noinline fn replaceAccess(state: *State, alloc: std.mem.Allocator, value: Access, changed: bool) void {
    const io = io_mod.getIo();
    state.mutex.lockUncancelable(io);
    var previous = state.access;
    state.access = value;
    state.swap_gen +%= 1;
    const gen = state.swap_gen;
    state.mutex.unlock(io);
    const had_old = previous.entries.len > 0 or previous.saved_sources.len > 0;
    debug_trace.eventf("workspace", "workspace.swap", .{}, "v=1 gen={d} synced=true changed={}", .{ gen, changed });
    previous.deinit(alloc);
    if (had_old) debug_trace.eventf("workspace", "workspace.free", .{}, "v=1 gen={d} after_swap=true", .{gen});
}

pub fn Runtime(comptime App: type) type {
    return struct {
        pub fn access(app: *App) *Access {
            return &app.workspace.access;
        }

        fn scope(app: *const App) AccessScope {
            return app.workspace.access.scope(app.workspace_root);
        }

        /// Returns a deep copy of the live scope. `alloc` owns the returned slices.
        pub noinline fn scopeCopy(app: *App, alloc: std.mem.Allocator) std.mem.Allocator.Error!AccessScope {
            const io = io_mod.getIo();
            app.workspace.mutex.lockUncancelable(io);
            const res = app.workspace.access.scope(app.workspace_root).clone(alloc);
            app.workspace.mutex.unlock(io);
            const copy = try res;
            debug_trace.eventf("workspace", "workspace.snapshot", .{}, "v=1 locked=true owned=true", .{});
            return copy;
        }

        pub fn fileCompletions(
            app: *App,
            query: []const u8,
            out: []file_index.SearchResult,
            match_spans: []file_index.MatchSpan,
            path_storage: []u8,
        ) FileCompletionError!usize {
            return fileCompletionsAtRevision(app, app.file_index.readableRevision(), query, out, match_spans, path_storage);
        }

        pub fn fileCompletionsAtRevision(
            app: *App,
            revision: file_index.ReadableRevision,
            query: []const u8,
            out: []file_index.SearchResult,
            match_spans: []file_index.MatchSpan,
            _: []u8,
        ) FileCompletionError!usize {
            if (revision.scope_epoch != app.workspace.scope_epoch) return error.PathUnavailable;
            var recent_storage: [recent_files.max_recent_files][]const u8 = undefined;
            const recent = if (comptime @hasField(App, "input_runtime")) app.input_runtime.picker.recentFilePaths(&recent_storage) else &.{};
            return app.file_index.searchAtRevision(revision, query, recent, out, match_spans);
        }

        pub fn reconcileDirectoryCompletion(app: *App, eligible: bool) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            app.workspace.directory_completion.reconcile(std.heap.c_allocator, &app.input_runtime.picker.draft.file_completion, eligible);
        }

        pub fn prepareDirectoryCompletion(app: *App) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            app.workspace.directory_completion.schedule(std.heap.c_allocator, app.alloc, &app.input_runtime.picker.draft.file_completion, app.workspace_root, io_mod.homeDir());
            app.shell.render_requests.request(.footer);
        }

        pub fn harvestDirectoryCompletion(app: *App, eligible: bool) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            if (app.workspace.directory_completion.harvest(std.heap.c_allocator, app.alloc, &app.input_runtime.picker.draft.file_completion, eligible)) {
                app.shell.render_requests.request(.footer);
            }
        }

        pub fn requestStop(app: *App) void {
            if (comptime runtime_profile.allows(App, .file_index)) app.workspace.directory_completion.stop(std.heap.c_allocator);
        }

        pub fn fileCompletionRevision(app: *const App) file_index.ReadableRevision {
            return app.file_index.readableRevision();
        }

        pub fn fileCompletionScopeEpoch(app: *const App) u64 {
            return app.workspace.scope_epoch;
        }

        pub fn fileCompletionsDependOnIndex(_: *const App, query: []const u8) bool {
            return path_completion.queryMode(query) == .workspace_index;
        }

        /// `indexed` says which lookup listed the row: the file index or a folder.
        pub fn isCurrentFileCompletion(
            app: *const App,
            indexed: bool,
            path: []const u8,
            kind: file_index.CandidateKind,
        ) bool {
            if (indexed) return app.file_index.isCurrentCandidateKind(path, kind);
            return path_completion.isCurrentCandidateKind(app.workspace_root, path, kind);
        }

        fn invalidateScope(app: *App) void {
            app.workspace.scope_epoch +%= 1;
            requestStop(app);
            if (comptime @hasField(App, "input_runtime")) {
                app.input_runtime.picker.draft.file_completion.invalidate();
            }
        }

        pub fn adopt(app: *App, value: Access) void {
            invalidateScope(app);
            replaceAccess(&app.workspace, app.alloc, value, true);
        }

        pub fn applyLaunch(
            app: *App,
            command_line_directories: []const []const u8,
            saved_suppressed: bool,
        ) !void {
            try app.workspace.access.applyLaunch(
                app.alloc,
                app.workspace_root,
                command_line_directories,
                saved_suppressed,
            );
            invalidateScope(app);
        }

        pub fn applyUpgradeLaunch(
            app: *App,
            command_line_directories: []const []const u8,
            saved_suppressed: bool,
        ) UpgradeLaunchError!void {
            try app.workspace.access.applyUpgradeLaunch(
                app.alloc,
                app.workspace_root,
                command_line_directories,
                saved_suppressed,
            );
            invalidateScope(app);
        }

        /// Installs `replacement` and clears it after taking ownership.
        pub fn install(app: *App, replacement: *Access) bool {
            if (app.workspace.access.commandLineSourceRemoved(replacement)) app.workspace.launch_dir_removed = true;
            const tracks_index = comptime runtime_profile.allows(App, .file_index);
            const runtime_changed = if (tracks_index) !app.workspace.access.eql(replacement) else true;
            const next = replacement.*;
            replacement.* = .{};
            replaceAccess(&app.workspace, app.alloc, next, runtime_changed);
            if (comptime tracks_index) if (runtime_changed) {
                invalidateScope(app);
                refreshFileIndex(app);
            };
            return runtime_changed;
        }

        pub fn startFileIndex(app: *App) void {
            if (app.workspace_root.len == 0) return;
            app.file_index.ensureScopeEpoch(std.heap.c_allocator, scope(app), app.workspace.scope_epoch);
        }

        pub fn refreshFileIndex(app: *App) void {
            app.file_index.refreshScopeEpoch(std.heap.c_allocator, scope(app), app.workspace.scope_epoch);
        }

        pub fn refreshAvailability(app: *App) workspace_access.Error!bool {
            if (comptime !runtime_profile.allows(App, .file_index)) return false;
            var replacement = (try app.workspace.access.stageAvailabilityRefresh(
                app.alloc,
                app.workspace_root,
            )) orelse return false;
            defer replacement.deinit(app.alloc);
            return install(app, &replacement);
        }

        pub fn deinit(app: *App) void {
            if (comptime runtime_profile.allows(App, .file_index)) app.workspace.directory_completion.deinit(std.heap.c_allocator);
            app.workspace.access.deinit(app.alloc);
            app.workspace = .{};
        }
    };
}

const TestFileIndex = struct {
    ensured_count: usize = 0,
    refreshed_count: usize = 0,
    last_additional_count: usize = 0,
    last_epoch: u64 = 0,
    last_primary: []const u8 = "",

    fn ensureScopeEpoch(self: *TestFileIndex, _: std.mem.Allocator, scope: workspace_access.AccessScope, _: u64) void {
        self.ensured_count += 1;
        self.last_additional_count = scope.additional_directories.len;
    }

    fn refreshScopeEpoch(self: *TestFileIndex, _: std.mem.Allocator, scope: workspace_access.AccessScope, epoch: u64) void {
        self.last_epoch = epoch;
        self.last_primary = scope.primary_directory;
        self.refreshed_count += 1;
        self.last_additional_count = scope.additional_directories.len;
    }
};

test "file picker scope retry uses installed epoch and rejects old served rows" {
    const alloc = std.testing.allocator;
    const App = struct {
        workspace_root: []const u8 = "/current",
        workspace: State = .{ .scope_epoch = 9 },
        file_index: file_index.FileIndex = .{},
    };
    var app: App = .{};
    defer app.file_index.deinit(alloc);
    try app.file_index.buildFromCandidates(alloc, &.{.{ .path = "old.txt", .kind = .file }});
    const revision = app.file_index.readableRevision();
    var results: [1]file_index.SearchResult = undefined;
    var spans: [8]file_index.MatchSpan = undefined;
    var paths: [file_index.max_path_len]u8 = undefined;
    try std.testing.expectError(error.PathUnavailable, Runtime(App).fileCompletionsAtRevision(&app, revision, "old", &results, &spans, &paths));
    const RetryApp = struct {
        workspace_root: []const u8 = "/installed",
        workspace: State = .{ .scope_epoch = 9 },
        file_index: TestFileIndex = .{ .last_epoch = 2 },
    };
    var retry: RetryApp = .{};
    Runtime(RetryApp).refreshFileIndex(&retry);
    try std.testing.expectEqual(@as(u64, 9), retry.file_index.last_epoch);
    try std.testing.expectEqualStrings("/installed", retry.file_index.last_primary);
    try std.testing.expectEqual(@as(usize, 0), retry.file_index.last_additional_count);
}

test "interactive workspace runtime owns scope and index lifecycle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "primary", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const shared = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared);

    const TestApp = struct {
        alloc: std.mem.Allocator,
        workspace_root: []const u8,
        workspace: State = .{},
        file_index: TestFileIndex = .{},
    };
    const TestRuntime = Runtime(TestApp);
    var app = TestApp{ .alloc = alloc, .workspace_root = primary };
    defer TestRuntime.deinit(&app);

    try TestRuntime.applyLaunch(&app, &.{shared}, false);
    try std.testing.expectEqual(@as(usize, 1), TestRuntime.scope(&app).additional_directories.len);

    TestRuntime.startFileIndex(&app);
    try std.testing.expectEqual(@as(usize, 1), app.file_index.ensured_count);
    try std.testing.expectEqual(@as(usize, 1), app.file_index.last_additional_count);

    try tmp.dir.deleteTree(std.testing.io, "shared");
    try std.testing.expect(try TestRuntime.refreshAvailability(&app));
    try std.testing.expect(!TestRuntime.scope(&app).additional_directories[0].active);
    try std.testing.expectEqual(@as(usize, 1), app.file_index.refreshed_count);

    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    try std.testing.expect(try TestRuntime.refreshAvailability(&app));
    try std.testing.expect(TestRuntime.scope(&app).additional_directories[0].active);
    try std.testing.expectEqual(@as(usize, 2), app.file_index.refreshed_count);
    try std.testing.expect(!app.workspace.launch_dir_removed);

    var replacement = TestRuntime.access(&app).stageClear();
    const changed = TestRuntime.install(&app, &replacement);
    try std.testing.expect(changed);
    try std.testing.expect(app.workspace.launch_dir_removed);
    try std.testing.expectEqual(@as(usize, 3), app.file_index.refreshed_count);
    try std.testing.expectEqual(@as(usize, 0), app.file_index.last_additional_count);
    try std.testing.expectEqual(@as(usize, 0), replacement.entries.len);
}

test "interactive workspace runtime rejects retargeted upgrade add-dir without advancing scope" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "primary", .default_dir);
    try tmp.dir.createDir(io, "approved", .default_dir);
    try tmp.dir.createDir(io, "victim", .default_dir);

    const primary = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "primary");
    defer alloc.free(primary);
    const approved = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "approved");
    defer alloc.free(approved);

    try tmp.dir.deleteDir(io, "approved");
    tmp.dir.symLink(io, "victim", "approved", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };

    const TestApp = struct {
        alloc: std.mem.Allocator,
        workspace_root: []const u8,
        workspace: State = .{},
        file_index: TestFileIndex = .{},
    };
    const TestRuntime = Runtime(TestApp);
    var app = TestApp{ .alloc = alloc, .workspace_root = primary };
    defer TestRuntime.deinit(&app);

    try std.testing.expectError(
        error.RetargetedAdditionalDirectory,
        TestRuntime.applyUpgradeLaunch(&app, &.{approved}, false),
    );
    try std.testing.expectEqual(@as(u64, 0), app.workspace.scope_epoch);
    try std.testing.expectEqual(@as(usize, 0), TestRuntime.scope(&app).additional_directories.len);
}
