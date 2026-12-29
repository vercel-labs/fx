const std = @import("std");
const types = @import("../../../shared/types.zig");
const io_mod = @import("../../../shared/io.zig");
const profile_paths = @import("../../../shared/profile_paths.zig");
const testing_fifo = @import("../../../shared/testing_fifo.zig");
const host_hooks = @import("../../../../core/hooks_host/hooks.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const runtime_lifecycle = @import("../lifecycle.zig");
const test_support = @import("support.zig");

/// A whole turn with a hook process must fit, also on a busy machine.
const hook_start_bound_ms = 20_000;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const ToolCall = types.ToolCall;
const Allocator = std.mem.Allocator;
const LifecycleView = @FieldType(runtime_lifecycle.LifecycleContext, "view");

fn toolCall(id: []const u8, name: []const u8, arguments_json: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = arguments_json };
}

const StopFixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: Allocator) !StopFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    fn deinit(self: *StopFixture, alloc: Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn startHook(self: *StopFixture, alloc: Allocator, event: []const u8, script_path: []const u8) !host_hooks.Hooks {
        const file_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(file_path);
        const hooks_json = try v2EventHooksJson(alloc, event, script_path);
        defer alloc.free(hooks_json);
        try io_mod.writeFileAtomic(alloc, file_path, hooks_json);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        return try test_support.startTrustedHooks(alloc, self.home, self.workspace);
    }
};

fn v2EventHooksJson(alloc: Allocator, event: []const u8, script_path: []const u8) ![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(alloc);
    for (script_path) |byte| {
        if (byte == '"' or byte == '\\') try escaped.append(alloc, '\\');
        try escaped.append(alloc, byte);
    }
    return std.fmt.allocPrint(alloc, "{{\"hooks\":{{\"{s}\":[{{\"id\":\"test-hook\",\"command\":\"/bin/sh\",\"args\":[\"{s}\"]}}]}}}}", .{ event, escaped.items });
}

fn readOutput(alloc: Allocator, fixture: *StopFixture, name: []const u8) ![]u8 {
    var file = try fixture.tmp.dir.openFile(io_mod.getIo(), name, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, 65536);
}

fn readOutputOrEmpty(alloc: Allocator, fixture: *StopFixture, name: []const u8) ![]u8 {
    return readOutput(alloc, fixture, name) catch |err| switch (err) {
        error.FileNotFound => alloc.dupe(u8, ""),
        else => err,
    };
}

fn workspaceFifoPath(alloc: Allocator, fixture: *StopFixture, name: []const u8) ![:0]u8 {
    return std.Io.Dir.path.joinZ(alloc, &.{ fixture.workspace, name });
}

/// A real v2 hook in a temporary profile, running `stop-hook.sh` from the workspace.
const UserStopHook = struct {
    fixture: StopFixture,
    hooks: host_hooks.Hooks,

    fn initScript(alloc: Allocator, event: []const u8, script_body: []const u8) !UserStopHook {
        var fixture = try StopFixture.init(alloc);
        errdefer fixture.deinit(alloc);
        const script_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, "stop-hook.sh" });
        defer alloc.free(script_path);
        const script_text = try std.fmt.allocPrint(alloc, "#!{s}\n{s}", .{ "/bin/sh", script_body });
        defer alloc.free(script_text);
        try io_mod.writeFileAtomic(alloc, script_path, script_text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), script_path, std.Io.File.Permissions.fromMode(0o755), .{});
        const hooks = try fixture.startHook(alloc, event, script_path);
        return .{ .fixture = fixture, .hooks = hooks };
    }

    fn deinit(self: *UserStopHook, alloc: Allocator) void {
        self.hooks.deinit();
        self.fixture.deinit(alloc);
    }

    fn lifecycle(self: *UserStopHook, alloc: Allocator) runtime_lifecycle.LifecycleContext {
        var context = test_support.testLifecycleContext(LifecycleView.empty(), alloc, self.fixture.workspace);
        context.scope.session_id = "stop-test-session";
        context.hooks = &self.hooks;
        return context;
    }

    fn output(self: *UserStopHook, alloc: Allocator, name: []const u8) ![]u8 {
        return readOutputOrEmpty(alloc, &self.fixture, name);
    }
};

const CancelWhenStarts = struct {
    fifo: [*:0]const u8,
    guard: *testing_fifo.WriterGuard,
    cancel: *std.atomic.Value(bool),
    fired: bool = false,
    failure: ?anyerror = null,

    fn run(self: *CancelWhenStarts) void {
        const fd = std.c.open(self.fifo, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) {
            self.failure = error.FifoOpenFailed;
            return;
        }
        defer _ = std.c.close(fd);
        var byte: [1]u8 = undefined;
        const count = std.c.read(fd, &byte, 1);
        if (self.guard.fired.load(.seq_cst) or count != 1) {
            self.failure = error.HookDidNotStart;
            return;
        }
        self.cancel.store(true, .seq_cst);
        self.fired = true;
    }
};

const SteerWhenStarts = struct {
    alloc: Allocator,
    started_fifo: [*:0]const u8,
    started_guard: *testing_fifo.WriterGuard,
    worker: *worker_runtime.WorkerRuntime,
    text: []const u8,
    mail: bool = false,
    posted_fifo: ?[*:0]const u8 = null,
    posted_guard: ?*testing_fifo.ReaderGuard = null,
    admitted: bool = false,
    cut_short: bool = false,
    failure: ?anyerror = null,

    fn run(self: *SteerWhenStarts) void {
        self.waitForHook() catch |err| {
            self.failure = err;
            return;
        };
        if (self.mail) {
            self.postReport() catch |err| {
                self.failure = err;
                return;
            };
        } else {
            const prompt = ownedWorkerPrompt(self.alloc, self.text) catch |err| {
                self.failure = err;
                return;
            };
            self.worker.admitInteractivePrompt(self.alloc, prompt) catch |err| {
                worker_runtime.freeQueuedPrompt(self.alloc, prompt);
                self.failure = err;
                return;
            };
        }
        self.admitted = true;
        self.cut_short = self.worker.isCancelRequested();
        if (self.posted_fifo) |fifo| {
            const fd = std.c.open(fifo, .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
            if (fd < 0) {
                self.failure = error.FifoOpenFailed;
                return;
            }
            const written = std.c.write(fd, "x", 1);
            _ = std.c.close(fd);
            if (self.posted_guard) |guard| if (guard.fired.load(.seq_cst)) {
                self.failure = error.HookDidNotWait;
                return;
            };
            if (written != 1) {
                self.failure = error.FifoWriteFailed;
                return;
            }
        }
    }

    fn waitForHook(self: *SteerWhenStarts) !void {
        const fd = std.c.open(self.started_fifo, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) return error.FifoOpenFailed;
        defer _ = std.c.close(fd);
        var byte: [1]u8 = undefined;
        const count = std.c.read(fd, &byte, 1);
        if (self.started_guard.fired.load(.seq_cst) or count != 1) return error.HookDidNotStart;
    }

    fn postReport(self: *SteerWhenStarts) !void {
        const worker = self.worker;
        const prompt_text = try self.alloc.dupe(u8, self.text);
        errdefer self.alloc.free(prompt_text);
        const model = try self.alloc.dupe(u8, "provider/model");
        errdefer self.alloc.free(model);
        const api_key = try self.alloc.dupe(u8, "key");
        errdefer self.alloc.free(api_key);
        const history = try self.alloc.alloc(types.HistoryTurn, 0);
        errdefer self.alloc.free(history);
        const grants = try self.alloc.alloc(types.PermissionGrant, 0);
        errdefer self.alloc.free(grants);
        try worker.postMail(self.alloc, .{
            .author = .child,
            .mail = .report,
            .prompt = prompt_text,
            .images = &.{},
            .model = model,
            .api_key = api_key,
            .permission_mode = .auto,
            .history = history,
            .grants = grants,
        });
    }
};

fn ownedWorkerPrompt(alloc: Allocator, text: []const u8) !worker_runtime.QueuedPrompt {
    return .{
        .author = .user,
        .prompt = try alloc.dupe(u8, text),
        .images = &.{},
        .model = try alloc.dupe(u8, "provider/model"),
        .api_key = try alloc.dupe(u8, "key"),
        .permission_mode = .auto,
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .grants = try alloc.alloc(types.PermissionGrant, 0),
    };
}

const TurnRun = struct {
    worker: worker_runtime.WorkerRuntime = .{},
    work: worker_runtime.WorkItem = undefined,
    fixture: PromptFixture = .{},
    deps: FakeAgentRuntimeDeps,
    hook: UserStopHook,
    step_limit: ?usize = null,

    fn initWithScript(self: *TurnRun, alloc: Allocator, script_body: []const u8, step_limit: ?usize) !void {
        return self.initWithEventScript(alloc, "Stop", script_body, step_limit);
    }

    fn initWithEventScript(self: *TurnRun, alloc: Allocator, event: []const u8, script_body: []const u8, step_limit: ?usize) !void {
        self.* = .{
            .deps = FakeAgentRuntimeDeps.init(alloc),
            .hook = undefined,
            .step_limit = step_limit,
        };
        errdefer self.deps.deinit();
        errdefer self.worker.deinit(alloc);
        self.hook = try UserStopHook.initScript(alloc, event, script_body);
        errdefer self.hook.deinit(alloc);
        try self.worker.admitInteractivePrompt(alloc, try ownedWorkerPrompt(alloc, "user prompt"));
        self.work = (try self.worker.tryTakeNextWork(alloc)) orelse return error.TestExpectedQueuedWork;
        self.deps.steering_worker = &self.worker;
    }

    fn deinit(self: *TurnRun, alloc: Allocator) void {
        worker_runtime.freeWorkItem(alloc, self.work);
        self.hook.deinit(alloc);
        self.deps.deinit();
        self.worker.deinit(alloc);
    }

    fn run(self: *TurnRun, alloc: Allocator, gateway: *FakeGateway) !void {
        var config = self.fixture.config();
        config.cancel_flag = &self.worker.worker_cancel_requested;
        if (self.step_limit) |limit| config.agent_step_limit = limit;
        var job = self.fixture.job();
        job.turn_id = self.work.prompt.turn_id;
        try test_support.runFakePromptWithLifecycle(gateway, &self.deps, config, job, self.hook.lifecycle(alloc));
        self.worker.finishProcessing();
    }

    fn expectOneCompletedTurn(self: *TurnRun, reply: []const u8, queued_after: usize) !void {
        try std.testing.expectEqual(@as(usize, 0), self.deps.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), self.deps.history_turns.items.len);
        try std.testing.expect(self.deps.history_turns.items[0] == .assistant);
        try std.testing.expectEqualStrings(reply, self.deps.history_turns.items[0].assistant.assistant);
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, self.deps.finalized_outcome.?);
        try std.testing.expectEqual(queued_after, self.worker.queuedPromptCount());
    }
};

test "a cancel while a user Stop hook runs keeps the completed answer" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithScript(alloc,
        \\echo ran >> hook.log
        \\printf x > started
        \\sleep 20
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "FIRST_ANSWER" }});
    defer gateway.deinit();
    var canceller: CancelWhenStarts = .{
        .fifo = started_fifo.ptr,
        .guard = &started_guard,
        .cancel = &turn.worker.worker_cancel_requested,
    };
    const thread = try std.Thread.spawn(.{}, CancelWhenStarts.run, .{&canceller});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), canceller.failure);
    try std.testing.expect(!started_guard.fired.load(.seq_cst));
    try std.testing.expect(canceller.fired);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try turn.expectOneCompletedTurn("FIRST_ANSWER", 0);
    const log = try turn.hook.output(alloc, "workspace/hook.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "ran\n"));
}

test "a cancel before a user Stop hook starts skips the hook" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "Stop",
        \\echo ran >> hook.log
        \\
    );
    defer hook.deinit(alloc);
    const completions = [_]FakeCompletion{.{ .content = "CANDIDATE" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.enable_recovery_checkpoint = true;
    deps.cancel_on_settled_checkpoint = &fixture.cancel_flag;

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

    const log = try hook.output(alloc, "workspace/hook.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, log, "ran\n"));
    try std.testing.expectEqual(@as(usize, 1), deps.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expect(deps.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings("CANDIDATE", deps.history_turns.items[0].interrupted.assistant.?);
}

test "a user Stop hook that fails leaves the turn completed" {
    const alloc = std.testing.allocator;
    const scripts = [_][]const u8{
        "echo ran >> hook.log\nprintf '%s' 'broken output'\nexit 4\n",
        "echo ran >> hook.log\nprintf '%s' 'not json'\n",
    };
    for (scripts) |script| {
        var turn: TurnRun = undefined;
        try turn.initWithScript(alloc, script, null);
        defer turn.deinit(alloc);
        var gateway = FakeGateway.init(alloc, &.{.{ .content = "CANDIDATE" }});
        defer gateway.deinit();

        try turn.run(alloc, &gateway);

        try turn.expectOneCompletedTurn("CANDIDATE", 0);
        const log = try turn.hook.output(alloc, "workspace/hook.log");
        defer alloc.free(log);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "ran\n"));
    }
}

test "a steering message during a user Stop hook joins the turn for every final reply" {
    const alloc = std.testing.allocator;
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    const Case = struct { name: []const u8, first: FakeCompletion };
    const cases = [_]Case{
        .{ .name = "plain reply", .first = .{ .content = "First answer" } },
        .{ .name = "provider tool reply", .first = .{
            .content = "First answer",
            .tool_calls = &provider_calls,
            .finish_reason = .stop,
        } },
        .{ .name = "provider tool reply with a streamed start", .first = .{
            .content = "First answer",
            .tool_calls = &provider_calls,
            .streamed_tool_starts = &provider_calls,
            .finish_reason = .stop,
        } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const script =
            \\if [ -e hook.log ]; then echo ran >> hook.log; exit 0; fi
            \\echo ran >> hook.log
            \\printf x > started
            \\sleep 20
            \\
        ;
        var turn: TurnRun = undefined;
        try turn.initWithScript(alloc, script, null);
        defer turn.deinit(alloc);
        const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
        defer alloc.free(started_fifo);
        try testing_fifo.makeFifo(started_fifo.ptr);
        var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
        try started_guard.start(started_fifo.ptr);
        var guard_finished = false;
        defer if (!guard_finished) started_guard.finish();
        var gateway = FakeGateway.init(alloc, &.{ case.first, .{ .content = "Updated answer" } });
        defer gateway.deinit();
        var steer: SteerWhenStarts = .{
            .alloc = alloc,
            .started_fifo = started_fifo.ptr,
            .started_guard = &started_guard,
            .worker = &turn.worker,
            .text = "also check the docs",
        };
        const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&steer});

        try turn.run(alloc, &gateway);
        thread.join();
        started_guard.finish();
        guard_finished = true;

        try std.testing.expectEqual(@as(?anyerror, null), steer.failure);
        try std.testing.expect(!started_guard.fired.load(.seq_cst));
        try std.testing.expect(steer.admitted);
        try std.testing.expect(steer.cut_short);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try test_support.expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "user_steering", "also check the docs" });
        try turn.expectOneCompletedTurn("Updated answer", 0);
        try std.testing.expectEqual(@as(usize, 1), turn.deps.history_turns.items[0].assistant.execution.steering.len);
    }
}

test "a steering message as the user's Stop hook starts joins the turn" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithScript(alloc,
        \\if [ -e hook.log ]; then exit 0; fi
        \\echo ran >> hook.log
        \\printf x > started
        \\sleep 20
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();
    var steer: SteerWhenStarts = .{
        .alloc = alloc,
        .started_fifo = started_fifo.ptr,
        .started_guard = &started_guard,
        .worker = &turn.worker,
        .text = "STEER_AS_USER_STOP_STARTS",
    };
    const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&steer});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), steer.failure);
    try std.testing.expect(!started_guard.fired.load(.seq_cst));
    try std.testing.expect(steer.admitted);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "user_steering", "STEER_AS_USER_STOP_STARTS" });
    try turn.expectOneCompletedTurn("Updated answer", 0);
}

test "a subagent's report as the user's Stop hook starts joins the turn" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithScript(alloc,
        \\if [ ! -e hook.log ]; then
        \\  echo ran >> hook.log
        \\  printf x > started
        \\  cat posted > /dev/null
        \\else
        \\  echo ran >> hook.log
        \\fi
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    const posted_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "posted");
    defer alloc.free(posted_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    try testing_fifo.makeFifo(posted_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var posted_guard: testing_fifo.ReaderGuard = .{ .bound_ms = hook_start_bound_ms };
    try posted_guard.start(posted_fifo.ptr);
    var started_done = false;
    var posted_done = false;
    defer if (!started_done) started_guard.finish();
    defer if (!posted_done) posted_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();
    var report: SteerWhenStarts = .{
        .alloc = alloc,
        .started_fifo = started_fifo.ptr,
        .started_guard = &started_guard,
        .worker = &turn.worker,
        .text = "REPORT_AS_USER_STOP_STARTS",
        .mail = true,
        .posted_fifo = posted_fifo.ptr,
        .posted_guard = &posted_guard,
    };
    const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&report});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    started_done = true;
    posted_guard.finish();
    posted_done = true;

    try std.testing.expectEqual(@as(?anyerror, null), report.failure);
    try std.testing.expect(!started_guard.fired.load(.seq_cst));
    try std.testing.expect(!posted_guard.fired.load(.seq_cst));
    try std.testing.expect(report.admitted);
    try std.testing.expect(!report.cut_short);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 1, &.{ "First answer", "REPORT_AS_USER_STOP_STARTS" });
    try turn.expectOneCompletedTurn("Updated answer", 0);
    const log = try turn.hook.output(alloc, "workspace/hook.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "ran\n"));
}

test "a waiting steering message on the last allowed step stays queued with a user Stop hook" {
    const alloc = std.testing.allocator;
    const provider_calls = [_]ToolCall{.{
        .id = "call_search",
        .name = "perplexity_search",
        .arguments_json = "{}",
        .provider_result = "search result",
        .provenance = .provider_executed,
    }};
    var turn: TurnRun = undefined;
    try turn.initWithScript(alloc,
        \\touch started
        \\
    , 1);
    defer turn.deinit(alloc);
    var steer = test_support.StreamSteer{
        .alloc = alloc,
        .worker = &turn.worker,
        .text = "STEER_DURING_STOP",
    };
    const completions = [_]FakeCompletion{
        .{
            .chunks = &.{"First answer"},
            .content = "First answer",
            .tool_calls = &provider_calls,
            .streamed_tool_starts = &provider_calls,
            .steer_after_tool_starts = &steer,
            .finish_reason = .stop,
        },
        .{ .content = "UNEXPECTED_REQUEST_AFTER_LIMIT" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();

    try turn.run(alloc, &gateway);

    try std.testing.expect(steer.admitted);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, turn.deps.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), turn.worker.queuedPromptCount());
    const started = try turn.hook.output(alloc, "workspace/started");
    defer alloc.free(started);
    try std.testing.expectEqual(@as(usize, 0), started.len);
}

test "a provider-run tool and a malformed call start no user PreToolUse hook" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\echo ran >> pre-tool.log
        \\
    );
    defer hook.deinit(alloc);
    {
        const provider_calls = [_]ToolCall{.{
            .id = "provider_read",
            .name = "read_file",
            .arguments_json = "{\"path\":\"README.md\"}",
            .provider_result = "{\"content\":\"provider result\"}",
            .provenance = .provider_executed,
        }};
        var gateway = FakeGateway.init(alloc, &.{
            .{ .tool_calls = &provider_calls },
            .{ .content = "Final" },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};

        try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

        try std.testing.expectEqual(@as(usize, 0), deps.validated_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), deps.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), deps.executed_names.items.len);
    }
    {
        const malformed_calls = [_]ToolCall{.{
            .id = "malformed_read",
            .name = "read_file",
            .arguments_json = "{}",
            .argument_integrity = .malformed_json,
        }};
        var gateway = FakeGateway.init(alloc, &.{
            .{ .tool_calls = &malformed_calls },
            .{ .content = "Recovered" },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};

        try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

        try std.testing.expectEqual(@as(usize, 0), deps.validated_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), deps.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), deps.executed_names.items.len);
    }
    const log = try hook.output(alloc, "workspace/pre-tool.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, log, "ran\n"));
}

test "a PreToolUse hook deny stops the tool and gives the reason" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\printf '%s' '{"decision":"deny","reason":"NO_ENTRY"}'
        \\
    );
    defer hook.deinit(alloc);
    const calls = [_]ToolCall{toolCall("call_deny", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "after deny" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

    try std.testing.expectEqual(@as(usize, 0), deps.executed_names.items.len);
    try std.testing.expect(deps.system_notices.items.len > 0);
    var found = false;
    for (deps.system_notices.items) |notice| if (std.mem.find(u8, notice, "NO_ENTRY") != null) {
        found = true;
    };
    try std.testing.expect(found);
}

test "a PreToolUse hook sees the exact tool input JSON" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\cat > seen.json
        \\printf '%s' '{"decision":"allow"}'
        \\
    );
    defer hook.deinit(alloc);
    const calls = [_]ToolCall{toolCall("call_input", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

    try std.testing.expectEqual(@as(usize, 1), deps.executed_names.items.len);
    const seen = try hook.output(alloc, "workspace/seen.json");
    defer alloc.free(seen);
    try std.testing.expect(std.mem.find(u8, seen, "\"tool_name\":\"read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, seen, "\"tool_input\":{\"path\":\"README.md\"}") != null);
}

test "a cancel during a user UserPromptSubmit hook sends no request and saves the interrupted prompt" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "UserPromptSubmit",
        \\echo ran >> pre-prompt.log
        \\printf x > started
        \\sleep 20
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "NEVER_SENT" }});
    defer gateway.deinit();
    var canceller: CancelWhenStarts = .{
        .fifo = started_fifo.ptr,
        .guard = &started_guard,
        .cancel = &turn.worker.worker_cancel_requested,
    };
    const thread = try std.Thread.spawn(.{}, CancelWhenStarts.run, .{&canceller});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), canceller.failure);
    try std.testing.expect(!started_guard.fired.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), turn.deps.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), turn.deps.history_turns.items.len);
    try std.testing.expect(turn.deps.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, turn.deps.finalized_outcome.?);
    const log = try turn.hook.output(alloc, "workspace/pre-prompt.log");
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "ran\n") != null);
}

test "a cancel during a user PreToolUse hook starts no tool and kills the hook" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "PreToolUse",
        \\echo ran >> pre-tool-cancel.log
        \\printf x > started
        \\sleep 20
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    const calls = [_]ToolCall{toolCall("call_cancel", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{.{ .tool_calls = &calls }});
    defer gateway.deinit();
    var canceller: CancelWhenStarts = .{
        .fifo = started_fifo.ptr,
        .guard = &started_guard,
        .cancel = &turn.worker.worker_cancel_requested,
    };
    const thread = try std.Thread.spawn(.{}, CancelWhenStarts.run, .{&canceller});

    turn.run(alloc, &gateway) catch |err| try std.testing.expect(err == error.Cancelled or err == error.TestUnexpectedResult);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), canceller.failure);
    try std.testing.expect(!started_guard.fired.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), turn.deps.executed_names.items.len);
    const log = try turn.hook.output(alloc, "workspace/pre-tool-cancel.log");
    defer alloc.free(log);
    try std.testing.expect(std.mem.find(u8, log, "ran\n") != null);
}

test "a steering message during a user UserPromptSubmit hook joins the turn" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "UserPromptSubmit",
        \\echo start >> pre-prompt-steer.log
        \\if [ ! -e passed ]; then touch passed; printf x > started; sleep 20; fi
        \\echo done >> pre-prompt-steer.log
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{ .{ .content = "First answer" }, .{ .content = "Updated answer" } });
    defer gateway.deinit();
    var steer: SteerWhenStarts = .{
        .alloc = alloc,
        .started_fifo = started_fifo.ptr,
        .started_guard = &started_guard,
        .worker = &turn.worker,
        .text = "STEER_DURING_USER_PROMPT_SUBMIT",
    };
    const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&steer});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), steer.failure);
    try std.testing.expect(steer.admitted);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 0, &.{ "user prompt", "user_steering", "STEER_DURING_USER_PROMPT_SUBMIT" });
    try turn.expectOneCompletedTurn("First answer", 0);
    const log = try turn.hook.output(alloc, "workspace/pre-prompt-steer.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "start\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "done\n"));
}

test "a steering message during a user PreToolUse hook waits for the tool phase and joins after the tool" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "PreToolUse",
        \\echo ran >> pre-tool-steer.log
        \\printf x > started
        \\sleep 1
        \\printf '%s' '{"decision":"allow"}'
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    const calls = [_]ToolCall{toolCall("call_steer", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "Updated answer" },
    });
    defer gateway.deinit();
    var steer: SteerWhenStarts = .{
        .alloc = alloc,
        .started_fifo = started_fifo.ptr,
        .started_guard = &started_guard,
        .worker = &turn.worker,
        .text = "STEER_DURING_PRE_TOOL_USE",
    };
    const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&steer});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), steer.failure);
    try std.testing.expect(steer.admitted);
    try std.testing.expectEqual(@as(usize, 1), turn.deps.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 1, &.{ "user_steering", "STEER_DURING_PRE_TOOL_USE" });
    try turn.expectOneCompletedTurn("Updated answer", 0);
}

test "a UserPromptSubmit deny runs again after steering and sends no model request" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "UserPromptSubmit",
        \\echo start >> pre-prompt-deny.log
        \\if [ ! -e passed ]; then touch passed; printf x > started; sleep 20; fi
        \\echo done >> pre-prompt-deny.log
        \\printf '%s' '{"decision":"deny","reason":"NO_AFTER_STEER"}'
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "NEVER_SENT" }});
    defer gateway.deinit();
    var steer: SteerWhenStarts = .{
        .alloc = alloc,
        .started_fifo = started_fifo.ptr,
        .started_guard = &started_guard,
        .worker = &turn.worker,
        .text = "STEER_WITH_DENIED_PROMPT",
    };
    const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&steer});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), steer.failure);
    try std.testing.expect(steer.admitted);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), turn.deps.history_turns.items.len);
    var found = false;
    for (turn.deps.system_notices.items) |notice| if (std.mem.find(u8, notice, "NO_AFTER_STEER") != null) {
        found = true;
    };
    try std.testing.expect(found);
    const log = try turn.hook.output(alloc, "workspace/pre-prompt-deny.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "start\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "done\n"));
}

/// Sends a steering message at the first file read of the turn, which is the check of the hook files.
const SteerAtFirstRead = struct {
    var worker: ?*worker_runtime.WorkerRuntime = null;
    var cut_short = false;

    fn send(_: *std.Io.File.Reader) void {
        const target = worker orelse return;
        worker = null;
        const alloc = std.testing.allocator;
        const prompt = ownedWorkerPrompt(alloc, "STEER_DURING_CHECK") catch return;
        target.admitInteractivePrompt(alloc, prompt) catch return worker_runtime.freeQueuedPrompt(alloc, prompt);
        cut_short = target.isCancelRequested();
    }
};

test "a steering message while fx reads the hook files joins the turn, and the prompt is still checked" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "UserPromptSubmit",
        \\echo ran >> prompt-check.log
        \\
    , null);
    defer turn.deinit(alloc);
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "First answer" }});
    defer gateway.deinit();
    SteerAtFirstRead.worker = &turn.worker;
    SteerAtFirstRead.cut_short = false;
    io_mod.test_after_reader_init = SteerAtFirstRead.send;
    defer io_mod.test_after_reader_init = null;

    try turn.run(alloc, &gateway);

    try std.testing.expect(SteerAtFirstRead.cut_short);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 0, &.{ "user prompt", "user_steering", "STEER_DURING_CHECK" });
    try turn.expectOneCompletedTurn("First answer", 0);
    const log = try turn.hook.output(alloc, "workspace/prompt-check.log");
    defer alloc.free(log);
    try std.testing.expectEqualStrings("ran\n", log);
}

test "a SessionStart hook runs again after steering and adds its context" {
    const alloc = std.testing.allocator;
    var turn: TurnRun = undefined;
    try turn.initWithEventScript(alloc, "SessionStart",
        \\echo start >> session-start-steer.log
        \\if [ ! -e passed ]; then touch passed; printf x > started; sleep 20; fi
        \\echo done >> session-start-steer.log
        \\printf '%s' '{"additional_context":"SESSION_AFTER_STEER"}'
        \\
    , null);
    defer turn.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &turn.hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "First answer" }});
    defer gateway.deinit();
    var steer: SteerWhenStarts = .{
        .alloc = alloc,
        .started_fifo = started_fifo.ptr,
        .started_guard = &started_guard,
        .worker = &turn.worker,
        .text = "STEER_DURING_SESSION_START",
    };
    const thread = try std.Thread.spawn(.{}, SteerWhenStarts.run, .{&steer});

    try turn.run(alloc, &gateway);
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), steer.failure);
    try std.testing.expect(steer.admitted);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 0, &.{ "user prompt", "SESSION_AFTER_STEER", "user_steering", "STEER_DURING_SESSION_START" });
    try turn.expectOneCompletedTurn("First answer", 0);
    const log = try turn.hook.output(alloc, "workspace/session-start-steer.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "start\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "done\n"));
}

test "a steering message during a user PreToolUse hook cancels the tool and continues the turn" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\echo start >> pre-tool-steer-cancel.log
        \\printf x > started
        \\sleep 20
        \\
    );
    defer hook.deinit(alloc);
    const started_fifo = try workspaceFifoPath(alloc, &hook.fixture, "started");
    defer alloc.free(started_fifo);
    try testing_fifo.makeFifo(started_fifo.ptr);
    var started_guard: testing_fifo.WriterGuard = .{ .bound_ms = hook_start_bound_ms };
    try started_guard.start(started_fifo.ptr);
    var guard_finished = false;
    defer if (!guard_finished) started_guard.finish();
    const calls = [_]ToolCall{toolCall("call_steer_cancel", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "Updated answer" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    const steering = [_][]const u8{"STEER_CANCELS_PRE_TOOL_USE"};
    deps.immediate_steering_messages = &steering;
    deps.immediate_steering_cancel_flag = &fixture.cancel_flag;
    var canceller: CancelWhenStarts = .{
        .fifo = started_fifo.ptr,
        .guard = &started_guard,
        .cancel = &fixture.cancel_flag,
    };
    const thread = try std.Thread.spawn(.{}, CancelWhenStarts.run, .{&canceller});

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));
    thread.join();
    started_guard.finish();
    guard_finished = true;

    try std.testing.expectEqual(@as(?anyerror, null), canceller.failure);
    try std.testing.expect(canceller.fired);
    try std.testing.expect(!started_guard.fired.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), deps.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try test_support.expectBodyContainsInOrder(&gateway, 1, &.{ "user_steering", "STEER_CANCELS_PRE_TOOL_USE" });
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, deps.finalized_outcome.?);
    const log = try hook.output(alloc, "workspace/pre-tool-steer-cancel.log");
    defer alloc.free(log);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "start\n"));
}

test "hooks on with no session ID still run a hook with the unsaved ID" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\cat > seen.json
        \\printf '%s' '{"decision":"allow"}'
        \\
    );
    defer hook.deinit(alloc);
    const calls = [_]ToolCall{toolCall("call_no_session", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle = hook.lifecycle(alloc);
    lifecycle.scope.session_id = null;

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), lifecycle);

    try std.testing.expectEqual(@as(usize, 1), deps.executed_names.items.len);
    const seen = try hook.output(alloc, "workspace/seen.json");
    defer alloc.free(seen);
    try std.testing.expect(std.mem.find(u8, seen, "\"session_id\":\"unsaved\"") != null);
}

test "a broken PreToolUse hook gives the model the first line the person sees" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\exit 2
        \\
    );
    defer hook.deinit(alloc);
    const calls = [_]ToolCall{toolCall("call_broken", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "after broken hook" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

    try std.testing.expectEqual(@as(usize, 0), deps.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "Hook test-hook broke, so fx blocked read_file: it exited with code 2.") != null);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "a hook broke") == null);
}

test "a changed PreToolUse hook gives the model the first line the person sees" {
    const alloc = std.testing.allocator;
    var hook = try UserStopHook.initScript(alloc, "PreToolUse",
        \\printf '%s' '{"decision":"allow"}'
        \\
    );
    defer hook.deinit(alloc);
    const file_path = try profile_paths.rootPath(alloc, hook.fixture.home, &.{"hooks.json"});
    defer alloc.free(file_path);
    try io_mod.writeFileAtomic(alloc, file_path, "{\"hooks\":{\"PreToolUse\":[{\"id\":\"test-hook\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"true\"]}]}}");
    const calls = [_]ToolCall{toolCall("call_changed", "read_file", "{\"path\":\"README.md\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "after changed hook" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};

    try test_support.runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), hook.lifecycle(alloc));

    const first_line = "Hook test-hook changed since you trusted it, so fx blocked read_file.";
    try std.testing.expectEqual(@as(usize, 0), deps.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], first_line) != null);
    var found = false;
    for (deps.system_notices.items) |notice| if (std.mem.find(u8, notice, first_line) != null) {
        found = true;
    };
    try std.testing.expect(found);
}
