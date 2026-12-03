//! Runs `/mods` commands off the UI thread and queues output notices for the
//! transcript (`RULES.md` R2.1, R3.9). Native builds only (`build_options.libfx`).

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const command_lex = @import("../shell_command/command_lex.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const mod_verbs = if (build_options.libfx) struct {} else @import("../mods/verbs.zig");

const Allocator = std.mem.Allocator;

pub const ModNotice = struct {
    text: []u8,
    warning: bool,
};

pub const State = struct {
    sink_mutex: std.Io.Mutex = .init,
    notices: std.ArrayList(ModNotice) = .empty,
    /// Owns all background `/mods` tasks; `stop` cancels and awaits it before
    /// draining notices so no task touches freed `State` (`tests/tla/mods/ModJobs.tla`, `RULES.md` R3.9).
    jobs: std.Io.Group = .init,
    closing: std.atomic.Value(bool) = .init(false),
    skills_refresh_needed: std.atomic.Value(bool) = .init(false),
    mcp_reload_needed: std.atomic.Value(bool) = .init(false),

    pub fn pushNotice(self: *State, text: []u8, warning: bool) void {
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        if (self.closing.load(.acquire)) {
            std.heap.c_allocator.free(text);
            return;
        }
        self.notices.append(std.heap.c_allocator, .{ .text = text, .warning = warning }) catch {
            std.heap.c_allocator.free(text);
        };
    }

    pub fn takeNotices(self: *State) []ModNotice {
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        return self.notices.toOwnedSlice(std.heap.c_allocator) catch &.{};
    }

    pub fn takeSkillsRefresh(self: *State) bool {
        return self.skills_refresh_needed.swap(false, .acq_rel);
    }

    pub fn takeMcpReload(self: *State) bool {
        return self.mcp_reload_needed.swap(false, .acq_rel);
    }

    pub fn runVerbs(self: *State, home: []const u8, rest: []const u8) !void {
        if (comptime build_options.libfx) return;
        if (self.closing.load(.acquire)) return;
        const a = std.heap.c_allocator;
        var argv = command_lex.tokenize_argv(a, rest) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                self.pushNotice(try a.dupe(u8, "/mods: that command line has an unmatched quote or a character fx does not take here."), true);
                return;
            },
        };
        defer argv.deinit(a);
        const args = try a.alloc([]const u8, argv.tokens.len);
        defer a.free(args);
        for (argv.tokens, args) |t, *arg| arg.* = t.value;
        return self.startVerbs(home, args);
    }

    fn startVerbs(self: *State, home: []const u8, args: []const []const u8) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        if (self.closing.load(.acquire)) return;
        const a = std.heap.c_allocator;
        const job = try a.create(VerbJob);
        errdefer a.destroy(job);
        job.* = .{ .state = self };
        errdefer job.free();

        const owned = try a.alloc([]const u8, args.len);
        @memset(owned, "");
        job.args = owned;
        for (args, owned) |arg, *copy| copy.* = try a.dupe(u8, arg);
        job.home = try a.dupe(u8, home);

        try self.jobs.concurrent(io_mod.getIo(), VerbJob.run, .{job});
    }

    pub fn deinit(self: *State) void {
        self.stop();
    }

    /// Cancels and awaits every running `/mods` job, then drains and frees any
    /// remaining notices (`tests/tla/mods/ModJobs.tla` `NoUseAfterFree`, `NoLateNotice`).
    fn stop(self: *State) void {
        self.closing.store(true, .release);
        self.jobs.cancel(io_mod.getIo());
        const remaining = self.takeNotices();
        if (remaining.len > 0) debug_trace.logf("mods", "event=notices_dropped count={d} reason=exit", .{remaining.len});
        for (remaining) |n| std.heap.c_allocator.free(n.text);
        std.heap.c_allocator.free(remaining);
    }

    const VerbJob = struct {
        state: *State,
        args: []const []const u8 = &.{},
        home: []const u8 = "",

        fn free(job: *VerbJob) void {
            const a = std.heap.c_allocator;
            for (job.args) |arg| a.free(arg);
            a.free(job.args);
            a.free(job.home);
        }

        fn run(job: *VerbJob) void {
            const a = std.heap.c_allocator;
            const self = job.state;
            const args = job.args;
            defer {
                job.free();
                a.destroy(job);
            }
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var err: std.Io.Writer.Allocating = .init(a);
            defer err.deinit();
            var changed = false;
            _ = mod_verbs.run(.{
                .gpa = a,
                .out = &out.writer,
                .err = &err.writer,
                .surface = .shell,
                .home = job.home,
                .cancel = &self.closing,
                .changed = &changed,
            }, args);
            if (changed and !self.closing.load(.acquire)) {
                self.skills_refresh_needed.store(true, .release);
                self.mcp_reload_needed.store(true, .release);
            }
            for ([_]*std.Io.Writer.Allocating{ &out, &err }, [_]bool{ false, true }) |w, warning| {
                const text = std.mem.trimEnd(u8, w.written(), "\n");
                if (text.len == 0) continue;
                self.pushNotice(a.dupe(u8, text) catch continue, warning);
            }
        }
    };
};

test "app_mods_runtime queues and drains notices" {
    var state: State = .{};
    defer state.deinit();

    const copy = try std.heap.c_allocator.dupe(u8, "Installed glm (1.0.0).");
    state.pushNotice(copy, false);
    const notices = state.takeNotices();
    defer {
        for (notices) |n| std.heap.c_allocator.free(n.text);
        std.heap.c_allocator.free(notices);
    }
    try std.testing.expectEqual(@as(usize, 1), notices.len);
    try std.testing.expect(!notices[0].warning);
    try std.testing.expectEqualStrings("Installed glm (1.0.0).", notices[0].text);
}

test "app_mods_runtime drops notices pushed after stop and waits for running jobs" {
    const TaskCtx = struct {
        state: *State,
        started: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            ctx.started.store(true, .release);
            const deadline = io_mod.milliTimestamp() + 5_000;
            while (!ctx.state.closing.load(.acquire)) {
                if (io_mod.milliTimestamp() >= deadline) return;
                // Test poll: an interrupted sleep only checks `closing` sooner.
                io_mod.getIo().sleep(.fromMilliseconds(5), .awake) catch {};
            }
            ctx.state.pushNotice(std.heap.c_allocator.dupe(u8, "late job notice") catch return, false);
            ctx.finished.store(true, .release);
        }
    };

    var state: State = .{};
    var task_ctx: TaskCtx = .{ .state = &state };
    try state.jobs.concurrent(io_mod.getIo(), TaskCtx.run, .{&task_ctx});
    const started_deadline = io_mod.milliTimestamp() + 5_000;
    while (!task_ctx.started.load(.acquire)) {
        if (io_mod.milliTimestamp() >= started_deadline) {
            state.stop();
            return error.TestWorkerDidNotStart;
        }
        // Test poll: an interrupted sleep only checks `started` sooner.
        io_mod.getIo().sleep(.fromMilliseconds(2), .awake) catch {};
    }

    state.stop();
    try std.testing.expect(state.closing.load(.acquire));
    try std.testing.expect(task_ctx.finished.load(.acquire));

    state.pushNotice(try std.heap.c_allocator.dupe(u8, "late notice"), false);
    const after_close = state.takeNotices();
    defer {
        for (after_close) |n| std.heap.c_allocator.free(n.text);
        std.heap.c_allocator.free(after_close);
    }
    try std.testing.expectEqual(@as(usize, 0), after_close.len);
}

test "app_mods_runtime records skills refresh only on a successful mod change" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "src");
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "src/mod.json",
        .data = "{\"name\":\"glm\",\"version\":\"1.0.0\"}",
    });
    const home = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home);
    const src = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "src");
    defer std.testing.allocator.free(src);

    var state: State = .{};
    defer state.deinit();

    const add_cmd = try std.testing.allocator.print("add {s} --yes", .{src});
    defer std.testing.allocator.free(add_cmd);
    try state.runVerbs(home, add_cmd);
    state.jobs.await(io_mod.getIo()) catch |err| switch (err) {
        error.Canceled => {},
    };
    try std.testing.expect(state.takeSkillsRefresh());
    try std.testing.expect(!state.takeSkillsRefresh());
    try std.testing.expect(state.takeMcpReload());
    try std.testing.expect(!state.takeMcpReload());

    // A non-mutating command (`list`) does not request a skill or MCP reload.
    try state.runVerbs(home, "list");
    state.jobs.await(io_mod.getIo()) catch |err| switch (err) {
        error.Canceled => {},
    };
    try std.testing.expect(!state.takeSkillsRefresh());
    try std.testing.expect(!state.takeMcpReload());
}
