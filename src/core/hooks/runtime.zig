const std = @import("std");
const builtin = @import("builtin");
const collections = @import("../shared/collections.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const definitions = @import("definitions.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;

const HookEvent = definitions.HookKind;

const RegisteredHook = struct {
    event: HookEvent,
    name: []u8,
    ctx: *anyopaque,
};

const RegisteredStopHandler = if (builtin.is_test) struct {
    hook: RegisteredHook,
    run: *const fn (
        ctx: *anyopaque,
        input: definitions.StopInput,
    ) definitions.HandlerError!definitions.StopAction,
} else void;

fn RegisteredSideEffectHandler(comptime Input: type) type {
    return struct {
        hook: RegisteredHook,
        run: *const fn (*anyopaque, Input) definitions.HandlerError!void,
    };
}

const RegisteredPostTurnEndHandler = RegisteredSideEffectHandler(definitions.PostTurnEndInput);
const RegisteredAttentionRequiredHandler = RegisteredSideEffectHandler(definitions.AttentionRequiredInput);

pub const Runtime = struct {
    alloc: Allocator,
    stop_handlers: if (builtin.is_test) collections.List(RegisteredStopHandler) else void = if (builtin.is_test) .empty else {},
    post_turn_end_handlers: collections.List(RegisteredPostTurnEndHandler) = .empty,
    attention_required_handlers: collections.List(RegisteredAttentionRequiredHandler) = .empty,
    frozen: bool = false,

    pub fn init(alloc: Allocator) Runtime {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Runtime) void {
        if (comptime builtin.is_test) {
            deinitRegisteredHooks(self.alloc, self.stop_handlers.items);
            self.stop_handlers.deinit(self.alloc);
        }
        deinitRegisteredHooks(self.alloc, self.post_turn_end_handlers.items);
        self.post_turn_end_handlers.deinit(self.alloc);
        deinitRegisteredHooks(self.alloc, self.attention_required_handlers.items);
        self.attention_required_handlers.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn registerStop(
        self: *Runtime,
        handler: definitions.StopHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        if (comptime !builtin.is_test) @compileError("registerStop is test-only");
        try self.validateRegistration(
            .stop,
            handler.name,
            self.stop_handlers.items,
        );

        const hook = try self.copyHook(.stop, handler.name, handler.ctx);
        errdefer self.alloc.free(hook.name);
        try self.stop_handlers.append(self.alloc, .{
            .hook = hook,
            .run = handler.run,
        });
    }

    pub fn registerPostTurnEnd(
        self: *Runtime,
        handler: definitions.PostTurnEndHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.registerSideEffect(
            .post_turn_end,
            handler,
            &self.post_turn_end_handlers,
        );
    }

    pub fn registerAttentionRequired(
        self: *Runtime,
        handler: definitions.AttentionRequiredHandler,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.registerSideEffect(
            .attention_required,
            handler,
            &self.attention_required_handlers,
        );
    }

    fn registerSideEffect(
        self: *Runtime,
        event: HookEvent,
        handler: anytype,
        registered_handlers: anytype,
    ) (Allocator.Error || definitions.RegistrationError)!void {
        try self.validateRegistration(event, handler.name, registered_handlers.items);
        const hook = try self.copyHook(event, handler.name, handler.ctx);
        errdefer self.alloc.free(hook.name);
        try registered_handlers.append(self.alloc, .{
            .hook = hook,
            .run = handler.run,
        });
    }

    pub fn freeze(self: *Runtime) RuntimeView {
        self.frozen = true;
        return self.currentView();
    }

    fn currentView(self: *const Runtime) RuntimeView {
        return .{
            .stop_handlers = if (builtin.is_test) self.stop_handlers.items else {},
            .post_turn_end_handlers = self.post_turn_end_handlers.items,
            .attention_required_handlers = self.attention_required_handlers.items,
        };
    }

    fn validateRegistration(
        self: *const Runtime,
        event: HookEvent,
        name: []const u8,
        registered_handlers: anytype,
    ) definitions.RegistrationError!void {
        if (self.frozen) return error.RuntimeFrozen;
        try validateHandlerName(name);
        for (registered_handlers) |registered| {
            std.debug.assert(registered.hook.event == event);
            if (std.mem.eql(u8, registered.hook.name, name)) return error.DuplicateHandlerName;
        }
    }

    fn copyHook(
        self: *Runtime,
        event: HookEvent,
        name: []const u8,
        ctx: *anyopaque,
    ) Allocator.Error!RegisteredHook {
        return .{
            .event = event,
            .name = try self.alloc.dupe(u8, name),
            .ctx = ctx,
        };
    }
};

pub const RuntimeView = struct {
    stop_handlers: if (builtin.is_test) []const RegisteredStopHandler else void,
    post_turn_end_handlers: []const RegisteredPostTurnEndHandler,
    attention_required_handlers: []const RegisteredAttentionRequiredHandler,

    pub fn empty() RuntimeView {
        return .{
            .stop_handlers = if (builtin.is_test) &.{} else {},
            .post_turn_end_handlers = &.{},
            .attention_required_handlers = &.{},
        };
    }

    pub fn hasPreToolUse(self: RuntimeView) bool {
        _ = self;
        return false;
    }

    pub fn runPreToolUse(
        self: RuntimeView,
        alloc: Allocator,
        input: definitions.PreToolUseInput,
    ) definitions.MutationDispatchError!definitions.PreToolUseOutcome {
        _ = self;
        _ = alloc;
        _ = input;
        return .unchanged;
    }

    pub fn hasStop(self: RuntimeView) bool {
        if (comptime !builtin.is_test) return false;
        return self.stop_handlers.len != 0;
    }

    pub fn runStop(
        self: RuntimeView,
        alloc: Allocator,
        input: definitions.StopInput,
    ) definitions.StopOutcome {
        if (comptime !builtin.is_test) return .allow;
        if (self.stop_handlers.len == 0) return .allow;

        const dispatch = StopDispatch{
            .alloc = alloc,
            .input = input,
        };
        return dispatch.run(self.stop_handlers);
    }

    pub fn runPostTurnEnd(
        self: RuntimeView,
        input: definitions.PostTurnEndInput,
    ) void {
        runSideEffectHandlers(input, self.post_turn_end_handlers);
    }

    pub fn runAttentionRequired(
        self: RuntimeView,
        input: definitions.AttentionRequiredInput,
    ) void {
        runSideEffectHandlers(input, self.attention_required_handlers);
    }
};

const StopActionResult = if (builtin.is_test) union(enum) {
    next,
    done: definitions.StopOutcome,
} else void;

const StopDispatch = if (builtin.is_test) struct {
    alloc: Allocator,
    input: definitions.StopInput,

    fn run(
        self: @This(),
        handlers: []const RegisteredStopHandler,
    ) definitions.StopOutcome {
        for (handlers) |handler| {
            switch (self.runHandler(handler)) {
                .next => {},
                .done => |outcome| return outcome,
            }
        }
        return .allow;
    }

    fn runHandler(
        self: @This(),
        handler: RegisteredStopHandler,
    ) StopActionResult {
        const trace = HandlerTrace.start(
            handler.hook,
            self.input.invocation,
            null,
        );
        const action = handler.run(handler.hook.ctx, self.input) catch |err| {
            trace.fail(err);
            return .{ .done = .allow };
        };
        return applyStopAction(
            self.alloc,
            action,
            self.input.can_continue,
            trace,
        );
    }
} else void;

fn applyStopAction(
    alloc: Allocator,
    action: definitions.StopAction,
    can_continue: bool,
    trace: HandlerTrace,
) StopActionResult {
    if (comptime !builtin.is_test) @compileError("applyStopAction is test-only");
    switch (action) {
        .allow => {
            trace.finish("allow");
            return .next;
        },
        .continue_once => |borrowed| {
            if (!can_continue) {
                trace.finish("continue_not_allowed");
                return .{ .done = .allow };
            }
            if (borrowed.len > definitions.Limits.context_bytes or
                !std.unicode.utf8ValidateSlice(borrowed))
            {
                trace.finish("invalid_continue");
                return .{ .done = .allow };
            }

            const context = alloc.dupe(u8, borrowed) catch {
                trace.finish("copy_failed");
                return .{ .done = .allow };
            };
            trace.finish("continue_once");
            return .{ .done = .{ .continue_once = context } };
        },
    }
}

fn runSideEffectHandlers(input: anytype, handlers: anytype) void {
    for (handlers) |handler| {
        const trace = HandlerTrace.start(
            handler.hook,
            input.invocation,
            null,
        );
        handler.run(handler.hook.ctx, input) catch |err| {
            trace.fail(err);
            continue;
        };
        trace.finish("ok");
    }
}

fn deinitRegisteredHooks(alloc: Allocator, registered_handlers: anytype) void {
    for (registered_handlers) |handler| alloc.free(handler.hook.name);
}

fn validateHandlerName(name: []const u8) definitions.RegistrationError!void {
    if (name.len == 0) return error.EmptyHandlerName;
    if (name.len > definitions.Limits.handler_name_bytes) return error.HandlerNameTooLong;
    for (name) |byte| {
        const valid = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
        if (!valid) return error.InvalidHandlerName;
    }
}

const HandlerTrace = struct {
    event: HookEvent,
    handler_name: []const u8,
    invocation: definitions.Invocation,
    call_id: ?[]const u8,
    started_ms: i64,

    fn start(
        hook: RegisteredHook,
        invocation: definitions.Invocation,
        call_id: ?[]const u8,
    ) HandlerTrace {
        const trace: HandlerTrace = .{
            .event = hook.event,
            .handler_name = hook.name,
            .invocation = invocation,
            .call_id = call_id,
            .started_ms = io_mod.milliTimestamp(),
        };
        trace.emitStart();
        return trace;
    }

    fn finish(self: HandlerTrace, outcome: []const u8) void {
        const duration_ms = self.durationMs();
        const trace_ctx = traceContext(self.invocation);
        if (self.call_id) |id| {
            debug_trace.eventf(
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} call_id={s} duration_ms={d} outcome={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), id, duration_ms, outcome },
            );
        } else {
            debug_trace.eventf(
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} duration_ms={d} outcome={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), duration_ms, outcome },
            );
        }
    }

    fn fail(self: HandlerTrace, err: anyerror) void {
        const duration_ms = self.durationMs();
        const trace_ctx = traceContext(self.invocation);
        if (self.call_id) |id| {
            debug_trace.eventf(
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} call_id={s} duration_ms={d} outcome=error error={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), id, duration_ms, @errorName(err) },
            );
        } else {
            debug_trace.eventf(
                "hooks",
                "handler_finish",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} duration_ms={d} outcome=error error={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), duration_ms, @errorName(err) },
            );
        }
    }

    fn emitStart(self: HandlerTrace) void {
        const trace_ctx = traceContext(self.invocation);
        if (self.call_id) |id| {
            debug_trace.eventf(
                "hooks",
                "handler_start",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s} call_id={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind), id },
            );
        } else {
            debug_trace.eventf(
                "hooks",
                "handler_start",
                trace_ctx,
                "lifecycle_event={s} handler={s} scope={s}",
                .{ self.event.definition().lifecycle_event, self.handler_name, @tagName(self.invocation.scope.kind) },
            );
        }
    }

    fn durationMs(self: HandlerTrace) i64 {
        return elapsedSince(self.started_ms, io_mod.milliTimestamp());
    }
};

/// Milliseconds from `started_ms` to `now_ms`: never negative, and saturated
/// rather than overflow on a clock at the ends of i64.
fn elapsedSince(started_ms: i64, now_ms: i64) i64 {
    if (now_ms <= started_ms) return 0;
    return std.math.sub(i64, now_ms, started_ms) catch std.math.maxInt(i64);
}

test "a hook's duration never overflows on clocks at the ends of i64" {
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), elapsedSince(std.math.minInt(i64), std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(i64, 0), elapsedSince(std.math.maxInt(i64), std.math.minInt(i64)));
    try std.testing.expectEqual(@as(i64, 5), elapsedSince(10, 15));
}

fn traceContext(invocation: definitions.Invocation) debug_trace.TraceContext {
    return .{
        .turn_id = invocation.turn_id orelse 0,
        .subagent_id = invocation.scope.subagent_id orelse 0,
    };
}

fn testInvocation() definitions.Invocation {
    return .{
        .scope = .{
            .kind = .interactive,
            .workspace_root = "/tmp/workspace",
            .session_id = "session",
        },
        .turn_id = 42,
    };
}

const TestHandler = struct {
    fn allowStop(_: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        return .allow;
    }

    fn notePostTurnEnd(_: *anyopaque, _: definitions.PostTurnEndInput) definitions.HandlerError!void {}

    fn noteAttentionRequired(_: *anyopaque, _: definitions.AttentionRequiredInput) definitions.HandlerError!void {}
};

test "runtime validates names owns copies freezes and exposes lifecycle events" {
    const alloc = std.testing.allocator;
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    try std.testing.expectError(error.EmptyHandlerName, runtime.registerPostTurnEnd(.{
        .name = "",
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    }));
    try std.testing.expectError(error.InvalidHandlerName, runtime.registerPostTurnEnd(.{
        .name = "bad name",
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    }));

    var long_name: [definitions.Limits.handler_name_bytes + 1]u8 = undefined;
    @memset(&long_name, 'a');
    try std.testing.expectError(error.HandlerNameTooLong, runtime.registerPostTurnEnd(.{
        .name = &long_name,
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    }));

    var mutable_name = [_]u8{ 'a', 'l', 'p', 'h', 'a' };
    try runtime.registerPostTurnEnd(.{
        .name = &mutable_name,
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    });
    mutable_name[0] = 'x';
    try std.testing.expectError(error.DuplicateHandlerName, runtime.registerPostTurnEnd(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    }));
    try runtime.registerStop(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.allowStop,
    });
    try runtime.registerAttentionRequired(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.noteAttentionRequired,
    });
    try std.testing.expectError(error.DuplicateHandlerName, runtime.registerAttentionRequired(.{
        .name = "alpha",
        .ctx = undefined,
        .run = TestHandler.noteAttentionRequired,
    }));

    const view = runtime.freeze();
    const second_view = runtime.freeze();
    try std.testing.expect(!view.hasPreToolUse());
    try std.testing.expect(view.hasStop());
    try std.testing.expect(view.post_turn_end_handlers.len != 0);
    try std.testing.expect(view.attention_required_handlers.len != 0);
    try std.testing.expect(!second_view.hasPreToolUse());
    try std.testing.expect(second_view.hasStop());
    try std.testing.expect(second_view.post_turn_end_handlers.len != 0);
    try std.testing.expect(second_view.attention_required_handlers.len != 0);
    try std.testing.expectError(error.RuntimeFrozen, runtime.registerStop(.{
        .name = "late",
        .ctx = undefined,
        .run = TestHandler.allowStop,
    }));
    try std.testing.expectError(error.RuntimeFrozen, runtime.registerPostTurnEnd(.{
        .name = "late",
        .ctx = undefined,
        .run = TestHandler.notePostTurnEnd,
    }));
    try std.testing.expectError(error.RuntimeFrozen, runtime.registerAttentionRequired(.{
        .name = "late",
        .ctx = undefined,
        .run = TestHandler.noteAttentionRequired,
    }));

    try std.testing.expect(!@hasDecl(Runtime, "registerSessionStart"));
    try std.testing.expect(!@hasDecl(Runtime, "registerUserPromptSubmit"));
    try std.testing.expect(!@hasDecl(Runtime, "registerPermissionRequest"));
    try std.testing.expect(!@hasDecl(Runtime, "registerPostToolUse"));
    try std.testing.expect(!@hasDecl(Runtime, "registerPostToolFailure"));
}

test "empty views dispatch without allocation" {
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    const views = [_]RuntimeView{ runtime.freeze(), RuntimeView.empty() };

    for (views) |view| {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
        try std.testing.expect(!view.hasPreToolUse());
        try std.testing.expect(!view.hasStop());
        try std.testing.expect(view.post_turn_end_handlers.len == 0);
        try std.testing.expect(view.attention_required_handlers.len == 0);

        var pre = try view.runPreToolUse(failing.allocator(), .{
            .invocation = testInvocation(),
            .step_index = 1,
            .call_id = "call",
            .tool_name = "read_file",
            .arguments_json = "{}",
        });
        defer pre.deinit(failing.allocator());
        try std.testing.expect(pre == .unchanged);

        var stop = view.runStop(failing.allocator(), .{
            .invocation = testInvocation(),
            .step_index = 1,
            .assistant_text = "done",
            .provider_disposition = .completed,
            .can_continue = true,
        });
        defer stop.deinit(failing.allocator());
        try std.testing.expect(stop == .allow);

        view.runPostTurnEnd(.{
            .invocation = testInvocation(),
            .outcome = .completed,
            .provider_disposition = .completed,
        });
        view.runAttentionRequired(.{
            .invocation = testInvocation(),
            .kind = .permission,
        });
        try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    }
}

const OutputHandler = struct {
    output: []const u8,

    fn runStop(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *OutputHandler = @ptrCast(@alignCast(raw));
        return .{ .continue_once = self.output };
    }
};

const ErrorHandler = struct {
    cancelled: bool,

    fn runStop(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *ErrorHandler = @ptrCast(@alignCast(raw));
        if (self.cancelled) return error.Cancelled;
        return error.Failed;
    }
};

const StopCapture = struct {
    calls: usize = 0,
    third_called: bool = false,
    mutable_context: [8]u8 = .{ 'c', 'o', 'n', 't', 'i', 'n', 'u', 'e' },

    fn allow(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *StopCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .allow;
    }

    fn continueOnce(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *StopCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{ .continue_once = &self.mutable_context };
    }

    fn third(raw: *anyopaque, _: definitions.StopInput) definitions.HandlerError!definitions.StopAction {
        const self: *StopCapture = @ptrCast(@alignCast(raw));
        self.third_called = true;
        return .allow;
    }
};

test "Stop returns the first owned continuation and honors can_continue" {
    const alloc = std.testing.allocator;
    var capture = StopCapture{};
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();
    try runtime.registerStop(.{ .name = "allow", .ctx = &capture, .run = StopCapture.allow });
    try runtime.registerStop(.{ .name = "continue", .ctx = &capture, .run = StopCapture.continueOnce });
    try runtime.registerStop(.{ .name = "never", .ctx = &capture, .run = StopCapture.third });
    const view = runtime.freeze();

    var outcome = view.runStop(alloc, .{
        .invocation = testInvocation(),
        .step_index = 3,
        .assistant_text = "candidate",
        .provider_disposition = .completed,
        .can_continue = true,
    });
    defer outcome.deinit(alloc);
    capture.mutable_context[0] = 'X';
    try std.testing.expect(outcome == .continue_once);
    try std.testing.expectEqualStrings("continue", outcome.continue_once);
    try std.testing.expectEqual(@as(usize, 2), capture.calls);
    try std.testing.expect(!capture.third_called);

    var normalized = view.runStop(alloc, .{
        .invocation = testInvocation(),
        .step_index = 3,
        .assistant_text = "candidate",
        .provider_disposition = .length_limited,
        .can_continue = false,
    });
    defer normalized.deinit(alloc);
    try std.testing.expect(normalized == .allow);
}

test "Stop fails open on handler errors, output limits, and copy failures" {
    const alloc = testing_allocator.no_resize;

    for ([_]bool{ false, true }) |cancelled| {
        var error_handler = ErrorHandler{ .cancelled = cancelled };
        var error_runtime = Runtime.init(alloc);
        defer error_runtime.deinit();
        try error_runtime.registerStop(.{ .name = "error", .ctx = &error_handler, .run = ErrorHandler.runStop });
        var handler_failed = error_runtime.freeze().runStop(alloc, .{
            .invocation = testInvocation(),
            .step_index = 1,
            .assistant_text = "done",
            .provider_disposition = .completed,
            .can_continue = true,
        });
        defer handler_failed.deinit(alloc);
        try std.testing.expect(handler_failed == .allow);
    }

    const oversized = try alloc.alloc(u8, definitions.Limits.context_bytes + 1);
    defer alloc.free(oversized);
    var output_handler = OutputHandler{ .output = oversized };
    var output_runtime = Runtime.init(alloc);
    defer output_runtime.deinit();
    try output_runtime.registerStop(.{ .name = "oversized", .ctx = &output_handler, .run = OutputHandler.runStop });
    const view = output_runtime.freeze();
    var oversized_outcome = view.runStop(alloc, .{
        .invocation = testInvocation(),
        .step_index = 1,
        .assistant_text = "done",
        .provider_disposition = .completed,
        .can_continue = true,
    });
    defer oversized_outcome.deinit(alloc);
    try std.testing.expect(oversized_outcome == .allow);

    output_handler.output = "continue";
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var allocation_failed = view.runStop(failing.allocator(), .{
        .invocation = testInvocation(),
        .step_index = 1,
        .assistant_text = "done",
        .provider_disposition = .completed,
        .can_continue = true,
    });
    defer allocation_failed.deinit(failing.allocator());
    try std.testing.expect(allocation_failed == .allow);
}

const PostTurnEndCapture = struct {
    order: [4]u8 = undefined,
    count: usize = 0,
    saw_scope: bool = false,
    saw_turn_id: bool = false,
    saw_outcome: bool = false,
    saw_disposition: bool = false,

    fn note(self: *PostTurnEndCapture, value: u8) void {
        self.order[self.count] = value;
        self.count += 1;
    }

    fn first(raw: *anyopaque, input: definitions.PostTurnEndInput) definitions.HandlerError!void {
        const self: *PostTurnEndCapture = @ptrCast(@alignCast(raw));
        self.note(1);
        self.saw_scope = input.invocation.scope.kind == .interactive and
            std.mem.eql(u8, input.invocation.scope.workspace_root, "/tmp/workspace") and
            std.mem.eql(u8, input.invocation.scope.session_id orelse "", "session");
        self.saw_turn_id = input.invocation.turn_id == 42;
        self.saw_outcome = input.outcome == .completed;
        self.saw_disposition = input.provider_disposition == .length_limited;
    }

    fn failing(raw: *anyopaque, _: definitions.PostTurnEndInput) definitions.HandlerError!void {
        const self: *PostTurnEndCapture = @ptrCast(@alignCast(raw));
        self.note(2);
        return error.Failed;
    }

    fn cancelled(raw: *anyopaque, _: definitions.PostTurnEndInput) definitions.HandlerError!void {
        const self: *PostTurnEndCapture = @ptrCast(@alignCast(raw));
        self.note(3);
        return error.Cancelled;
    }

    fn fourth(raw: *anyopaque, _: definitions.PostTurnEndInput) definitions.HandlerError!void {
        const self: *PostTurnEndCapture = @ptrCast(@alignCast(raw));
        self.note(4);
    }
};

test "PostTurnEnd runs side-effect handlers in order and fails open on handler errors" {
    const alloc = std.testing.allocator;
    var capture = PostTurnEndCapture{};
    var runtime = Runtime.init(alloc);
    defer runtime.deinit();

    try runtime.registerPostTurnEnd(.{ .name = "first", .ctx = &capture, .run = PostTurnEndCapture.first });
    try runtime.registerPostTurnEnd(.{ .name = "failing", .ctx = &capture, .run = PostTurnEndCapture.failing });
    try runtime.registerPostTurnEnd(.{ .name = "cancelled", .ctx = &capture, .run = PostTurnEndCapture.cancelled });
    try runtime.registerPostTurnEnd(.{ .name = "fourth", .ctx = &capture, .run = PostTurnEndCapture.fourth });

    runtime.freeze().runPostTurnEnd(.{
        .invocation = testInvocation(),
        .outcome = .completed,
        .provider_disposition = .length_limited,
    });

    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, capture.order[0..capture.count]);
    try std.testing.expect(capture.saw_scope);
    try std.testing.expect(capture.saw_turn_id);
    try std.testing.expect(capture.saw_outcome);
    try std.testing.expect(capture.saw_disposition);
}

const AttentionRequiredCapture = struct {
    order: [4]u8 = undefined,
    count: usize = 0,
    saw_input: bool = false,

    fn note(self: *AttentionRequiredCapture, value: u8) void {
        self.order[self.count] = value;
        self.count += 1;
    }

    fn first(raw: *anyopaque, input: definitions.AttentionRequiredInput) definitions.HandlerError!void {
        const self: *AttentionRequiredCapture = @ptrCast(@alignCast(raw));
        self.note(1);
        self.saw_input = input.invocation.scope.kind == .interactive and
            input.invocation.turn_id == 42 and
            input.kind == .route_recovery;
    }

    fn failing(raw: *anyopaque, _: definitions.AttentionRequiredInput) definitions.HandlerError!void {
        const self: *AttentionRequiredCapture = @ptrCast(@alignCast(raw));
        self.note(2);
        return error.Failed;
    }

    fn cancelled(raw: *anyopaque, _: definitions.AttentionRequiredInput) definitions.HandlerError!void {
        const self: *AttentionRequiredCapture = @ptrCast(@alignCast(raw));
        self.note(3);
        return error.Cancelled;
    }

    fn fourth(raw: *anyopaque, _: definitions.AttentionRequiredInput) definitions.HandlerError!void {
        const self: *AttentionRequiredCapture = @ptrCast(@alignCast(raw));
        self.note(4);
    }
};

test "AttentionRequired runs in order propagates input and fails open" {
    var capture = AttentionRequiredCapture{};
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();

    try runtime.registerAttentionRequired(.{ .name = "first", .ctx = &capture, .run = AttentionRequiredCapture.first });
    try runtime.registerAttentionRequired(.{ .name = "failing", .ctx = &capture, .run = AttentionRequiredCapture.failing });
    try runtime.registerAttentionRequired(.{ .name = "cancelled", .ctx = &capture, .run = AttentionRequiredCapture.cancelled });
    try runtime.registerAttentionRequired(.{ .name = "fourth", .ctx = &capture, .run = AttentionRequiredCapture.fourth });

    runtime.freeze().runAttentionRequired(.{
        .invocation = testInvocation(),
        .kind = .route_recovery,
    });

    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, capture.order[0..capture.count]);
    try std.testing.expect(capture.saw_input);
}

const ConcurrentHandler = struct {
    calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn run(raw: *anyopaque, _: definitions.PostTurnEndInput) definitions.HandlerError!void {
        const self: *ConcurrentHandler = @ptrCast(@alignCast(raw));
        _ = self.calls.fetchAdd(1, .seq_cst);
    }
};

const ConcurrentRun = struct {
    view: RuntimeView,

    fn run(self: ConcurrentRun) void {
        self.view.runPostTurnEnd(.{
            .invocation = testInvocation(),
            .outcome = .completed,
            .provider_disposition = .completed,
        });
    }
};

test "a frozen view is safe to copy across concurrent invocations" {
    var handler = ConcurrentHandler{};
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    try runtime.registerPostTurnEnd(.{ .name = "concurrent", .ctx = &handler, .run = ConcurrentHandler.run });
    const view = runtime.freeze();

    // Both runs join once when this block ends, so a failing assertion below
    // cannot join one twice.
    {
        const first = try std.Thread.spawn(.{}, ConcurrentRun.run, .{ConcurrentRun{ .view = view }});
        defer first.join();
        const second = try std.Thread.spawn(.{}, ConcurrentRun.run, .{ConcurrentRun{ .view = view }});
        defer second.join();
    }

    try std.testing.expectEqual(@as(usize, 2), handler.calls.load(.seq_cst));
}
