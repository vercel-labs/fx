//! The terminal's `--effort` launch flag meets the model's levels before the
//! session's first prompt goes out, as fx ask's and fx acp's `--effort` do
//! before their first request (`model_capabilities.chosenEffortRejection`).
//! It waits for that prompt, not for the launch, because the model catalog
//! loads after the first frame; a launch that waited for it would start
//! slower.
const std = @import("std");
const types = @import("../shared/types.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// What happens to the prompt the person just submitted.
pub const Outcome = enum {
    /// It goes out.
    send,
    /// It stays in the composer, and nothing is sent.
    keep,
};

pub fn Runtime(comptime App: type) type {
    return struct {
        /// Checks `agent`'s launch `--effort` against `model`'s levels once,
        /// before its first prompt. An effort the model does not list is
        /// dropped for the session's own, and a notice says which one the next
        /// prompt uses; a catalog that has not loaded yet keeps the prompt
        /// until it has. A catalog that cannot be read cannot name the levels,
        /// so the flag stands.
        pub fn beforePrompt(app: *App, agent: anytype, model: []const u8) !Outcome {
            const persistence = &agent.session_persistence;
            const effort = persistence.process_effort_override orelse return .send;
            if (persistence.process_effort_checked) return .send;
            // The person's latest choice wins. An effort chosen since the
            // launch, with /effort, Ctrl+T or the settings, replaced the
            // launch's, and was checked against the model when it was chosen,
            // so the launch's has nothing left to check.
            if (!agent.effort.eql(effort)) {
                debug_trace.logf("effort", "launch effort dropped effort={s} reason=replaced_by_a_later_choice", .{effort.label()});
                persistence.process_effort_override = null;
                persistence.process_effort_checked = true;
                return .send;
            }
            // A turn that runs already, such as a resumed one, took its effort
            // when it started, so text typed into it is steering, loaded
            // catalog or not: it joins the turn at once, and the check waits
            // for the next prompt that starts a turn. A manual /compact is not
            // a turn, and a prompt typed during it starts one.
            if (agent.worker.isProcessing() and agent.worker.contextCompactionStatus() != .running) return .send;
            if (!app.isModelCacheReady()) {
                if (app.isModelCacheFailed()) {
                    persistence.process_effort_checked = true;
                    return .send;
                }
                app.ensureModelCache();
                try app.writeDomainNotice(.{
                    .topic = "effort",
                    .tone = .neutral,
                    .body = "fx is still reading the model's effort levels for --effort; send the prompt again in a moment.",
                }, true);
                return .keep;
            }
            persistence.process_effort_checked = true;
            const capabilities = app.resolvedModelCapabilitiesOf(agent, model);
            const rejection = try model_capabilities.chosenEffortRejection(app.alloc, capabilities, effort, model) orelse return .send;
            defer app.alloc.free(rejection);
            const own: types.ReasoningEffort = if (persistence.session_preferences) |preferences| preferences.effort else .auto;
            debug_trace.logf("effort", "launch effort dropped effort={s} reason=model_does_not_list_it next={s}", .{ effort.label(), own.label() });
            persistence.process_effort_override = null;
            agent.effort = own;
            agent.worker.syncQueuedPromptEffort(own);
            const body = try refusalText(app.alloc, rejection, own);
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "effort", .tone = .warning, .body = body }, true);
            app.shell.render_requests.request(.footer);
            return .keep;
        }
    };
}

/// The refusal, and the effort the next prompt uses instead. Caller owns it.
fn refusalText(alloc: std.mem.Allocator, rejection: []const u8, own: types.ReasoningEffort) ![]u8 {
    if (own.isDefault()) return alloc.print("{s}. The next prompt uses the model's default effort.", .{rejection});
    return alloc.print("{s}. The next prompt uses {s}.", .{ rejection, own.displayLabel() });
}

const TestCatalog = enum { loading, ready, failed };
const TestWork = enum { idle, turn, compaction };

const TestApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    catalog: TestCatalog,
    warmups: usize = 0,
    notices: std.ArrayList(types.NoticeTone) = .empty,
    shell: struct {
        render_requests: struct {
            pub fn request(_: *@This(), _: anytype) void {}
        } = .{},
    } = .{},

    pub fn isModelCacheReady(self: *TestApp) bool {
        return self.catalog == .ready;
    }

    pub fn isModelCacheFailed(self: *TestApp) bool {
        return self.catalog == .failed;
    }

    pub fn ensureModelCache(self: *TestApp) void {
        self.warmups += 1;
    }

    pub fn writeDomainNotice(self: *TestApp, notice: types.SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, notice.tone);
    }

    pub fn resolvedModelCapabilitiesOf(_: *TestApp, _: anytype, _: []const u8) model_capabilities.Capabilities {
        return .{ .reasoning_efforts = .fromSlice(&.{ .literal("low"), .literal("medium"), .literal("high") }) };
    }
};

const TestAgent = struct {
    session_persistence: struct {
        process_effort_override: ?types.ReasoningEffort,
        process_effort_checked: bool = false,
        session_preferences: ?struct { effort: types.ReasoningEffort } = .{ .effort = .literal("low") },
    },
    effort: types.ReasoningEffort,
    worker: struct {
        work: TestWork,
        synced: ?types.ReasoningEffort = null,

        pub fn isProcessing(self: *@This()) bool {
            return self.work != .idle;
        }

        pub fn contextCompactionStatus(self: *@This()) enum { idle, queued, running } {
            return if (self.work == .compaction) .running else .idle;
        }

        pub fn syncQueuedPromptEffort(self: *@This(), effort: types.ReasoningEffort) void {
            self.synced = effort;
        }
    },
};

const TestRun = struct {
    outcome: Outcome,
    checked: bool,
    override: ?types.ReasoningEffort,
    effort: types.ReasoningEffort,
    warmups: usize,
    notice: ?types.NoticeTone,
};

fn runLaunchCheck(catalog: TestCatalog, work: TestWork, launch: types.ReasoningEffort) !TestRun {
    var app: TestApp = .{ .catalog = catalog };
    defer app.notices.deinit(app.alloc);
    var agent: TestAgent = .{
        .session_persistence = .{ .process_effort_override = launch },
        .effort = launch,
        .worker = .{ .work = work },
    };
    const outcome = try Runtime(TestApp).beforePrompt(&app, &agent, "test/cap-model");
    try std.testing.expect(app.notices.items.len <= 1);
    return .{
        .outcome = outcome,
        .checked = agent.session_persistence.process_effort_checked,
        .override = agent.session_persistence.process_effort_override,
        .effort = agent.effort,
        .warmups = app.warmups,
        .notice = if (app.notices.items.len == 1) app.notices.items[0] else null,
    };
}

test "text typed into a running turn goes out past an unchecked launch effort, loaded catalog or not" {
    for ([_]TestCatalog{ .loading, .ready, .failed }) |catalog| {
        const run = try runLaunchCheck(catalog, .turn, .literal("xhigh"));
        try std.testing.expectEqual(Outcome.send, run.outcome);
        // The check waits for the next prompt that starts a turn.
        try std.testing.expect(!run.checked);
        try std.testing.expectEqual(@as(?types.ReasoningEffort, .literal("xhigh")), run.override);
        try std.testing.expectEqual(@as(?types.NoticeTone, null), run.notice);
    }
}

test "a prompt that starts a turn meets the launch effort check" {
    const refused = try runLaunchCheck(.ready, .idle, .literal("xhigh"));
    try std.testing.expectEqual(Outcome.keep, refused.outcome);
    try std.testing.expect(refused.checked);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), refused.override);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), refused.effort);
    try std.testing.expectEqual(@as(?types.NoticeTone, .warning), refused.notice);

    const listed = try runLaunchCheck(.ready, .idle, .literal("high"));
    try std.testing.expectEqual(Outcome.send, listed.outcome);
    try std.testing.expect(listed.checked);
    try std.testing.expectEqual(@as(?types.NoticeTone, null), listed.notice);

    const loading = try runLaunchCheck(.loading, .idle, .literal("xhigh"));
    try std.testing.expectEqual(Outcome.keep, loading.outcome);
    try std.testing.expect(!loading.checked);
    try std.testing.expectEqual(@as(usize, 1), loading.warmups);
    try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), loading.notice);

    // A catalog that cannot be read cannot name the levels, so the flag stands.
    const failed = try runLaunchCheck(.failed, .idle, .literal("xhigh"));
    try std.testing.expectEqual(Outcome.send, failed.outcome);
    try std.testing.expect(failed.checked);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, .literal("xhigh")), failed.override);
}

test "a prompt typed during a manual /compact meets the launch effort check, because it starts a turn" {
    const refused = try runLaunchCheck(.ready, .compaction, .literal("xhigh"));
    try std.testing.expectEqual(Outcome.keep, refused.outcome);
    try std.testing.expectEqual(@as(?types.NoticeTone, .warning), refused.notice);

    const loading = try runLaunchCheck(.loading, .compaction, .literal("xhigh"));
    try std.testing.expectEqual(Outcome.keep, loading.outcome);
    try std.testing.expectEqual(@as(?types.NoticeTone, .neutral), loading.notice);
}

test "an effort chosen after the launch replaces the launch effort, with nothing left to check" {
    var app: TestApp = .{ .catalog = .ready };
    defer app.notices.deinit(app.alloc);
    var agent: TestAgent = .{
        .session_persistence = .{ .process_effort_override = .literal("xhigh") },
        .effort = .literal("low"),
        .worker = .{ .work = .idle },
    };
    try std.testing.expectEqual(Outcome.send, try Runtime(TestApp).beforePrompt(&app, &agent, "test/cap-model"));
    try std.testing.expect(agent.session_persistence.process_effort_checked);
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), agent.session_persistence.process_effort_override);
    try std.testing.expectEqual(types.ReasoningEffort.literal("low"), agent.effort);
    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
}

test "a refused launch effort names the effort the next prompt uses" {
    const alloc = std.testing.allocator;
    const named = try refusalText(alloc, "Reasoning effort \"xhigh\" is not available for model \"m\" (available: low, high)", .literal("high"));
    defer alloc.free(named);
    try std.testing.expectEqualStrings("Reasoning effort \"xhigh\" is not available for model \"m\" (available: low, high). The next prompt uses high.", named);
    const default = try refusalText(alloc, "Reasoning effort is unavailable for the active model", .auto);
    defer alloc.free(default);
    try std.testing.expectEqualStrings("Reasoning effort is unavailable for the active model. The next prompt uses the model's default effort.", default);
}
