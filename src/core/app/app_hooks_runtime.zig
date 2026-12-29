//! The one hooks runtime of the fx terminal process: created at start,
//! shared by every chat and subagent, and stopped at exit. Hooks run on the
//! turn's worker, never on the thread that reads keys and draws.

const std = @import("std");
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");
const host_hooks = @import("../../core/hooks_host/hooks.zig");
const types = @import("../shared/types.zig");
const pasted_blocks = @import("../input/pasted_blocks.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const io_mod = @import("../shared/io.zig");
const loop_wake = @import("../agent/loop_wake.zig");
const agents = @import("../agents/agents.zig");

const c_alloc = std.heap.c_allocator;

pub const PromptSnapshot = struct {
    turn_id: u64 = 0,
    sent_text: []u8,
    raw_input: []u8,
    pasted_blocks: []pasted_blocks.PastedBlock,
    image_tokens: []entity_spans.ImageTokenSpan,
    images: []types.ImageAttachment,
    next_paste_id: usize,

    pub fn deinit(self: *PromptSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.sent_text);
        alloc.free(self.raw_input);
        for (self.pasted_blocks) |block| alloc.free(block.text);
        if (self.pasted_blocks.len > 0) alloc.free(self.pasted_blocks);
        if (self.image_tokens.len > 0) alloc.free(self.image_tokens);
        types.freeImageAttachmentSlice(alloc, self.images);
        self.* = undefined;
    }
};

pub fn Runtime(comptime App: type) type {
    return struct {
        const max_pending_notices = 64;

        const PendingNotice = struct {
            session_id: []u8,
            text: []u8,
        };

        const Bridge = struct {
            mutex: std.Io.Mutex = .init,
            pending: std.ArrayList(PendingNotice) = .empty,

            fn deliver(raw: *anyopaque, session_id: []const u8, text: []const u8) void {
                const bridge: *Bridge = @ptrCast(@alignCast(raw));
                const io = io_mod.getIo();
                const sid = c_alloc.dupe(u8, session_id) catch {
                    debug_trace.logf("hooks", "dropped a notification hook notice reason=out_of_memory session={s}", .{session_id});
                    return;
                };
                const body = c_alloc.dupe(u8, text) catch {
                    c_alloc.free(sid);
                    debug_trace.logf("hooks", "dropped a notification hook notice reason=out_of_memory session={s}", .{session_id});
                    return;
                };
                bridge.mutex.lockUncancelable(io);
                defer bridge.mutex.unlock(io);
                if (bridge.pending.items.len >= max_pending_notices) {
                    c_alloc.free(sid);
                    c_alloc.free(body);
                    debug_trace.logf("hooks", "dropped a notification hook notice reason=queue_full session={s} bytes={d}", .{ session_id, text.len });
                    return;
                }
                bridge.pending.append(c_alloc, .{ .session_id = sid, .text = body }) catch {
                    c_alloc.free(sid);
                    c_alloc.free(body);
                    debug_trace.logf("hooks", "dropped a notification hook notice reason=out_of_memory session={s}", .{session_id});
                    return;
                };
                loop_wake.notify();
            }

            fn takeAll(self: *Bridge) std.ArrayList(PendingNotice) {
                const io = io_mod.getIo();
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const taken = self.pending;
                self.pending = .empty;
                return taken;
            }

            fn deinit(self: *Bridge) void {
                const io = io_mod.getIo();
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.pending.items.len > 0) {
                    debug_trace.logf("hooks", "dropped pending notification hook notices count={d} reason=exit", .{self.pending.items.len});
                }
                for (self.pending.items) |entry| {
                    c_alloc.free(entry.session_id);
                    c_alloc.free(entry.text);
                }
                self.pending.deinit(c_alloc);
                self.pending = .empty;
            }
        };

        pub const State = struct {
            hooks: ?*host_hooks.Hooks = null,
            bridge: ?*Bridge = null,
            prompts: std.ArrayList(PromptSnapshot) = .empty,
        };

        fn agentSessionId(agent: anytype) ?[]const u8 {
            if (comptime !@hasField(@TypeOf(agent.*), "session_persistence")) return null;
            return app_session_runtime.Runtime(App).activeSessionId(agent);
        }

        fn chatMatches(agent: anytype, session_id: []const u8) bool {
            if (std.mem.eql(u8, session_id, "unsaved")) {
                if (comptime @hasField(@TypeOf(agent.*), "role")) {
                    if (agent.role != .instance) return false;
                }
                return agentSessionId(agent) == null;
            }
            const active = agentSessionId(agent) orelse return false;
            return std.mem.eql(u8, active, session_id);
        }

        fn deliverNoticeToChat(app: *App, session_id: []const u8, text: []const u8) void {
            const notice: types.SemanticNotice = .{
                .topic = "hooks",
                .tone = .warning,
                .body = text,
            };
            if (comptime @hasField(App, "main_agent")) {
                const main_open = if (comptime @hasField(App, "instances") and @hasField(@TypeOf(app.instances), "first_open"))
                    app.instances.first_open
                else
                    true;
                if (main_open and chatMatches(&app.main_agent, session_id)) {
                    app.main_agent.worker.pushEvent(c_alloc, .{ .semantic_notice = &notice }) catch |err| {
                        debug_trace.logf("hooks", "dropped a notification hook notice session={s}: {s}", .{ session_id, @errorName(err) });
                    };
                    return;
                }
            }
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (!chatMatches(&child.agent, session_id)) continue;
                    child.agent.worker.pushEvent(c_alloc, .{ .semantic_notice = &notice }) catch |err| {
                        debug_trace.logf("hooks", "dropped a notification hook notice session={s}: {s}", .{ session_id, @errorName(err) });
                    };
                    return;
                }
            }
            debug_trace.logf("hooks", "dropped a notification hook notice: chat session={s} is not open", .{session_id});
        }

        /// Takes the notices that Notification hooks left for the main loop.
        pub fn drainNotices(app: *App) void {
            if (comptime !experiment_build.included or host_target.is_wasm) return;
            if (comptime !@hasField(App, "hooks")) return;
            const bridge = app.hooks.bridge orelse return;
            var taken = bridge.takeAll();
            defer {
                for (taken.items) |entry| {
                    c_alloc.free(entry.session_id);
                    c_alloc.free(entry.text);
                }
                taken.deinit(c_alloc);
            }
            for (taken.items) |entry| deliverNoticeToChat(app, entry.session_id, entry.text);
        }

        pub fn capturePrompt(app: *App, agent: anytype, sent_text: []const u8) !PromptSnapshot {
            const a = app.alloc;
            const raw = app.input_runtime.edit_state.input.items;
            const macro = try a.dupe(u8, sent_text);
            errdefer a.free(macro);
            const raw_copy = try a.dupe(u8, raw);
            errdefer a.free(raw_copy);
            const blocks_src = app.input_runtime.entities.pasted_blocks.items;
            const blocks = try a.alloc(pasted_blocks.PastedBlock, blocks_src.len);
            var blocks_copied: usize = 0;
            errdefer {
                for (blocks[0..blocks_copied]) |block| a.free(block.text);
                if (blocks.len > 0) a.free(blocks);
            }
            for (blocks_src, 0..) |block, index| {
                blocks[index] = .{
                    .id = block.id,
                    .text = try a.dupe(u8, block.text),
                    .line_count = block.line_count,
                    .span = block.span,
                };
                blocks_copied += 1;
            }
            const tokens = try a.dupe(entity_spans.ImageTokenSpan, app.input_runtime.entities.image_tokens.items);
            errdefer if (tokens.len > 0) a.free(tokens);
            const images = try types.dupeImageAttachmentSlice(a, agent.pending_images.items);
            return .{
                .sent_text = macro,
                .raw_input = raw_copy,
                .pasted_blocks = blocks,
                .image_tokens = tokens,
                .images = images,
                .next_paste_id = app.input_runtime.entities.next_paste_id,
            };
        }

        pub fn keepPrompt(app: *App, turn_id: u64, snapshot_in: PromptSnapshot) void {
            if (comptime !@hasField(App, "hooks")) {
                var snapshot = snapshot_in;
                snapshot.deinit(app.alloc);
                return;
            }
            if (turn_id == 0) {
                var snapshot = snapshot_in;
                debug_trace.logf("hooks", "dropped prompt snapshot turn=0 reason=no_turn bytes={d} images={d}", .{ snapshot.raw_input.len, snapshot.images.len });
                snapshot.deinit(app.alloc);
                return;
            }
            var snapshot = snapshot_in;
            snapshot.turn_id = turn_id;
            const prompts = &app.hooks.prompts;
            if (prompts.items.len >= 16) {
                var oldest = prompts.orderedRemove(0);
                debug_trace.logf("hooks", "dropped prompt snapshot turn={d} reason=queue_full bytes={d} images={d}", .{ oldest.turn_id, oldest.raw_input.len, oldest.images.len });
                oldest.deinit(app.alloc);
            }
            prompts.append(app.alloc, snapshot) catch {
                debug_trace.logf("hooks", "dropped prompt snapshot turn={d} reason=out_of_memory bytes={d} images={d}", .{ snapshot.turn_id, snapshot.raw_input.len, snapshot.images.len });
                snapshot.deinit(app.alloc);
            };
        }

        pub fn discardPrompt(app: *App, snapshot_in: PromptSnapshot) void {
            var snapshot = snapshot_in;
            debug_trace.logf("hooks", "dropped prompt snapshot reason=no_turn bytes={d} images={d}", .{ snapshot.raw_input.len, snapshot.images.len });
            snapshot.deinit(app.alloc);
        }

        pub fn takePrompt(app: *App, turn_id: u64) ?PromptSnapshot {
            if (comptime !@hasField(App, "hooks")) return null;
            const prompts = app.hooks.prompts.items;
            var index: usize = 0;
            while (index < prompts.len) : (index += 1) {
                if (prompts[index].turn_id == turn_id) return app.hooks.prompts.orderedRemove(index);
            }
            return null;
        }

        pub fn dropPrompt(app: *App, turn_id: u64) void {
            if (comptime !@hasField(App, "hooks")) return;
            var index: usize = 0;
            while (index < app.hooks.prompts.items.len) {
                if (app.hooks.prompts.items[index].turn_id == turn_id) {
                    var dropped = app.hooks.prompts.orderedRemove(index);
                    dropped.deinit(app.alloc);
                    continue;
                }
                index += 1;
            }
        }

        pub fn deinitPrompts(app: *App) void {
            if (comptime !@hasField(App, "hooks")) return;
            for (app.hooks.prompts.items) |*snapshot| snapshot.deinit(app.alloc);
            app.hooks.prompts.deinit(app.alloc);
            app.hooks.prompts = .empty;
        }

        pub fn install(app: *App, hooks_enabled: bool, home: ?[]const u8) !void {
            if (comptime !experiment_build.included or host_target.is_wasm) return;
            if (comptime @hasField(App, "hooks")) {
                if (app.hooks.hooks != null) return;
                const bridge = try app.alloc.create(Bridge);
                errdefer app.alloc.destroy(bridge);
                bridge.* = .{};
                const hooks = try app.alloc.create(host_hooks.Hooks);
                errdefer app.alloc.destroy(hooks);
                hooks.* = try host_hooks.Hooks.init(app.alloc, .{
                    .enabled = hooks_enabled,
                    .home = home,
                    .place = .terminal,
                    .notice_sink = .{ .ctx = bridge, .deliver = Bridge.deliver },
                });
                app.hooks.bridge = bridge;
                app.hooks.hooks = hooks;
            }
        }

        pub fn hooksPtr(app: *App) ?*host_hooks.Hooks {
            if (comptime !experiment_build.included or host_target.is_wasm) return null;
            if (comptime @hasField(App, "hooks")) return app.hooks.hooks;
            return null;
        }

        pub fn enabled(app: *App) bool {
            const hooks = hooksPtr(app) orelse return false;
            return hooks.enabled;
        }

        pub fn deinit(app: *App) void {
            if (comptime !experiment_build.included or host_target.is_wasm) return;
            if (comptime @hasField(App, "hooks")) {
                deinitPrompts(app);
                if (app.hooks.hooks) |hooks| {
                    hooks.deinit();
                    app.alloc.destroy(hooks);
                    app.hooks.hooks = null;
                }
                if (app.hooks.bridge) |bridge| {
                    bridge.deinit();
                    app.alloc.destroy(bridge);
                    app.hooks.bridge = null;
                }
            }
        }
    };
}

test "app_hooks_runtime.install reports an allocation error instead of leaving hooks off" {
    const TestApp = struct {
        alloc: std.mem.Allocator,
        hooks: Runtime(@This()).State = .{},
        main_agent: struct {
            worker: struct {
                fn pushEvent(_: *@This(), _: std.mem.Allocator, _: anytype) !void {}
            } = .{},
        } = .{},
    };
    for (0..4) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var app: TestApp = .{ .alloc = failing.allocator() };
        try std.testing.expectError(error.OutOfMemory, Runtime(TestApp).install(&app, true, "/tmp"));
        try std.testing.expect(app.hooks.hooks == null);
        try std.testing.expect(app.hooks.bridge == null);
    }
}

test "app_hooks_runtime keeps prompt snapshots by turn ID, not by text" {
    const alloc = std.testing.allocator;
    const TestApp = struct {
        alloc: std.mem.Allocator,
        hooks: Runtime(@This()).State = .{},
        main_agent: struct {
            worker: struct {
                fn pushEvent(_: *@This(), _: std.mem.Allocator, _: anytype) !void {}
            } = .{},
        } = .{},
    };
    var app: TestApp = .{ .alloc = alloc };
    defer Runtime(TestApp).deinitPrompts(&app);
    const make = struct {
        fn snapshot(a: std.mem.Allocator, image_name: []const u8) !PromptSnapshot {
            const images = try a.alloc(types.ImageAttachment, 1);
            images[0] = .{
                .id = 1,
                .path = try a.dupe(u8, image_name),
                .media_type = try a.dupe(u8, "image/png"),
            };
            return .{
                .sent_text = try a.dupe(u8, "look [Image #1]"),
                .raw_input = try a.dupe(u8, "look [Image #1]"),
                .pasted_blocks = &.{},
                .image_tokens = &.{},
                .images = images,
                .next_paste_id = 1,
            };
        }
    };
    Runtime(TestApp).keepPrompt(&app, 10, try make.snapshot(alloc, "image-A.png"));
    Runtime(TestApp).keepPrompt(&app, 11, try make.snapshot(alloc, "image-B.png"));
    var second = Runtime(TestApp).takePrompt(&app, 11).?;
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings("image-B.png", second.images[0].path);
    Runtime(TestApp).dropPrompt(&app, 10);
    try std.testing.expect(Runtime(TestApp).takePrompt(&app, 10) == null);
}

test "app_hooks_runtime notification bridge survives 200 chats closing while hooks deliver" {
    const alloc = std.testing.allocator;
    const Child = struct {
        agent: agents.Agent = .{},
    };
    const TestApp = struct {
        alloc: std.mem.Allocator,
        hooks: Runtime(@This()).State = .{},
        main_agent: agents.Agent = .{},
        child_agents: std.ArrayList(*Child) = .empty,
    };
    const Thread = struct {
        fn run(sink: host_hooks.NoticeSink) void {
            for (0..16) |_| sink.deliver(sink.ctx, "closed-session", "broken Notification hook");
        }
    };
    for (0..200) |_| {
        var app: TestApp = .{ .alloc = alloc };
        try Runtime(TestApp).install(&app, true, "/tmp");
        const child = try alloc.create(Child);
        child.* = .{};
        try app.child_agents.append(alloc, child);
        const sink = app.hooks.hooks.?.notice_sink.?;
        const thread = try std.Thread.spawn(.{}, Thread.run, .{sink});
        @call(.auto, std.Thread.yield, .{}) catch {};
        alloc.destroy(child);
        app.child_agents.clearRetainingCapacity();
        thread.join();
        Runtime(TestApp).drainNotices(&app);
        Runtime(TestApp).deinit(&app);
        app.child_agents.deinit(alloc);
    }
}
