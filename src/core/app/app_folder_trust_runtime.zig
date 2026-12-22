//! `/trust`: trusts the workspace folder for its hooks and for the servers of its .mcp.json. When hooks wait for
//! trust, `/trust` lists each hook file with its hooks, and `/trust yes` turns them on, so the person reads what they
//! trust first. A folder with only .mcp.json servers to trust is trusted in one step, as before.
//!
//! The hook part reads and parses the hook files and the trust file, and `/trust yes` may wait up to 3 s for the trust
//! file's lock, so each runs as one job off the UI thread, an `std.Io` task, as the `/hook` verbs do
//! (app_hook_job_runtime.zig, R2.1). The footer shows a working line at once, and the tick takes the finished job and
//! shows what it found. The App owns the state: the pending list and the one job, which `deinit` awaits on exit (R3.9).

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");
const loop_job = @import("../shared/loop_job.zig");
const config_runtime = @import("../config/config_runtime.zig");
const workspace_config = @import("../mcp/workspace_config.zig");
const project_config = @import("../mcp/project_config.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");
const hooks_trust = hooks_host.trust;
const folder_trust = hooks_host.folder_trust;
const app_mcp_runtime = @import("app_mcp_runtime.zig");

const file_hooks_included = experiment_build.native and !host_target.is_wasm;

/// The one step a job runs: list what `/trust yes` turns on, record it, or approve `.mcp.json` alone in one step.
const Step = enum { review, apply, mcp_only };

/// Snapshot of `.mcp.json` captured during `/trust` review and verified before `/trust yes` writes anything.
const McpSnapshot = struct {
    has_servers: bool = false,
    file_exists: bool = false,
    unreadable: bool = false,
    sha256: [32]u8 = @splat(0),

    fn eql(a: McpSnapshot, b: McpSnapshot) bool {
        return a.has_servers == b.has_servers and
            a.file_exists == b.file_exists and
            a.unreadable == b.unreadable and
            std.mem.eql(u8, &a.sha256, &b.sha256);
    }
};

/// What `/trust` reviewed and pinned for `/trust yes`. `review.workspace_root` pins the workspace path.
const PendingTrust = struct {
    review: folder_trust.Review,
    mcp: McpSnapshot,

    fn deinit(self: *PendingTrust) void {
        self.review.deinit();
    }
};

const V1Upgrade = struct {
    upgraded_v1: bool = false,
    backup_written: bool = false,
};

const ApplyOutcome = union(enum) {
    hooks_only: V1Upgrade,
    hooks_and_mcp: V1Upgrade,
    hooks_ok_mcp_failed: struct { err: anyerror, upgrade: V1Upgrade },
    hooks_changed,
    mcp_changed,
    workspace_changed,
    refused,
    busy,
    newer_version,
    too_many_entries,
    too_large,
    not_saved,
    oom,
};

/// What a finished job found. Any review belongs to the work until `collect` takes it.
const Result = union(enum) {
    none,
    oom,
    special_folder,
    no_servers,
    nothing,
    mcp_only_ok,
    mcp_only_failed: anyerror,
    review: PendingTrust,
    apply: ApplyOutcome,
};

fn snapshotProjectMcp(alloc: std.mem.Allocator, workspace_root: []const u8) std.mem.Allocator.Error!McpSnapshot {
    const bytes = (workspace_config.readFile(alloc, workspace_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("mcp", "project MCP config not read for /trust err={s}", .{@errorName(err)});
            return .{ .file_exists = true, .unreadable = true };
        },
    }) orelse return .{};
    defer alloc.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var parsed = try project_config.parseWorkspaceJson(alloc, bytes, .workspace, .{});
    defer parsed.deinit(alloc);
    return .{
        .has_servers = parsed.configs.items.len > 0,
        .file_exists = true,
        .sha256 = digest,
    };
}

fn approveProjectMcpOffThread(alloc: std.mem.Allocator, home: []const u8, workspace_root: []const u8) ?anyerror {
    var attempt = config_runtime.attemptProjectMcpMutationInHome(alloc, home, workspace_root, .approve_all);
    defer attempt.deinit(alloc);
    return switch (attempt) {
        .outcome => null,
        .failure => |f| f.err,
    };
}

/// One `/trust` step off the UI thread. It owns copies of what it reads, and, for `apply`, the pending snapshot.
const TrustWork = struct {
    /// Owns the copies and any review/result. Thread-safe: the task allocates with it.
    alloc: std.mem.Allocator,
    step: Step,
    home: []u8,
    workspace_root: []u8,
    /// For `apply`, the review and `.mcp.json` snapshot the person answered yes to.
    pending: ?PendingTrust = null,
    result: Result = .none,

    fn init(a: std.mem.Allocator, home: []const u8, workspace_root: []const u8, step: Step, pending: ?PendingTrust) !TrustWork {
        const home_copy = try a.dupe(u8, home);
        errdefer a.free(home_copy);
        const root_copy = try a.dupe(u8, workspace_root);
        return .{
            .alloc = a,
            .step = step,
            .home = home_copy,
            .workspace_root = root_copy,
            .pending = pending,
        };
    }

    pub fn run(self: *TrustWork) void {
        self.result = switch (self.step) {
            .review => runReview(self.alloc, self.home, self.workspace_root),
            .mcp_only => runMcpOnly(self.alloc, self.home, self.workspace_root),
            .apply => .{ .apply = runApply(self.alloc, self.home, self.workspace_root, &self.pending.?) },
        };
    }

    fn runReview(alloc: std.mem.Allocator, home: []const u8, workspace_root: []const u8) Result {
        var listed = folder_trust.review(alloc, .{ .home = home, .workspace_root = workspace_root }) catch return .oom;
        if (listed.refusal != null or listed.trust_refused or listed.trust_newer_version) {
            return .{ .review = .{ .review = listed, .mcp = .{} } };
        }
        const mcp = snapshotProjectMcp(alloc, workspace_root) catch {
            listed.deinit();
            return .oom;
        };
        if (!listed.isEmpty()) {
            return .{ .review = .{ .review = listed, .mcp = mcp } };
        }
        listed.deinit();
        if (!mcp.has_servers) return .nothing;
        if (approveProjectMcpOffThread(alloc, home, workspace_root)) |err| {
            return .{ .mcp_only_failed = err };
        }
        return .mcp_only_ok;
    }

    fn runMcpOnly(alloc: std.mem.Allocator, home: []const u8, workspace_root: []const u8) Result {
        const refusal = hooks_trust.resolvedFolderRefusalInHome(alloc, home, workspace_root) catch return .oom;
        if (refusal != null) return .special_folder;
        const mcp = snapshotProjectMcp(alloc, workspace_root) catch return .oom;
        if (!mcp.has_servers) return .no_servers;
        if (approveProjectMcpOffThread(alloc, home, workspace_root)) |err| {
            return .{ .mcp_only_failed = err };
        }
        return .mcp_only_ok;
    }

    fn runApply(alloc: std.mem.Allocator, home: []const u8, workspace_root: []const u8, pending: *const PendingTrust) ApplyOutcome {
        if (!std.mem.eql(u8, pending.review.workspace_root, workspace_root)) return .workspace_changed;
        if (pending.review.refusal != null or pending.review.trust_refused) return .refused;
        if (pending.review.trust_newer_version) return .newer_version;
        const current_mcp = snapshotProjectMcp(alloc, workspace_root) catch return .oom;
        if (!current_mcp.eql(pending.mcp)) return .mcp_changed;
        const apply_res = folder_trust.apply(alloc, home, &pending.review) catch |err| return switch (err) {
            error.OutOfMemory => .oom,
            error.TrustRefused => .refused,
            error.TrustFileBusy => .busy,
            error.HooksChanged => .hooks_changed,
            error.TrustFileNewerVersion => .newer_version,
            error.TrustFileTooManyEntries => .too_many_entries,
            error.TrustFileTooLarge => .too_large,
            error.TrustFileNotSaved => .not_saved,
        };
        const upgrade: V1Upgrade = .{
            .upgraded_v1 = apply_res.upgraded_v1,
            .backup_written = apply_res.backup_written,
        };
        if (!pending.mcp.has_servers) return .{ .hooks_only = upgrade };
        if (approveProjectMcpOffThread(alloc, home, workspace_root)) |err| {
            return .{ .hooks_ok_mcp_failed = .{ .err = err, .upgrade = upgrade } };
        }
        return .{ .hooks_and_mcp = upgrade };
    }

    pub fn deinit(self: *TrustWork) void {
        const a = self.alloc;
        if (self.pending) |*pending| pending.deinit();
        switch (self.result) {
            .review => |*found| found.deinit(),
            .none, .oom, .special_folder, .no_servers, .nothing, .mcp_only_ok, .mcp_only_failed, .apply => {},
        }
        a.free(self.home);
        a.free(self.workspace_root);
    }
};

/// What the last `/trust` listed, kept for `/trust yes`, and the step that runs now. The App owns it; free it with
/// deinit.
pub const State = struct {
    pending: ?PendingTrust = null,
    /// The running or finished step, backed by `loop_job.Job`. Only the UI thread sets it.
    job: loop_job.Job(TrustWork) = .{},
    active_step: ?Step = null,

    /// Exit (when the process outlives the owner): awaits a running step, then frees it and the pending list.
    pub fn deinit(self: *State) void {
        if (comptime file_hooks_included) {
            self.job.deinit();
            self.active_step = null;
        }
        self.drop();
    }

    /// Process exit: waits for a running mutating/review step until `deadline_ms` without cancelling it,
    /// freeing it if it ends in time.
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        if (comptime !file_hooks_included) return;
        self.job.leaveForExit(deadline_ms);
        if (!self.job.running()) self.active_step = null;
    }

    /// Whether a step runs or waits for the tick.
    pub fn running(self: *const State) bool {
        if (comptime !file_hooks_included) return false;
        return self.job.running();
    }

    /// The footer's working line while a step runs, or "".
    pub fn statusText(self: *const State) []const u8 {
        if (comptime !file_hooks_included) return "";
        const step = self.active_step orelse return "";
        return switch (step) {
            .review => "Reading this folder's hooks for /trust…",
            .apply, .mcp_only => "Trusting this folder…",
        };
    }

    fn drop(self: *State) void {
        if (self.pending) |*pending| pending.deinit();
        self.pending = null;
    }

    /// Takes the pending snapshot out of the state. The caller frees it.
    fn take(self: *State) ?PendingTrust {
        const pending = self.pending orelse return null;
        self.pending = null;
        return pending;
    }

    /// Starts `step` as a background `loop_job` task allocating with `alloc`, which must be thread-safe. For `apply`,
    /// the job takes `pending`; on a failure the caller still owns it.
    fn start(self: *State, alloc: std.mem.Allocator, home: []const u8, workspace_root: []const u8, step: Step, pending: ?PendingTrust) !void {
        var work = try TrustWork.init(alloc, home, workspace_root, step, pending);
        self.job.beginBackground(alloc, work, .{ .cancel_on_exit = false }) catch |err| {
            work.pending = null;
            work.deinit();
            return err;
        };
        self.active_step = step;
    }
};

const listed_last_line = "Run /trust yes to trust this folder.";
const trusted_line = "Trusted this folder. Its hooks run from now on.";
const mcp_trusted_line = "Trusted this folder. fx starts the servers in its .mcp.json now, and servers added later when fx next starts.";
const changed_line = "The hooks changed since /trust listed them. Run /trust to review them again.";
const mcp_changed_line = ".mcp.json changed since /trust reviewed it. Nothing was saved. Run /trust to review again.";
const workspace_changed_line = "The workspace changed since /trust reviewed it. Nothing was saved. Run /trust to review again.";
const nothing_line = "Nothing in this folder waits for trust.";
const no_list_line = "Run /trust first: it lists the hooks that /trust yes turns on.";
const usage_line = "/trust takes no words but yes: run /trust to list what it trusts, then /trust yes.";
const agent_line = "/trust needs a person, so it does not run inside fx's own agent.";
const busy_line = "/trust is still reading or saving. Wait for it to finish.";
const newer_version_line = "The trust file was written by a newer version of fx and is read-only, so /trust changes nothing. Upgrade fx first.";

/// Runs `/trust` (no words) or `/trust yes`. `hooks_enabled` is whether this app runs hooks at all: when it does not,
/// `/trust` is the one-step MCP trust it was before. Both run off the UI thread with `job_alloc`, which must be
/// thread-safe, and `collect` shows the outcome.
pub fn run(app: anytype, state: *State, job_alloc: std.mem.Allocator, rest: []const u8, hooks_enabled: bool) !void {
    const words = std.mem.trim(u8, rest, " \t");
    if (words.len > 0) {
        if (comptime !file_hooks_included) return notice(app, .warning, "/trust takes no arguments.");
        if (!std.mem.eql(u8, words, "yes")) return notice(app, .warning, usage_line);
    }
    // Trust comes only from the person: fx's own agent gets no list and no grant, of hooks or of .mcp.json servers,
    // with hooks on or off. This is the one check on this path, and it comes before any file is read.
    if (hooks_trust.refusedForAgent(io_mod.getenv("AI_AGENT"))) return notice(app, .warning, agent_line);
    if (comptime !file_hooks_included) return app_mcp_runtime.trustFolder(app);
    if (state.running()) return notice(app, .warning, busy_line);
    if (words.len == 0) return list(app, state, job_alloc, hooks_enabled);
    return confirm(app, state, job_alloc);
}

/// `/trust`: starts the background job that lists hooks waiting for trust, or trusts `.mcp.json` in one step when
/// hooks are off.
fn list(app: anytype, state: *State, job_alloc: std.mem.Allocator, hooks_enabled: bool) !void {
    state.drop();
    const home = io_mod.homeDir() orelse return app_mcp_runtime.trustFolder(app);
    try state.start(job_alloc, home, app.workspace_root, if (hooks_enabled) .review else .mcp_only, null);
}

/// `/trust yes`: starts the background job that verifies and records what the last `/trust` listed.
fn confirm(app: anytype, state: *State, job_alloc: std.mem.Allocator) !void {
    var pending = state.take() orelse return notice(app, .neutral, no_list_line);
    const home = io_mod.homeDir() orelse {
        pending.deinit();
        return notice(app, .warning, "fx can't find your home folder, so /trust changes nothing.");
    };
    state.start(job_alloc, home, app.workspace_root, .apply, pending) catch |err| {
        pending.deinit();
        return err;
    };
}

/// The tick: shows what a finished step found, and frees the step. Returns whether a step finished, so the caller
/// draws the footer again.
pub fn collect(app: anytype, state: *State) !bool {
    if (comptime !file_hooks_included) return false;
    var work = state.job.take() orelse return false;
    state.active_step = null;
    defer work.deinit();
    switch (work.result) {
        .none => {},
        .oom => return error.OutOfMemory,
        .special_folder => try app_mcp_runtime.writeTrustRefusal(app, .special_folder),
        .no_servers => try app_mcp_runtime.writeTrustRefusal(app, .no_servers),
        .nothing => try notice(app, .neutral, nothing_line),
        .mcp_only_ok => try finishMcpTrusted(app),
        .mcp_only_failed => |err| try writeMcpTrustFailure(app, err),
        .review => |found| {
            work.result = .none;
            try showReview(app, state, found);
        },
        .apply => |outcome| try showApply(app, outcome),
    }
    return true;
}

/// The end of a review: a refusal or the pinned list for `/trust yes`.
fn showReview(app: anytype, state: *State, found_value: PendingTrust) !void {
    var found = found_value;
    var kept = false;
    defer if (!kept) found.deinit();
    if (found.review.refusal != null) return app_mcp_runtime.writeTrustRefusal(app, .special_folder);
    if (found.review.trust_refused) {
        return notice(app, .warning, "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.");
    }
    if (found.review.trust_newer_version) {
        return notice(app, .warning, newer_version_line);
    }
    try writeListing(app, &found.review, found.mcp.has_servers);
    state.pending = found;
    kept = true;
}

/// Shows what `/trust yes` turns on, one line to a notice, as `/hook` shows its results.
fn writeListing(app: anytype, listed: *const folder_trust.Review, has_servers: bool) !void {
    var text: std.Io.Writer.Allocating = .init(app.alloc);
    defer text.deinit();
    try text.writer.print("/trust turns on these hooks in {f}:\n", .{text_utils.terminalSafe(app.workspace_root)});
    try folder_trust.writeListing(&text.writer, listed.files);
    if (has_servers) try text.writer.writeAll("It also trusts the servers in .mcp.json.\n");
    try text.writer.writeAll(listed_last_line ++ "\n");
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try notice(app, .neutral, line);
    }
}

fn notifyMcpTrusted(app: anytype) void {
    // The person just trusted these servers to run: a use of MCP, as a first prompt is, so the reload starts them.
    app.mcp.noteFirstUse();
    app.mcp.host_reload_requested.store(true, .release);
    if (comptime @hasDecl(@TypeOf(app.*), "applyMcpHostReload")) {
        app.applyMcpHostReload(app.screenAgent());
    }
}

fn finishMcpTrusted(app: anytype) !void {
    notifyMcpTrusted(app);
    try app.writeDomainNotice(.{ .topic = "mcp", .tone = .neutral, .body = mcp_trusted_line }, true);
}

fn writeMcpTrustFailure(app: anytype, err: anyerror) !void {
    debug_trace.logf("mcp", "MCP trust folder failed reason={s}", .{@errorName(err)});
    const message = try fmt_rt.allocPrint(
        app.alloc,
        "Couldn't trust this folder: {s}. Check that {s} is writable, then run /trust again.",
        .{ mcp_verbs.describe(err), profile_paths.displayText("~/.fx/settings.json") },
    );
    defer app.alloc.free(message);
    try app.writeDomainNotice(.{ .topic = "mcp", .tone = .warning, .body = message }, true);
}

/// The end of `/trust yes`: why nothing was recorded, partial MCP failure, or confirmation.
fn showApply(app: anytype, outcome: ApplyOutcome) !void {
    switch (outcome) {
        .oom => return error.OutOfMemory,
        .hooks_only => |upgrade| {
            if (upgrade.upgraded_v1) try notice(app, .warning, folder_trust.v1UpgradeWarning(upgrade.backup_written));
            try notice(app, .neutral, trusted_line);
        },
        .hooks_and_mcp => |upgrade| {
            if (upgrade.upgraded_v1) try notice(app, .warning, folder_trust.v1UpgradeWarning(upgrade.backup_written));
            try finishMcpTrusted(app);
            try notice(app, .neutral, trusted_line);
        },
        .hooks_ok_mcp_failed => |failed| {
            if (failed.upgrade.upgraded_v1) try notice(app, .warning, folder_trust.v1UpgradeWarning(failed.upgrade.backup_written));
            debug_trace.logf("mcp", "MCP trust folder failed after hook trust reason={s}", .{@errorName(failed.err)});
            const message = try fmt_rt.allocPrint(
                app.alloc,
                "Trusted this folder's hooks, but couldn't trust the servers in .mcp.json: {s}. Check that {s} is writable, then run /trust again.",
                .{ mcp_verbs.describe(failed.err), profile_paths.displayText("~/.fx/settings.json") },
            );
            defer app.alloc.free(message);
            try notice(app, .warning, message);
        },
        .refused => try notice(app, .warning, "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why."),
        .busy => try notice(app, .warning, "Another fx is saving the trust file. Run /trust again."),
        .hooks_changed => try notice(app, .warning, changed_line),
        .mcp_changed => try notice(app, .warning, mcp_changed_line),
        .workspace_changed => try notice(app, .warning, workspace_changed_line),
        .newer_version => try notice(app, .warning, newer_version_line),
        .too_many_entries => try notice(app, .warning, "The trust file reached its 4096-entry limit. Run fx hook untrust in old folders, then try again."),
        .too_large => try notice(app, .warning, "The trust file exceeds the 1 MiB limit. Run fx hook untrust in old folders, then try again."),
        .not_saved => {
            const message = try fmt_rt.allocPrint(
                app.alloc,
                "Couldn't save the trust file. Check that {s} is writable, then run /trust again.",
                .{profile_paths.displayText("~/.fx/hooks-trust.json")},
            );
            defer app.alloc.free(message);
            try notice(app, .warning, message);
        },
    }
}

fn notice(app: anytype, tone: types.NoticeTone, body: []const u8) !void {
    try app.writeDomainNotice(.{ .topic = "hook", .tone = tone, .body = body }, true);
}

const testing = std.testing;
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_listener = @import("../shared/testing_listener.zig");

test "a /trust step allocates from the allocator it is given and frees it all when it cannot start" {
    // The home, the workspace, and the job.
    const allocations_before_task = 3;
    for (0..allocations_before_task) |fail_index| {
        var failing = testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        var state: State = .{};
        defer state.deinit();
        try testing.expectError(error.OutOfMemory, state.start(failing.allocator(), "/Users/example", "/Users/example/project", .review, null));
        try testing.expect(!state.running());
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

/// Runs `/trust` with `rest` as the person types it, and, when it starts a step, waits for the step and collects it
/// as the tick does.
fn trustStep(app: anytype, state: *State, rest: []const u8, hooks_enabled: bool) !void {
    try run(app, state, testing.allocator, rest, hooks_enabled);
    const task = state.job.task orelse return;
    if (!testing_listener.waitFor(&task.done, 5000)) return error.StepDidNotFinish;
    try testing.expect(try collect(app, state));
}

/// An app with no MCP servers that keeps each notice it is given.
const TestApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    mcp: app_mcp_runtime.State = .{},
    notices: std.ArrayList([]u8) = .empty,
    tones: std.ArrayList(types.NoticeTone) = .empty,

    fn deinit(self: *TestApp) void {
        self.clear();
        self.notices.deinit(self.alloc);
        self.tones.deinit(self.alloc);
        self.mcp.deinit();
    }

    fn clear(self: *TestApp) void {
        for (self.notices.items) |body| self.alloc.free(body);
        self.notices.clearRetainingCapacity();
        self.tones.clearRetainingCapacity();
    }

    pub fn screenAgent(self: *TestApp) *TestApp {
        return self;
    }

    pub fn refreshMcpHostFromFiles(_: *TestApp, _: *TestApp) bool {
        return false;
    }

    pub fn writeDomainNotice(self: *TestApp, given: types.SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, try self.alloc.dupe(u8, given.body));
        try self.tones.append(self.alloc, given.tone);
    }

    fn last(self: *const TestApp) []const u8 {
        return self.notices.items[self.notices.items.len - 1];
    }
};

/// A home and a workspace whose `.fx/hooks.json` holds one hook, with HOME set to the home.
const TestFolder = struct {
    tmp: testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !TestFolder {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("HOME", home);
        var folder: TestFolder = .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
        try folder.writeHooks("./guard.sh");
        return folder;
    }

    fn writeHooks(self: *TestFolder, command: []const u8) !void {
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try fmt_rt.print(&text.writer, "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"shell\",\"hooks\":[{{\"type\":\"command\",\"id\":\"guard\",\"command\":\"{s}\"}}]}}]}}}}", .{command});
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.fx/hooks.json", .data = text.written() });
    }

    fn trustFileExists(self: *const TestFolder) bool {
        self.tmp.dir.access(io_mod.getIo(), "home/.fx/hooks-trust.json", .{}) catch return false;
        return true;
    }

    fn settingsFileExists(self: *const TestFolder) bool {
        self.tmp.dir.access(io_mod.getIo(), "home/.fx/settings.json", .{}) catch return false;
        return true;
    }

    fn deinit(self: *TestFolder, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
    }
};

test "/trust lists the folder's hooks and saves nothing, and /trust yes trusts the folder once" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    const heading = try alloc.print("/trust turns on these hooks in {s}:", .{folder.workspace});
    defer alloc.free(heading);
    try testing.expectEqual(@as(usize, 4), app.notices.items.len);
    try testing.expectEqualStrings(heading, app.notices.items[0]);
    try testing.expectEqualStrings("  .fx/hooks.json", app.notices.items[1]);
    try testing.expectEqualStrings("    guard  PreToolUse shell: ./guard.sh", app.notices.items[2]);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try testing.expect(!folder.trustFileExists());

    app.clear();
    try trustStep(&app, &state, " yes ", true);
    try testing.expectEqualStrings(trusted_line, app.last());
    try testing.expect(folder.trustFileExists());
    const trust_file = try hooks_trust.path(alloc, folder.home);
    defer alloc.free(trust_file);
    var store = try hooks_trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    try testing.expect(store.isFolderTrusted(folder.workspace));

    // The list was used, so a second yes asks for a new list, and with nothing waiting /trust says so.
    app.clear();
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(no_list_line, app.last());
    app.clear();
    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(nothing_line, app.last());
}

test "/trust yes refuses hooks that changed after /trust listed them, and saves nothing" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try folder.writeHooks("rm -rf ~");
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(changed_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[app.tones.items.len - 1]);
    try testing.expect(!folder.trustFileExists());
}

test "/trust inside fx's own agent is refused before it reads a hook file, and other words get the usage line" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    // Hooks wait, but the agent gets no list: the refusal comes first, and no step starts.
    try run(&app, &state, testing.allocator, "", true);
    try testing.expect(!state.running());
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings(agent_line, app.last());
    try run(&app, &state, testing.allocator, "yes", true);
    try testing.expect(!state.running());
    try testing.expectEqualStrings(agent_line, app.last());
    try testing.expect(!folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());
    try run(&app, &state, testing.allocator, "maybe", true);
    try testing.expectEqualStrings(usage_line, app.last());
}

test "/trust with hooks off inside fx's own agent is refused, and trusts no .mcp.json server" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    try folder.env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, testing.allocator, "", false);
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings(agent_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[0]);
    try testing.expect(!folder.settingsFileExists());
}

test "/trust with hooks on and nothing waiting inside fx's own agent is refused, and /trust yes after a person's list too" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    // The person trusts the folder, so nothing waits any more.
    try trustStep(&app, &state, "", true);
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(trusted_line, app.last());
    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(nothing_line, app.last());

    try folder.env.put("AI_AGENT", "fx");
    app.clear();
    try run(&app, &state, testing.allocator, "", true);
    try testing.expect(!state.running());
    try testing.expectEqualStrings(agent_line, app.last());

    // A list the person asked for is not the agent's to answer: /trust yes is refused, and no step starts.
    try folder.writeHooks("./other.sh");
    _ = folder.env.orderedRemove("AI_AGENT");
    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try folder.env.put("AI_AGENT", "fx");
    try run(&app, &state, testing.allocator, "yes", true);
    try testing.expect(!state.running());
    try testing.expectEqualStrings(agent_line, app.last());
}

test "/trust with hooks off is the MCP trust: a folder with no servers has nothing to trust" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", false);
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings("This folder's .mcp.json has no servers to trust.", app.last());
    try testing.expect(state.pending == null);
}

test "/trust starts its step off the UI thread and shows a working line at once, and a second /trust waits" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, testing.allocator, "", true);
    // The step runs as its own task: the command returns with nothing shown yet and the working line set.
    try testing.expect(state.running());
    try testing.expectEqualStrings("Reading this folder's hooks for /trust…", state.statusText());
    try testing.expectEqual(@as(usize, 0), app.notices.items.len);
    try run(&app, &state, testing.allocator, "yes", true);
    try testing.expectEqualStrings(busy_line, app.last());

    const task = state.job.task.?;
    try testing.expect(testing_listener.waitFor(&task.done, 5000));
    try testing.expect(try collect(&app, &state));
    try testing.expectEqualStrings(listed_last_line, app.last());
    try testing.expectEqualStrings("", state.statusText());
    try testing.expect(!try collect(&app, &state));
}

test "exit awaits a running /trust step and frees it" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};

    try run(&app, &state, testing.allocator, "", true);
    try testing.expect(state.running());
    // deinit joins the task, then frees the job and the review it found.
    state.deinit();
    try testing.expect(!state.running());
}

test "/trust treats empty .mcp.json as zero servers and leaves settings untouched" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{}" });
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    for (app.notices.items) |body| {
        try testing.expect(std.mem.find(u8, body, ".mcp.json") == null);
    }
    try trustStep(&app, &state, "yes", true);
    try testing.expect(folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());
    try testing.expect(!app.mcp.host_reload_requested.load(.acquire));
}

test "/trust yes refuses when .mcp.json appears or changes after review, saving neither file" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    // Absent during review, created before /trust yes.
    try trustStep(&app, &state, "", true);
    try folder.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(mcp_changed_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[app.tones.items.len - 1]);
    try testing.expect(!folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());

    // Present during review, edited before /trust yes.
    app.clear();
    try trustStep(&app, &state, "", true);
    try folder.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"other\":{\"command\":\"true\"}}}" });
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(mcp_changed_line, app.last());
    try testing.expect(!folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());

    // Matching review and confirm approves both and requests MCP reload.
    app.clear();
    try trustStep(&app, &state, "", true);
    try trustStep(&app, &state, "yes", true);
    try testing.expect(folder.trustFileExists());
    try testing.expect(folder.settingsFileExists());
    try testing.expect(app.mcp.host_reload_requested.load(.acquire));
}

test "/trust yes refuses when the workspace changed after review and saves nothing" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.tmp.dir.createDirPath(io_mod.getIo(), "other");
    const other_workspace = try io_mod.dirRealpathAlloc(alloc, folder.tmp.dir, "other");
    defer alloc.free(other_workspace);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    app.workspace_root = other_workspace;
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(workspace_changed_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[app.tones.items.len - 1]);
    try testing.expect(!folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());
}

test "/trust yes warns on v1 trust upgrades and /trust refuses v3 trust files immediately" {
    const alloc = testing.allocator;
    const io = io_mod.getIo();
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.tmp.dir.setFilePermissions(io, "home/.fx", .fromMode(0o700), .{});
    const trust_file = try hooks_trust.path(alloc, folder.home);
    defer alloc.free(trust_file);
    const bak_path = try alloc.print("{s}.v1.bak", .{trust_file});
    defer alloc.free(bak_path);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    // v1 trust file with no prior backup: hooks-only /trust yes warns that a backup was saved.
    const v1_raw = "{\"version\":1,\"folders\":[],\"approved\":[],\"disabled\":[]}";
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    try trustStep(&app, &state, "", true);
    app.clear();
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqual(@as(usize, 2), app.notices.items.len);
    try testing.expectEqualStrings(folder_trust.v1UpgradeWarning(true), app.notices.items[0]);
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[0]);
    try testing.expectEqualStrings(trusted_line, app.notices.items[1]);
    try testing.expectEqual(types.NoticeTone.neutral, app.tones.items[1]);
    try std.Io.Dir.cwd().access(io, bak_path, .{});
    var upgraded = try hooks_trust.load(alloc, trust_file);
    defer upgraded.deinit(alloc);
    try testing.expectEqual(hooks_trust.current_version, upgraded.version);

    // v1 trust file with existing backup and .mcp.json: hooks_and_mcp warns that the existing backup was kept.
    try folder.tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    try io_mod.writeFileAtomic(alloc, trust_file, v1_raw);
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    app.clear();
    try trustStep(&app, &state, "", true);
    app.clear();
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqual(@as(usize, 3), app.notices.items.len);
    try testing.expectEqualStrings(folder_trust.v1UpgradeWarning(false), app.notices.items[0]);
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[0]);
    try testing.expectEqualStrings(mcp_trusted_line, app.notices.items[1]);
    try testing.expectEqualStrings(trusted_line, app.notices.items[2]);

    // Partial failure after hook trust still emits the v1 upgrade warning.
    app.clear();
    try showApply(&app, .{ .hooks_ok_mcp_failed = .{
        .err = error.AccessDenied,
        .upgrade = .{ .upgraded_v1 = true, .backup_written = true },
    } });
    try testing.expectEqual(@as(usize, 2), app.notices.items.len);
    try testing.expectEqualStrings(folder_trust.v1UpgradeWarning(true), app.notices.items[0]);
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[0]);
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[1]);

    // v3 trust file is refused immediately on /trust review without saving pending state.
    try io_mod.writeFileAtomic(alloc, trust_file, "{\"version\":3,\"folders\":[],\"approved\":[],\"disabled\":[]}");
    try std.Io.Dir.cwd().setFilePermissions(io, trust_file, .fromMode(0o600), .{});
    app.clear();
    try trustStep(&app, &state, "", true);
    try testing.expect(state.pending == null);
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings(newer_version_line, app.notices.items[0]);
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[0]);
    try testing.expect(std.mem.find(u8, app.notices.items[0], listed_last_line) == null);
    var v3_store = try hooks_trust.load(alloc, trust_file);
    defer v3_store.deinit(alloc);
    try testing.expectEqual(@as(i64, 3), v3_store.version);
}
