//! The `/hook` verbs off the UI thread. A `/hook` command starts one job: an `std.Io` task that runs
//! `hook_verbs.run` on its own copies of the arguments, the home folder, and the workspace, and keeps
//! what it prints. The tick takes the finished job and shows its lines as the verbs always did. One job
//! runs at a time. Only `/hook test` can be stopped: it runs hooks, and Esc sets the flag its hooks poll,
//! so they stop within one poll (R2.1, R2.4). The App owns the job: it starts it, takes its output, and
//! cancels and awaits it on shutdown (R3.9).

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");
const loop_job = @import("../shared/loop_job.zig");
const hook_verbs = @import("../cli/hook_verbs.zig");
const io_mod = @import("../shared/io.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_hook_signal = if (@import("builtin").is_test)
    @import("../shared/testing_hook_signal.zig")
else
    struct {};
const testing_listener = @import("../shared/testing_listener.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");

const file_hooks_included = experiment_build.native and !host_target.is_wasm;

/// The most bytes the footer's working line holds.
const status_max = 96;

/// The one verb Esc can stop: it runs hooks, which the cancel flag reaches.
const cancelable_verb = "test";

/// What a finished job printed, and whether Esc stopped it. The text belongs to the job until `finish`.
pub const Output = struct {
    out: []const u8,
    err: []const u8,
    cancelled: bool,
};

const HookJobWork = struct {
    /// Owns the copies and output. Thread-safe: the verbs allocate with it on the job's task.
    alloc: std.mem.Allocator,
    hooks_enabled: bool,
    /// Whether the job starts inside fx's own agent, which may not trust, untrust, enable, or disable. Read on the UI
    /// thread.
    agent_is_fx: bool,
    home: ?[]u8,
    workspace_root: []u8,
    words: []const [:0]const u8,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    /// Copies everything the job reads, so the caller's buffers may go away. The work owns the copies.
    fn init(a: std.mem.Allocator, home: ?[]const u8, workspace_root: []const u8, hooks_enabled: bool, agent_is_fx: bool, words: []const [:0]const u8) !HookJobWork {
        const words_copy = try copyWords(a, words);
        errdefer freeWords(a, words_copy);
        const home_copy: ?[]u8 = if (home) |text| try a.dupe(u8, text) else null;
        errdefer if (home_copy) |text| a.free(text);
        const root_copy = try a.dupe(u8, workspace_root);
        return .{
            .alloc = a,
            .hooks_enabled = hooks_enabled,
            .agent_is_fx = agent_is_fx,
            .home = home_copy,
            .workspace_root = root_copy,
            .words = words_copy,
            .out = .init(a),
            .err = .init(a),
        };
    }

    pub fn run(self: *HookJobWork, cancel: *const std.atomic.Value(bool)) void {
        _ = hook_verbs.run(.{
            .gpa = self.alloc,
            .out = &self.out.writer,
            .err = &self.err.writer,
            .home = self.home,
            .workspace_root = self.workspace_root,
            .hooks_enabled = self.hooks_enabled,
            .agent_is_fx = self.agent_is_fx,
            .cancel = cancel,
        }, self.words);
    }

    pub fn deinit(self: *HookJobWork) void {
        const a = self.alloc;
        self.out.deinit();
        self.err.deinit();
        if (self.home) |text| a.free(text);
        a.free(self.workspace_root);
        freeWords(a, self.words);
    }
};

/// Copies `words`. A failure frees what was copied.
fn copyWords(a: std.mem.Allocator, words: []const [:0]const u8) ![]const [:0]const u8 {
    const copy = try a.alloc([:0]const u8, words.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |word| a.free(word);
        a.free(copy);
    }
    for (words, copy) |word, *slot| {
        const text = try a.allocSentinel(u8, word.len, 0);
        @memcpy(text, word);
        slot.* = text;
        made += 1;
    }
    return copy;
}

fn freeWords(a: std.mem.Allocator, words: []const [:0]const u8) void {
    for (words) |word| a.free(word);
    a.free(words);
}

test "copyWords frees what it copied when an allocation fails" {
    const words: []const [:0]const u8 = &.{ "one", "two", "three" };
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        copyWordsThenFree,
        .{words},
    );
}

fn copyWordsThenFree(a: std.mem.Allocator, words: []const [:0]const u8) !void {
    const copy = try copyWords(a, words);
    freeWords(a, copy);
}

/// The verb the first word names, when `/hook` knows it. `list` when there are no words; "" for anything else.
fn verbNameOf(words: []const [:0]const u8) []const u8 {
    if (words.len == 0) return "list";
    for (hook_verbs.verb_words) |name| {
        if (std.mem.eql(u8, words[0], name)) return name;
    }
    return "";
}

/// Whether Esc/Ctrl-C can cancel this `/hook` invocation interactively: only `test` runs hooks.
fn canCancelOf(words: []const [:0]const u8) bool {
    const parsed = hook_verbs.parseHookArgs(words) catch return false;
    return parsed.command == .@"test";
}

/// Whether process exit may cancel this `/hook` invocation: read-only and test verbs cancel; mutating
/// trust-file verbs (`trust`, `untrust`, `enable`, `disable`) are left to finish within the exit budget.
fn cancelOnExitOf(words: []const [:0]const u8) bool {
    const parsed = hook_verbs.parseHookArgs(words) catch return true;
    return switch (parsed.command) {
        .trust, .untrust, .enable, .disable => false,
        .list, .show, .log, .@"test" => true,
    };
}

pub const State = struct {
    /// The running or finished job, backed by `loop_job.Job`. Only the UI thread sets it.
    job: loop_job.Job(HookJobWork) = .{},
    /// Whether the active job is `/hook test` (the only verb Esc/Ctrl-C can cancel interactively).
    active_cancelable: bool = false,
    /// The footer's working line, shown while a job runs. Only the UI thread writes it, so it needs no lock.
    status_buf: [status_max]u8 = undefined,
    status_len: usize = 0,

    /// Starts `/hook` with `words` (the arguments after `hook`) as a background `loop_job` task that allocates with
    /// `alloc`, which must be thread-safe. `words` is copied. Returns `error.HookJobBusy` while another job runs; the
    /// caller shows a notice and starts nothing.
    pub fn start(self: *State, alloc: std.mem.Allocator, home: ?[]const u8, workspace_root: []const u8, hooks_enabled: bool, words: []const [:0]const u8) !void {
        if (comptime !file_hooks_included) return;
        if (self.job.running()) return error.HookJobBusy;
        // Read here, on the UI thread, so the job carries the answer the process gives: AI_AGENT=fx means fx's own agent.
        const agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
        var work = try HookJobWork.init(alloc, home, workspace_root, hooks_enabled, agent_is_fx, words);
        errdefer work.deinit();
        const can_cancel = canCancelOf(words);
        self.job.beginBackground(alloc, work, .{ .cancel_on_exit = cancelOnExitOf(words) }) catch |err| switch (err) {
            error.JobBusy => return error.HookJobBusy,
            else => return err,
        };
        self.active_cancelable = can_cancel;
        self.setStatus(words, can_cancel);
    }

    fn setStatus(self: *State, words: []const [:0]const u8, can_cancel: bool) void {
        const name = if (can_cancel) cancelable_verb else verbNameOf(words);
        const text = if (name.len == 0)
            std.mem.print(&self.status_buf, "Running /hook…", .{}) catch self.status_buf[0..0]
        else if (can_cancel)
            std.mem.print(&self.status_buf, "Running /hook {s}… Esc twice stops it", .{name}) catch self.status_buf[0..0]
        else
            std.mem.print(&self.status_buf, "Running /hook {s}…", .{name}) catch self.status_buf[0..0];
        self.status_len = text.len;
    }

    /// Whether a job runs, whatever its verb.
    pub fn running(self: *const State) bool {
        if (comptime !file_hooks_included) return false;
        return self.job.running();
    }

    /// Whether a running job is one Esc can stop. Only such a job counts as an active operation, so Esc and Ctrl-C keep
    /// their normal meaning during `/hook list` and `/hook trust`. A job that has finished is not, as for `cancel`.
    pub fn cancelable(self: *const State) bool {
        if (comptime !file_hooks_included) return false;
        return self.active_cancelable and self.job.cancelable();
    }

    /// Esc or Ctrl-C: sets the cancel flag of a running `test`. Returns false, and sets nothing, when no cancelable job
    /// runs, the job has already finished, or cancellation was already requested.
    pub fn cancel(self: *State) bool {
        if (comptime !file_hooks_included) return false;
        if (!self.active_cancelable) return false;
        return self.job.requestCancel();
    }

    /// The working line, or "" when no job runs.
    pub fn statusText(self: *const State) []const u8 {
        if (comptime !file_hooks_included) return "";
        return self.status_buf[0..self.status_len];
    }

    /// The finished job's output, or null while it runs. The output is valid until `finish`. `cancelled` is whether Esc
    /// set the flag before the tick took the job.
    pub fn finished(self: *const State) ?Output {
        if (comptime !file_hooks_included) return null;
        const work = self.job.poll() orelse return null;
        return .{
            .out = work.out.writer.buffered(),
            .err = work.err.writer.buffered(),
            .cancelled = self.job.wasCancelled(),
        };
    }

    /// Awaits the job, frees it, and clears the working line. Call it after the output has been shown.
    pub fn finish(self: *State) void {
        if (comptime !file_hooks_included) return;
        if (self.job.take()) |taken| {
            var work = taken;
            work.deinit();
        } else {
            self.job.deinit();
        }
        self.active_cancelable = false;
        self.status_len = 0;
    }

    /// Process exit: cancels read-only/test verbs, leaves mutating verbs uncancelled, and waits until `deadline_ms`.
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        if (comptime !file_hooks_included) return;
        self.job.leaveForExit(deadline_ms);
        if (!self.job.running()) {
            self.active_cancelable = false;
            self.status_len = 0;
        }
    }

    /// Shutdown (when the process outlives the owner): cancels a running job and awaits it.
    pub fn deinit(self: *State) void {
        if (comptime !file_hooks_included) return;
        self.job.deinit();
        self.active_cancelable = false;
        self.status_len = 0;
    }
};

// --- tests ---

const testing = std.testing;

/// Waits for the job to end, then reads its output. A job that never ends fails the test.
fn waitFinished(state: *State) !Output {
    const task = state.job.task orelse return error.JobDidNotFinish;
    if (!testing_listener.waitFor(&task.done, 5000)) return error.JobDidNotFinish;
    return state.finished() orelse error.JobDidNotFinish;
}

/// Writes the profile hooks file under `home` (the file `hook list` and `hook test` read).
fn writeProfileHook(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8, text: []const u8) !void {
    try dir.createDirPath(io_mod.getIo(), ".fx");
    const file_path = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
    defer alloc.free(file_path);
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

test "a /hook job keeps its output for the tick, and the working line shows while it runs" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"job-hook\",\"command\":\"exit 0\"}]}]}}");

    var state: State = .{};
    defer state.deinit();
    const list_words = [_][:0]const u8{"list"};
    try state.start(testing.allocator, home, home, false, &list_words);
    try testing.expect(state.running());
    try testing.expect(!state.cancelable());
    try testing.expectEqualStrings("Running /hook list…", state.statusText());

    const output = try waitFinished(&state);
    try testing.expect(std.mem.find(u8, output.out, "job-hook") != null);
    try testing.expect(!output.cancelled);
    state.finish();
    try testing.expect(!state.running());
    try testing.expectEqualStrings("", state.statusText());
}

test "a /hook job allocates from the allocator it is given and frees it all when it cannot start" {
    const list_words = [_][:0]const u8{"list"};
    // The word list, each word, the home, the workspace, and the job.
    const allocations_before_task = 1 + list_words.len + 3;
    for (0..allocations_before_task) |fail_index| {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        var state: State = .{};
        defer state.deinit();
        try testing.expectError(error.OutOfMemory, state.start(failing.allocator(), "/Users/example", "/Users/example/project", false, &list_words));
        try testing.expect(!state.running());
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "a second /hook job is refused while one runs, and Esc twice stops only a test" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    // The hook sleeps. Only the cancel flag can end this job early.
    try writeProfileHook(alloc, tmp.dir, home, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"slow-hook\",\"command\":\"exec sleep 30\"}]}]}}");

    var state: State = .{};
    defer state.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try state.start(testing.allocator, home, home, false, &test_words);
    try testing.expect(state.cancelable());
    try testing.expectEqualStrings("Running /hook test… Esc twice stops it", state.statusText());

    const list_words = [_][:0]const u8{"list"};
    try testing.expectError(error.HookJobBusy, state.start(testing.allocator, home, home, false, &list_words));
    try testing.expect(state.cancel());
    const output = try waitFinished(&state);
    try testing.expect(output.cancelled);
    state.finish();
}

test "a cancelled /hook test prints no result, even for a hook set to block on failure" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    // The hook writes its pid and sleeps, so only the cancel can end it, and its stop would read as a
    // block-on-failure deny. The cancel waits for that line, so the hook is running when it is stopped.
    var pid_signal = try testing_hook_signal.Signal.create(alloc, home, "hook.pid");
    defer pid_signal.deinit(alloc);
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"slow-block\",\"command\":\"",
        command,
        "\",\"on_failure\":\"block\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfileHook(alloc, tmp.dir, home, text);

    var state: State = .{};
    defer state.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try state.start(testing.allocator, home, home, false, &test_words);
    var line: [64]u8 = undefined;
    const started = pid_signal.waitLine(&line, 5000);
    try testing.expect(state.cancel());
    _ = try started;
    const output = try waitFinished(&state);
    try testing.expect(output.cancelled);
    try testing.expectEqualStrings("", output.out);
    try testing.expect(std.mem.find(u8, output.err, "set to block on failure") == null);
    state.finish();
}

test "Esc does not cancel a /hook test that already finished, so its result keeps its meaning" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"quick-hook\",\"command\":\"exit 0\"}]}]}}");

    var state: State = .{};
    defer state.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try state.start(testing.allocator, home, home, false, &test_words);
    const output = try waitFinished(&state);
    try testing.expect(!output.cancelled);
    // Esc does not count the finished job as active work, so it arms no "esc again to interrupt".
    try testing.expect(!state.cancelable());
    try testing.expect(!state.cancel());
    try testing.expect(!state.finished().?.cancelled);
    try testing.expect(std.mem.find(u8, state.finished().?.out, "Ran 1 hook") != null);
    state.finish();
}

test "a /hook job inside fx's own agent refuses trust, enable, and disable, and all three run outside it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const trust_words = [_][:0]const u8{"trust"};
    const disable_words = [_][:0]const u8{ "disable", "guard" };
    const enable_words = [_][:0]const u8{ "enable", "guard" };

    // The environment of fx's own agent: AI_AGENT=fx. The job reads it when it is created.
    var agent_env = std.process.Environ.Map.init(alloc);
    defer agent_env.deinit();
    try agent_env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&agent_env);
    defer io_mod.resetEnvironForTest();
    {
        var state: State = .{};
        defer state.deinit();
        try state.start(testing.allocator, home, home, false, &trust_words);
        const output = try waitFinished(&state);
        try testing.expect(std.mem.find(u8, output.out, "needs a person") != null or std.mem.find(u8, output.err, "needs a person") != null);
        state.finish();
    }
    for ([_][]const [:0]const u8{ &disable_words, &enable_words }) |words| {
        var state: State = .{};
        defer state.deinit();
        try state.start(testing.allocator, home, home, false, words);
        const output = try waitFinished(&state);
        try testing.expect(std.mem.find(u8, output.out, "needs a person") != null or std.mem.find(u8, output.err, "needs a person") != null);
        state.finish();
    }

    // Outside fx's own agent the same words run, and the refusal is absent.
    var person_env = std.process.Environ.Map.init(alloc);
    defer person_env.deinit();
    io_mod.setEnvironMap(&person_env);
    for ([_][]const [:0]const u8{ &trust_words, &disable_words, &enable_words }) |words| {
        var state: State = .{};
        defer state.deinit();
        try state.start(testing.allocator, home, home, false, words);
        const output = try waitFinished(&state);
        try testing.expect(std.mem.find(u8, output.out, "needs a person") == null);
        try testing.expect(std.mem.find(u8, output.err, "needs a person") == null);
        state.finish();
    }
}

test "cancel does nothing to a /hook job that Esc cannot stop" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{}");

    var state: State = .{};
    defer state.deinit();
    const trust_words = [_][:0]const u8{ "trust", "nope" };
    try state.start(testing.allocator, home, home, false, &trust_words);
    try testing.expect(!state.cancelable());
    try testing.expect(!state.cancel());
    const output = try waitFinished(&state);
    try testing.expect(!output.cancelled);
    state.finish();
}

test "/hook untrust after a plain /hook trust takes back only hooks and leaves .mcp.json untouched" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/.fx/hooks.json",
        .data = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"g\",\"command\":\"true\"}]}]}}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    for ([_][:0]const u8{ "trust", "untrust" }) |verb| {
        var state: State = .{};
        defer state.deinit();
        const words = [_][:0]const u8{verb};
        try state.start(testing.allocator, home, workspace, true, &words);
        const output = try waitFinished(&state);
        try testing.expectEqualStrings("", output.err);
        try testing.expect(std.mem.find(u8, output.out, ".mcp.json") == null);
        if (std.mem.eql(u8, verb, "untrust")) {
            try testing.expect(std.mem.find(u8, output.out, "Its hooks wait for trust again.") != null);
        }
        state.finish();
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(io_mod.getIo(), "home/.fx/settings.json", .{}));
}

test "cancelOnExitOf cancels read-only and test verbs and spares mutating trust verbs" {
    try testing.expect(cancelOnExitOf(&.{"list"}));
    try testing.expect(cancelOnExitOf(&.{ "show", "guard" }));
    try testing.expect(cancelOnExitOf(&.{"log"}));
    try testing.expect(cancelOnExitOf(&.{ "test", "PreToolUse", "--match", "trust" }));
    try testing.expect(!cancelOnExitOf(&.{"trust"}));
    try testing.expect(!cancelOnExitOf(&.{ "--json", "trust" }));
    try testing.expect(!cancelOnExitOf(&.{"untrust"}));
    try testing.expect(!cancelOnExitOf(&.{ "enable", "guard" }));
    try testing.expect(!cancelOnExitOf(&.{ "disable", "guard" }));
    try testing.expect(cancelOnExitOf(&.{ "trust", "extra" }));
}

test "canCancelOf recognizes test even when flags precede the verb" {
    try testing.expect(canCancelOf(&.{ "test", "PreToolUse" }));
    try testing.expect(canCancelOf(&.{ "--json", "test", "PreToolUse" }));
    try testing.expect(canCancelOf(&.{ "--match", "shell", "test", "PreToolUse" }));
    try testing.expect(!canCancelOf(&.{"list"}));
    try testing.expect(!canCancelOf(&.{ "--json", "trust" }));
    try testing.expect(!canCancelOf(&.{"test"}));
}
