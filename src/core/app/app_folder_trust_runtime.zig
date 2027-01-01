//! `/trust`: trusts the workspace folder for its hooks and for the servers of its .mcp.json. When hooks wait for
//! trust, `/trust` lists each hook file with its hooks, and `/trust yes` turns them on, so the person reads what they
//! trust first. A folder with only .mcp.json servers to trust is trusted in one step, as before.
//!
//! The hook part reads and parses the hook files and the trust file, and `/trust yes` may wait up to 3 s for the trust
//! file's lock, so each runs as one job off the UI thread, an `std.Io` task, as the `/hook` verbs do
//! (app_hook_job_runtime.zig, RULES H3). The footer shows a working line at once, and the tick takes the finished job and
//! shows what it found. The App owns the state: the pending list and the one job, which `deinit` awaits on exit (RULES D7).

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const hooks_trust = @import("../hooks_host/trust.zig");
const folder_trust = @import("../hooks_host/folder_trust.zig");
const app_mcp_runtime = @import("app_mcp_runtime.zig");

/// The one step a job runs: list what `/trust yes` turns on, or record it.
const Step = enum { review, apply };

const ApplyError = folder_trust.ApplyError || error{McpChanged};
/// The hook review and `.mcp.json` snapshot captured together by `/trust`. All `mcp` slices live in `review.arena`.
const Pending = struct { review: folder_trust.Review, mcp: app_mcp_runtime.TrustSnapshot = .{} };

/// What a finished job found. The review belongs to the job until the tick takes it.
const Result = union(enum) {
    none,
    review: std.mem.Allocator.Error!folder_trust.Review,
    apply: ApplyError!bool,
};

/// One `/trust` step off the UI thread. It owns copies of what it reads, and, for `apply`, the review it records.
const Job = struct {
    /// Owns the job and its copies. Thread-safe: the step's task allocates its result with it.
    alloc: std.mem.Allocator,
    step: Step,
    home: []u8,
    workspace_root: []u8,
    /// For `apply`, the review and `.mcp.json` snapshot the person answered yes to.
    listed: ?Pending = null,
    result: Result = .none,
    /// Set by the job's task when it returns. The UI thread reads `result` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    /// The task that runs the step. `finish` awaits it.
    future: ?std.Io.Future(void) = null,

    fn create(a: std.mem.Allocator, home: []const u8, workspace_root: []const u8, step: Step) !*Job {
        const home_copy = try a.dupe(u8, home);
        errdefer a.free(home_copy);
        const root_copy = try a.dupe(u8, workspace_root);
        errdefer a.free(root_copy);
        const job = try a.create(Job);
        job.* = .{ .alloc = a, .step = step, .home = home_copy, .workspace_root = root_copy };
        return job;
    }

    fn applyPending(alloc: std.mem.Allocator, home: []const u8, pending: *const Pending) ApplyError!bool {
        if (app_mcp_runtime.projectStamp(alloc, pending.review.workspace_root) != pending.mcp.stamp) return error.McpChanged;
        return folder_trust.apply(alloc, home, &pending.review);
    }

    /// The job's task: the step's result, then `done` tells the UI thread it may read it.
    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        self.result = switch (self.step) {
            .review => .{ .review = folder_trust.review(self.alloc, .{ .home = self.home, .workspace_root = self.workspace_root }) },
            .apply => .{ .apply = applyPending(self.alloc, self.home, &self.listed.?) },
        };
    }

    /// Frees the job and what it still owns: its review, unless the tick took it.
    fn destroy(self: *Job) void {
        const a = self.alloc;
        if (self.listed) |*listed| listed.review.deinit();
        switch (self.result) {
            .review => |found| if (found) |review_value| {
                var listed = review_value;
                listed.deinit();
            } else |_| {},
            .none, .apply => {},
        }
        a.free(self.home);
        a.free(self.workspace_root);
        a.destroy(self);
    }
};

/// What the last `/trust` listed, kept for `/trust yes`, and the step that runs now. The App owns it; free it with
/// deinit.
pub const State = struct {
    pending: ?Pending = null,
    /// The running or finished step, or null. Only the UI thread sets it.
    job: ?*Job = null,

    /// Exit: awaits a running step, then frees it and the pending list. A step reads files or waits for the trust
    /// file's lock, so exit waits at most that deadline.
    pub fn deinit(self: *State) void {
        if (self.job) |job| self.finish(job);
        self.drop();
    }

    /// Whether a step runs or waits for the tick.
    pub fn running(self: *const State) bool {
        return self.job != null;
    }

    /// The footer's working line while a step runs, or "".
    pub fn statusText(self: *const State) []const u8 {
        if (comptime !experiment_build.included) return "";
        const job = self.job orelse return "";
        return switch (job.step) {
            .review => "Reading this folder's hooks for /trust…",
            .apply => "Trusting this folder…",
        };
    }

    fn drop(self: *State) void {
        if (self.pending) |*listed| listed.review.deinit();
        self.pending = null;
    }

    /// Takes the pending review out of the state. The caller frees it.
    fn take(self: *State) ?Pending {
        const listed = self.pending orelse return null;
        self.pending = null;
        return listed;
    }

    /// Starts `step` as an `std.Io` task that allocates with `alloc`, which must be thread-safe. For `apply`, the job
    /// takes `listed`; on a failure the caller still owns it.
    fn start(self: *State, alloc: std.mem.Allocator, home: []const u8, workspace_root: []const u8, step: Step, listed: ?Pending) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        const job = try Job.create(alloc, home, workspace_root, step);
        // Set before the task starts, since the task reads it.
        job.listed = listed;
        job.future = io_mod.getIo().concurrent(Job.run, .{job}) catch |err| {
            job.listed = null;
            job.destroy();
            return err;
        };
        self.job = job;
    }

    /// The finished job, or null while it runs.
    fn finished(self: *const State) ?*Job {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return job;
    }

    fn finish(self: *State, job: *Job) void {
        if (job.future) |*future| future.await(io_mod.getIo());
        self.job = null;
        job.destroy();
    }
};

const listed_last_line = "Run /trust yes to trust this folder.";
const trusted_line = "Trusted this folder. Its hooks run from now on.";
const changed_line = "The hooks changed since /trust listed them. Run /trust to review them again.";
const mcp_changed_line = "This folder's .mcp.json changed since /trust ran. Run /trust again.";
const nothing_line = "Nothing in this folder waits for trust.";
const no_list_line = "Run /trust first: it lists the hooks that /trust yes turns on.";
const usage_line = "/trust takes no words but yes: run /trust to list what it trusts, then /trust yes.";
const agent_line = "/trust needs a person, so it does not run inside fx's own agent.";
const busy_line = "/trust is still reading or saving. Wait for it to finish.";

/// Runs `/trust` (no words) or `/trust yes`. `hooks_enabled` is whether this app runs hooks at all: when it does not,
/// `/trust` is the one-step MCP trust it was before. The hook part starts a job that allocates with `job_alloc`, which
/// must be thread-safe, and returns; `collect` shows its end.
pub fn run(app: anytype, state: *State, job_alloc: std.mem.Allocator, rest: []const u8, hooks_enabled: bool) !void {
    const words = std.mem.trim(u8, rest, " \t");
    if (words.len > 0) {
        if (comptime !experiment_build.included) return notice(app, .warning, "/trust takes no arguments.");
        if (!std.mem.eql(u8, words, "yes")) return notice(app, .warning, usage_line);
    }
    // Trust comes only from the person: fx's own agent gets no list and no grant, of hooks or of .mcp.json servers,
    // with hooks on or off. This is the one check on this path, and it comes before any file is read.
    if (hooks_trust.refusedForAgent(io_mod.getenv("AI_AGENT"))) return notice(app, .warning, agent_line);
    if (comptime !experiment_build.included) return app_mcp_runtime.trustFolder(app);
    if (state.running()) return notice(app, .warning, busy_line);
    if (words.len == 0) return list(app, state, job_alloc, hooks_enabled);
    return confirm(app, state, job_alloc);
}

/// `/trust`: starts the job that lists the hooks that wait for trust. With hooks off, it trusts the .mcp.json
/// servers at once.
fn list(app: anytype, state: *State, job_alloc: std.mem.Allocator, hooks_enabled: bool) !void {
    state.drop();
    const home = io_mod.homeDir();
    if (!hooks_enabled or home == null) return app_mcp_runtime.trustFolder(app);
    try state.start(job_alloc, home.?, app.workspace_root, .review, null);
}

/// `/trust yes`: starts the job that records what the last `/trust` listed.
fn confirm(app: anytype, state: *State, job_alloc: std.mem.Allocator) !void {
    var listed = state.take() orelse return notice(app, .neutral, no_list_line);
    const home = io_mod.homeDir() orelse {
        listed.review.deinit();
        return notice(app, .warning, "fx can't find your home folder, so /trust changes nothing.");
    };
    state.start(job_alloc, home, app.workspace_root, .apply, listed) catch |err| {
        listed.review.deinit();
        return err;
    };
}

/// The tick: shows what a finished step found, and frees the step. Returns whether a step finished, so the caller
/// draws the footer again.
pub fn collect(app: anytype, state: *State) !bool {
    if (comptime !experiment_build.included) return false;
    const job = state.finished() orelse return false;
    defer {
        const finished_wait = input_loop_guard.beginFinishedWait(state.finished() != null);
        state.finish(job);
        finished_wait.end();
    }
    switch (job.result) {
        .none => {},
        .review => |found| {
            const listed = try found;
            job.result = .none;
            try showReview(app, state, listed);
        },
        .apply => |applied| try showApply(app, &job.listed.?, applied),
    }
    return true;
}

/// The end of a review: a refusal, the list for `/trust yes`, or, with nothing waiting, the .mcp.json servers.
fn showReview(app: anytype, state: *State, listed_value: folder_trust.Review) !void {
    var listed = listed_value;
    var kept = false;
    defer if (!kept) listed.deinit();
    if (listed.refusal != null) return app_mcp_runtime.writeTrustRefusal(app, .special_folder);
    if (listed.trust_refused) {
        return notice(app, .warning, "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.");
    }
    if (!listed.isEmpty()) {
        _ = app.refreshMcpHostFromFiles(app.screenAgent());
        const mcp = try app_mcp_runtime.prepareTrust(listed.arena.allocator(), listed.workspace_root);
        try writeListing(app, &listed, mcp.has_servers);
        state.pending = .{ .review = listed, .mcp = mcp };
        kept = true;
        return;
    }
    if (!app_mcp_runtime.hasProjectServers(app)) return notice(app, .neutral, nothing_line);
    try app_mcp_runtime.trustProjectServers(app);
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

/// The end of `/trust yes`: why nothing was recorded, or the .mcp.json servers and the confirmation.
fn showApply(app: anytype, pending: *const Pending, applied: ApplyError!bool) !void {
    _ = applied catch |err| {
        const body = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrustRefused => "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.",
            error.TrustFileBusy => "Another fx is saving the trust file. Run /trust again.",
            error.HooksChanged => changed_line,
            error.McpChanged => mcp_changed_line,
            error.TrustFileNotSaved => {
                const message = try fmt_rt.allocPrint(
                    app.alloc,
                    "Couldn't save the trust file. Check that {s} is writable, then run /trust again.",
                    .{profile_paths.displayText("~/.fx/hooks-trust.json")},
                );
                defer app.alloc.free(message);
                return notice(app, .warning, message);
            },
        };
        return notice(app, .warning, body);
    };
    if (pending.mcp.has_servers) try app_mcp_runtime.trustProjectSnapshot(app, pending.review.workspace_root, pending.mcp);
    try notice(app, .neutral, trusted_line);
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
    const job = state.job orelse return;
    if (!testing_listener.waitFor(&job.done, 5000)) return error.StepDidNotFinish;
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

    fn hasNotice(self: *const TestApp, needle: []const u8) bool {
        for (self.notices.items) |body| {
            if (std.mem.eql(u8, body, needle)) return true;
        }
        return false;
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

    const McpState = enum { absent, empty, valid_a, valid_b, valid_ab, symlink, malformed };

    fn setMcpState(self: *TestFolder, kind: McpState) !void {
        const io = io_mod.getIo();
        self.tmp.dir.deleteFile(io, "workspace/.mcp.json") catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        const data: []const u8 = switch (kind) {
            .absent => return,
            .empty => "",
            .valid_a => "{\"mcpServers\":{\"docs\":{\"command\":\"true\",\"args\":[\"v1\"]}}}",
            .valid_b => "{\"mcpServers\":{\"docs\":{\"command\":\"true\",\"args\":[\"v2\"]}}}",
            .valid_ab => "{\"mcpServers\":{\"docs\":{\"command\":\"true\",\"args\":[\"v1\"]},\"added\":{\"command\":\"true\"}}}",
            .malformed => "{bad",
            .symlink => {
                try self.tmp.dir.writeFile(io, .{ .sub_path = "target-mcp.json", .data = "{\"mcpServers\":{\"linked\":{\"command\":\"true\"}}}" });
                try self.tmp.dir.symLink(io, "../target-mcp.json", "workspace/.mcp.json", .{ .is_directory = false });
                return;
            },
        };
        try self.tmp.dir.writeFile(io, .{ .sub_path = "workspace/.mcp.json", .data = data });
    }

    fn resetSavedTrust(self: *TestFolder) !void {
        const io = io_mod.getIo();
        for ([_][]const u8{ "home/.fx/hooks-trust.json", "home/.fx/settings.json" }) |sub| {
            self.tmp.dir.deleteFile(io, sub) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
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

    const job = state.job.?;
    try testing.expect(testing_listener.waitFor(&job.done, 5000));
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

fn expectMcpTransition(folder: *TestFolder, app: *TestApp, state: *State, before: TestFolder.McpState, after: TestFolder.McpState) !void {
    const want_changed = "This folder's .mcp.json changed since /trust ran. Run /trust again.";
    const also_line = "It also trusts the servers in .mcp.json.";
    const before_has_servers = before == .valid_a or before == .valid_b or before == .valid_ab;

    try folder.resetSavedTrust();
    try folder.setMcpState(before);
    app.clear();
    try trustStep(app, state, "", true);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try testing.expectEqual(before_has_servers, app.hasNotice(also_line));
    try testing.expect(!folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());

    try folder.setMcpState(after);
    app.clear();
    try trustStep(app, state, "yes", true);
    if (before == after) {
        try testing.expectEqualStrings(trusted_line, app.last());
        try testing.expect(folder.trustFileExists());
        try testing.expectEqual(before_has_servers, folder.settingsFileExists());
        if (before_has_servers) {
            const raw = try folder.tmp.dir.readFileAlloc(io_mod.getIo(), "home/.fx/settings.json", testing.allocator, .limited(1 << 16));
            defer testing.allocator.free(raw);
            try testing.expect(std.mem.find(u8, raw, "docs\\t") != null);
            try testing.expectEqual(before == .valid_ab, std.mem.find(u8, raw, "added\\t") != null);
        }
    } else {
        try testing.expectEqualStrings(want_changed, app.last());
        try testing.expectEqual(types.NoticeTone.warning, app.tones.items[app.tones.items.len - 1]);
        try testing.expect(!folder.trustFileExists());
        try testing.expect(!folder.settingsFileExists());
        try testing.expect(state.pending == null);
    }
}

test "/trust yes refuses .mcp.json changes and commits only when unchanged" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    const cases = [_][2]TestFolder.McpState{
        .{ .absent, .valid_a },
        .{ .valid_a, .valid_b },
        .{ .valid_a, .valid_ab },
        .{ .valid_a, .absent },
        .{ .valid_a, .symlink },
        .{ .malformed, .valid_a },
        .{ .symlink, .valid_a },
        .{ .valid_a, .valid_a },
        .{ .absent, .absent },
    };
    for (cases) |pair| {
        try expectMcpTransition(&folder, &app, &state, pair[0], pair[1]);
    }
}

test "/trust yes fuzzes .mcp.json state transitions with a fixed seed" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    const states = std.enums.values(TestFolder.McpState);
    for (states) |before| {
        for (states) |after| {
            try expectMcpTransition(&folder, &app, &state, before, after);
        }
    }
    var prng: std.Random.DefaultPrng = .init(0x2026_0419_7a31_9c55);
    const rand = prng.random();
    for (0..100) |_| {
        const before = states[rand.uintLessThan(usize, states.len)];
        const after = states[rand.uintLessThan(usize, states.len)];
        try expectMcpTransition(&folder, &app, &state, before, after);
    }
}

test "/trust review frees its MCP snapshot on every allocation failure" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.setMcpState(.valid_ab);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
        defer app.deinit();
        var state: State = .{};
        defer {
            state.deinit();
            std.debug.assert(failing.allocated_bytes == failing.freed_bytes);
        }
        const listed = folder_trust.review(failing.allocator(), .{ .home = folder.home, .workspace_root = folder.workspace }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        showReview(&app, &state, listed) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expect(state.pending != null);
        break;
    }
    try testing.expect(fail_index > 0);
}

test "/trust apply commits the captured MCP snapshot without re-reading .mcp.json or using app.workspace_root" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.setMcpState(.valid_a);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    var pending = state.take().?;
    defer pending.review.deinit();
    try testing.expect(pending.mcp.has_servers);
    try testing.expectEqual(@as(usize, 1), pending.mcp.entries.len);
    const v1_entry = try alloc.dupe(u8, pending.mcp.entries[0]);
    defer alloc.free(v1_entry);

    // Replace .mcp.json and point app.workspace_root elsewhere after apply's stamp check already passed.
    try folder.setMcpState(.valid_ab);
    app.workspace_root = "/nonexistent-other-workspace";
    try showApply(&app, &pending, true);
    try testing.expectEqualStrings(trusted_line, app.last());

    const raw = try folder.tmp.dir.readFileAlloc(io_mod.getIo(), "home/.fx/settings.json", alloc, .limited(1 << 16));
    defer alloc.free(raw);
    try testing.expect(std.mem.find(u8, raw, folder.workspace) != null);
    try testing.expect(std.mem.find(u8, raw, "/nonexistent-other-workspace") == null);
    const tab = std.mem.findScalar(u8, v1_entry, '\t').?;
    const escaped = try fmt_rt.allocPrint(alloc, "{s}\\t{s}", .{ v1_entry[0..tab], v1_entry[tab + 1 ..] });
    defer alloc.free(escaped);
    try testing.expect(std.mem.find(u8, raw, escaped) != null);
    try testing.expect(std.mem.find(u8, raw, "added\\t") == null);
}
