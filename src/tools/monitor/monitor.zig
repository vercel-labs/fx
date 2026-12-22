//! The `monitor` tool: start a command whose output reaches the agent as
//! messages, list the agent's monitors, and stop one. A monitor is the shell
//! tool's captured command, started with `yield_time_ms` 0, so the same
//! permission rules, sandbox runner, and process cleanup apply to it. The
//! app's loop reads each monitor's output and posts the events
//! (`src/core/app/app_monitor_runtime.zig`).

const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const io_mod = @import("../../core/shared/io.zig");
const monitor = @import("../../core/monitor/monitor.zig");
const regex = @import("../../core/regex/regex.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const managed_execution = @import("../../core/execution/managed_execution.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const result_commit = @import("../../core/tooling/result_commit.zig");
const shell_impl = @import("../shell/shell.zig");

const Allocator = std.mem.Allocator;

pub const Action = enum { start, list, stop };

/// The longest label, in bytes. A label defaults to the start of the command.
const max_label_bytes: usize = 48;

/// How long `start` watches a new command before it calls it a monitor. A
/// command that ends in this time, such as one that fails on a bad argument,
/// gets no monitor: the agent gets its output and how it ended at once,
/// instead of a "started" that its first event then contradicts.
const first_look_ms: u32 = 2000;

pub const Input = struct {
    action: Action,
    command: []u8 = &.{},
    label: []u8 = &.{},
    id: []u8 = &.{},
    until: []u8 = &.{},
    every: []u8 = &.{},
    prompt: []u8 = &.{},
    raw_args_json: []u8 = &.{},

    fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.command);
        alloc.free(self.label);
        alloc.free(self.id);
        alloc.free(self.until);
        alloc.free(self.every);
        alloc.free(self.prompt);
        alloc.free(self.raw_args_json);
        self.* = undefined;
    }
};

/// The fields monitor takes, in the order its schema advertises them
/// (`src/builtins/tools.zig` pins the two lists equal).
pub const fields = [_][]const u8{ "action", "command", "every", "prompt", "until", "label", "id" };

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var decoder: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "monitor" };
    var parsed = decoder.parse(args_json) catch |err| return .{ .failure = try decoder.takeFailure(err) };
    defer parsed.deinit();
    const args = parsed.value.object;
    decoder.checkFields(args, &fields, &.{"action"}) catch |err| return .{ .failure = try decoder.takeFailure(err) };
    const action_text = decoder.requiredString(args, "action") catch |err| return .{ .failure = try decoder.takeFailure(err) };
    const action = std.meta.stringToEnum(Action, action_text) orelse
        return .{ .failure = try ctx.allocator.dupe(u8, "monitor field \"action\" must be start, list, or stop") };
    // Checks the field's type; `monitorStartCommand` reads it as admission does.
    _ = decoder.optionalString(args, "command") catch |err| return .{ .failure = try decoder.takeFailure(err) };
    const start_command = tool_args.monitorStartCommand(args);
    const command = start_command orelse "";
    const label = (decoder.optionalString(args, "label") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    const id = (decoder.optionalString(args, "id") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    const until_raw = (decoder.optionalString(args, "until") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    const until = if (until_raw.len == 0 or tool_args.isNullPlaceholderText(until_raw)) "" else until_raw;
    const every_opt = decoder.optionalString(args, "every") catch |err| return .{ .failure = try decoder.takeFailure(err) };
    const every_present = every_opt != null and !tool_args.isNullPlaceholderText(every_opt.?);
    const every_raw = if (every_present) std.mem.trim(u8, every_opt.?, " \t\r\n") else "";
    const prompt_raw = (decoder.optionalString(args, "prompt") catch |err| return .{ .failure = try decoder.takeFailure(err) }) orelse "";
    const prompt = if (tool_args.isNullPlaceholderText(prompt_raw)) "" else prompt_raw;

    const has_command = start_command != null;
    const has_prompt = std.mem.trim(u8, prompt, " \t\r\n").len > 0;

    switch (action) {
        .start => {
            if (has_command and has_prompt)
                return .{ .failure = try ctx.allocator.dupe(u8, "monitor start takes either command or prompt, not both.") };
            if (!has_command and !has_prompt)
                return .{ .failure = try ctx.allocator.dupe(u8, "monitor start requires command, or every with prompt.") };
            if (has_prompt and !every_present)
                return .{ .failure = try ctx.allocator.dupe(u8, "monitor field \"prompt\" requires \"every\".") };
            if (has_prompt and until.len > 0)
                return .{ .failure = try ctx.allocator.dupe(u8, "monitor field \"until\" is only for command monitors, not reminders.") };
            if (every_present) {
                _ = monitor.schedule.parseEvery(every_raw) catch
                    return .{ .failure = try ctx.allocator.dupe(u8, "monitor field \"every\" must be a whole number and s, m, h, or d between 30s and 30d, such as 5m or 1d.") };
            }
            if (has_command and command.len > monitor.saved.max_command_bytes)
                // The saved record holds the whole command, so a longer one belongs in a script.
                return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor command is longer than {d} bytes: put it in a script and run that", .{monitor.saved.max_command_bytes}) };
            if (has_prompt and prompt.len > monitor.schedule.max_prompt_bytes)
                return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor field \"prompt\" is longer than {d} bytes.", .{monitor.schedule.max_prompt_bytes}) };
            if (until.len > 0) {
                if (until.len > regex.max_pattern_bytes)
                    return .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor field \"until\" is longer than {d} bytes", .{regex.max_pattern_bytes}) };
                if (regex.diagnose(until)) |problem|
                    return .{ .failure = try invalidUntilMessage(ctx.allocator, ctx.scratch_allocator, until, problem) };
            }
        },
        .stop => if (id.len == 0)
            return .{ .failure = try ctx.allocator.dupe(u8, "monitor stop requires the id that start returned") },
        .list => {},
    }
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .action = action };
    errdefer input.deinit(ctx.allocator);
    input.command = try ctx.allocator.dupe(u8, if (has_command) command else "");
    const default_label = if (has_command) command else prompt;
    input.label = try cleanLabel(ctx.allocator, ctx.scratch_allocator, if (label.len > 0) label else default_label);
    input.id = try ctx.allocator.dupe(u8, id);
    input.until = try ctx.allocator.dupe(u8, until);
    input.every = try ctx.allocator.dupe(u8, if (every_present) every_raw else "");
    input.prompt = try ctx.allocator.dupe(u8, if (has_prompt) prompt else "");
    input.raw_args_json = try ctx.allocator.dupe(u8, if (has_prompt) args_json else "");
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

const until_supported_suffix = " Supported: literals, . [...] [^...] ^ $ ( ) (?:...) | * + ? \\d \\w \\s and escapes such as \\. \\(.";

/// Actionable error naming the first unsupported regex construct, its byte
/// offset, a concrete rewrite, and the supported subset. Quotes only the
/// offending construct (terminal-safe, bounded), never the whole pattern.
fn invalidUntilMessage(alloc: Allocator, scratch: Allocator, pattern: []const u8, problem: regex.Problem) Allocator.Error![]u8 {
    const end = @min(pattern.len, problem.offset +| problem.len);
    const start = @min(problem.offset, end);
    var safe = try text_utils.encodeTerminalSafeInline(scratch, pattern[start..end], 16);
    defer safe.deinit(scratch);
    return switch (problem.kind) {
        .unmatched_close => fmt_rt.allocPrint(
            alloc,
            "monitor field \"until\" is not a valid regex: \"{s}\" at byte {d} has no matching \"(\". Escape it as \\) to match a literal ).{s}",
            .{ safe.bytes, problem.offset, until_supported_suffix },
        ),
        .unclosed_group => fmt_rt.allocPrint(
            alloc,
            "monitor field \"until\" is not a valid regex: the \"(\" at byte {d} is never closed. Close it, or escape it as \\( to match it literally.{s}",
            .{ problem.offset, until_supported_suffix },
        ),
        .unclosed_class => fmt_rt.allocPrint(
            alloc,
            "monitor field \"until\" is not a valid regex: the \"[\" at byte {d} is never closed. Close it, or escape it as \\[ to match it literally.{s}",
            .{ problem.offset, until_supported_suffix },
        ),
        .dangling_quantifier => fmt_rt.allocPrint(
            alloc,
            "monitor field \"until\" is not a valid regex: \"{s}\" at byte {d} has nothing to repeat. Escape it as \\{s} to match a literal {s}.{s}",
            .{ safe.bytes, problem.offset, safe.bytes, safe.bytes, until_supported_suffix },
        ),
        .other => if (safe.bytes.len > 0) fmt_rt.allocPrint(
            alloc,
            "monitor field \"until\" is not a valid regex: \"{s}\" at byte {d} is not valid. Escape a literal ( ) [ ] {{ }} * + ? . | ^ $ or \\ with a backslash.{s}",
            .{ safe.bytes, problem.offset, until_supported_suffix },
        ) else fmt_rt.allocPrint(
            alloc,
            "monitor field \"until\" is not a valid regex: the pattern is not valid at byte {d}. Escape a literal ( ) [ ] {{ }} * + ? . | ^ $ or \\ with a backslash.{s}",
            .{ problem.offset, until_supported_suffix },
        ),
        .inline_flag, .word_boundary, .counted_repeat, .lookaround, .backreference => {
            const hint = switch (problem.kind) {
                .inline_flag => " Matching is case-sensitive, so list the cases instead, such as error|Error|ERROR or [Ee]rror.",
                .word_boundary => " until matches anywhere in a line, so drop it, or use a class such as [^A-Za-z0-9_].",
                .counted_repeat => " Repeat the atom instead, such as [0-9][0-9] for [0-9]{2} or [0-9][0-9][0-9]+ for [0-9]{3,}.",
                .lookaround => " Match the lines you want directly, such as status=[^2] or status=2[^0].",
                .backreference => " Write the repeated text out instead, such as (ab)ab for (ab)\\1.",
                else => unreachable,
            };
            return fmt_rt.allocPrint(
                alloc,
                "monitor field \"until\" is not a valid regex: \"{s}\" at byte {d} is not supported.{s}{s}",
                .{ safe.bytes, problem.offset, hint, until_supported_suffix },
            );
        },
    };
}

/// One terminal-safe line of at most `max_label_bytes`. The encoding's buffers
/// live in `scratch`; only the label is kept in `alloc`.
fn cleanLabel(alloc: Allocator, scratch: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafeInline(scratch, raw, max_label_bytes);
    defer encoded.deinit(scratch);
    return alloc.dupe(u8, encoded.bytes);
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    const registry = ctx.monitors orelse return .{
        .failure = try ctx.allocator.dupe(u8, "monitor is not available here: only terminal UI instances run monitors."),
    };
    return switch (input.action) {
        .start => callStart(ctx, registry, input),
        .list => .{ .success = try registry.listText(ctx.allocator) },
        .stop => callStop(ctx, registry, input),
    };
}

fn callStart(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    // `decode` already refused a bad request; ask about the limit before a
    // shell starts. A held copy this start replaces does not count.
    if (!registry.fitsStart(startDefinition(ctx, input))) return .{
        .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor limit reached: {d} monitors run. Stop one first.", .{monitor.max_monitors}),
    };
    if (input.prompt.len > 0) return callStartReminder(ctx, registry, input);
    if (input.every.len > 0) return callStartScheduledCommand(ctx, registry, input);
    // A monitor is a shell run that returns at once and keeps running, so a
    // cancel of this turn leaves it running (`shell.zig` `withoutSteeringYield`).
    const shell_args = try shellArguments(ctx.allocator, .{ .action = "run", .command = input.command, .yield_time_ms = 0 });
    defer ctx.allocator.free(shell_args);
    var id_buf: [32]u8 = undefined;
    const reserved_id = registry.reserveStreamId(&id_buf);
    var start_ctx = ctx;
    start_ctx.monitor_output = .{ .registry = registry, .id = reserved_id, .until = if (input.until.len > 0) input.until else null };
    start_ctx.max_command_output_bytes = monitor.max_unread_output_bytes;
    // The shell's own result never reaches the agent, so its hold on the
    // command's output is kept here instead of in this call's result.
    var shell_commit: ?result_commit.Token = null;
    start_ctx.result_commit_sink = &shell_commit;
    const started = runShell(start_ctx, shell_args) catch |err| {
        if (shell_commit) |token| token.cancel();
        return err;
    };
    switch (started) {
        .failure, .rich => {
            if (shell_commit) |token| tool_dispatch.reportResultCommit(ctx, token);
            return started;
        },
        .success => |body| {
            defer ctx.allocator.free(body);
            const exec_id = sessionId(ctx.allocator, ctx.scratch_allocator, body) catch |err| {
                if (shell_commit) |token| tool_dispatch.reportResultCommit(ctx, token);
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.NoSessionId => .{ .failure = try endedAtOnce(ctx.allocator, ctx.scratch_allocator, body) },
                };
            };
            defer ctx.allocator.free(exec_id);
            // Give back what the shell read, so the first look and the
            // monitor's first event see all of the command's output.
            if (shell_commit) |token| token.cancel();
            if (try firstLook(ctx, exec_id)) |ended| return .{ .failure = ended };
            var definition = startDefinition(ctx, input);
            definition.id = reserved_id;
            definition.placement = .local;
            if (ctx.execution_authority) |auth| {
                if (auth == .run_command) {
                    const fp = managed_execution.admittedFingerprint(auth.run_command);
                    definition.placement = monitor.toSavedPlacement(fp.placement);
                    definition.placement_profile = fp.placement_profile;
                    definition.workspace_root = definition.workspace_root orelse fp.resolved_cwd;
                }
            }
            const mon_id = registry.start(ctx.allocator, definition, .{ .stream = exec_id }, io_mod.milliTimestamp()) catch |err| {
                stopQuietly(ctx, exec_id);
                return startFailure(ctx, input, err);
            };
            defer ctx.allocator.free(mon_id);
            const persist_note = try formatStartPersistenceNote(
                ctx.allocator,
                registry,
                registry.persistNow(ctx.allocator, io_mod.homeDir(), null, monitor.stop_save_max_attempts),
            );
            defer ctx.allocator.free(persist_note);
            debug_trace.logf("monitor", "event=start id={s} command_bytes={d}", .{ monitor.traceId(mon_id), input.command.len });
            return .{ .success = try fmt_rt.allocPrint(
                ctx.allocator,
                "Monitor {s} ({s}) started. Its output arrives as messages from it, at most one every {d} seconds, up to {d} events. Read the file each message names with read_file for everything it printed: the newest 4 to 8 MiB. Stop it with action=stop and id={s}.{s}",
                .{ mon_id, input.label, @divTrunc(monitor.event.min_gap_ms, 1000), monitor.max_events, mon_id, persist_note },
            ) };
        },
    }
}

fn startDefinition(ctx: tool_dispatch.DispatchContext, input: *const Input) monitor.saved.Entry {
    return .{
        .kind = if (input.prompt.len > 0) .reminder else if (input.every.len > 0) .scheduled_command else .stream,
        .command = input.command,
        .label = input.label,
        .until = if (input.until.len > 0) input.until else null,
        .every = if (input.every.len > 0) input.every else null,
        .prompt = if (input.prompt.len > 0) input.prompt else null,
        .workspace_root = if (ctx.workspace_root.len > 0) ctx.workspace_root else null,
    };
}

fn startFailure(ctx: tool_dispatch.DispatchContext, input: *const Input, err: monitor.Registry.AddError) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyMonitors => .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor limit reached: {d} monitors run.", .{monitor.max_monitors}) },
        error.InvalidSchedule => .{ .failure = try ctx.allocator.dupe(u8, "monitor interval is invalid.") },
        error.InvalidUntil => .{ .failure = try invalidUntilMessage(ctx.allocator, ctx.scratch_allocator, input.until, regex.diagnose(input.until) orelse .{ .kind = .other, .offset = 0, .len = 0 }) },
        error.UntilTooLong => .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor field \"until\" is longer than {d} bytes", .{regex.max_pattern_bytes}) },
    };
}

fn callStartReminder(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const mon_id = registry.start(ctx.allocator, startDefinition(ctx, input), .{ .reminder = input.raw_args_json }, io_mod.milliTimestamp()) catch |err| return startFailure(ctx, input, err);
    defer ctx.allocator.free(mon_id);
    const persist_note = try formatStartPersistenceNote(
        ctx.allocator,
        registry,
        registry.persistNow(ctx.allocator, io_mod.homeDir(), null, monitor.stop_save_max_attempts),
    );
    defer ctx.allocator.free(persist_note);
    debug_trace.logf("monitor", "event=start kind=reminder id={s} every={s} prompt_bytes={d}", .{ monitor.traceId(mon_id), input.every, input.prompt.len });
    return .{ .success = try fmt_rt.allocPrint(
        ctx.allocator,
        "Monitor {s} ({s}) started as a reminder every {s} (first reminder in {s}), up to {d} events. Stop it with action=stop and id={s}.{s}",
        .{ mon_id, input.label, input.every, input.every, monitor.max_events, mon_id, persist_note },
    ) };
}

fn callStartScheduledCommand(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime = ctx.managed_executions orelse return .{
        .failure = try ctx.allocator.dupe(u8, "monitor is not available here: no execution runtime."),
    };
    const authority = switch (ctx.execution_authority orelse return .{
        .failure = try ctx.allocator.dupe(u8, "monitor scheduled command requires execution authority."),
    }) {
        .run_command => |cmd_auth| cmd_auth,
        else => return .{ .failure = try ctx.allocator.dupe(u8, "monitor scheduled command requires command execution authority.") },
    };
    const run_cfg = monitor.RunConfigInput.fromAuthority(
        ctx.scratch_allocator,
        authority,
        input.command,
        input.every,
        ctx.workspace_root,
        ctx.sandbox_policy,
        ctx.program_identity,
        ctx.command_artifact_dir,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AuthorityMismatch => return .{ .failure = try ctx.allocator.dupe(u8, "monitor scheduled command refused: execution authority was not approved for this schedule.") },
        error.MissingPlacement => return .{ .failure = try ctx.allocator.dupe(u8, "monitor scheduled command cannot run: sandbox placement unavailable.") },
        error.PlacementChanged => return .{ .failure = try ctx.allocator.dupe(u8, "monitor scheduled command refused: sandbox placement changed.") },
        else => return .{ .failure = try ctx.allocator.dupe(u8, "monitor scheduled command refused by sandbox policy.") },
    };

    // Record the first check before the process can start (R3.3).
    const mon_id = registry.start(ctx.allocator, startDefinition(ctx, input), .{ .scheduled_command = run_cfg }, io_mod.milliTimestamp()) catch |err| return startFailure(ctx, input, err);
    defer ctx.allocator.free(mon_id);

    const persist_res = registry.persistNow(ctx.allocator, io_mod.homeDir(), null, monitor.stop_save_max_attempts);
    const persist_note = try formatStartPersistenceNote(ctx.allocator, registry, persist_res);
    defer ctx.allocator.free(persist_note);

    var exec_id_buf: [64]u8 = undefined;
    const exec_id = monitor.launchCommand(runtime, ctx.allocator, &exec_id_buf, input.command, run_cfg, .{
        .output = .{ .registry = registry, .id = mon_id, .until = if (input.until.len > 0) input.until else null },
        .timeout_ms = monitor.runTimeoutMs(),
        .replay_capability = ctx.session_child_capability,
        .cancel_flag = ctx.cancel_flag,
    }) catch |err| {
        _ = registry.remove(mon_id);
        _ = registry.persistNow(ctx.allocator, io_mod.homeDir(), null, 1);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{ .failure = try fmt_rt.allocPrint(ctx.allocator, "monitor scheduled command could not start: {s}", .{@errorName(err)}) },
        };
    };
    const attached = registry.attachScheduledExec(mon_id, exec_id) catch false;
    if (!attached) {
        stopQuietly(ctx, exec_id);
        return .{ .failure = try ctx.allocator.dupe(u8, "monitor scheduled command was removed during start.") };
    }
    debug_trace.logf("monitor", "event=start kind=scheduled_command id={s} every={s} command_bytes={d}", .{ monitor.traceId(mon_id), input.every, input.command.len });
    return .{ .success = try fmt_rt.allocPrint(
        ctx.allocator,
        "Monitor {s} ({s}) started, running every {s} (first run started now, 60s timeout per run). Events arrive only when output or exit code changes, up to {d} events. Stop it with action=stop and id={s}.{s}",
        .{ mon_id, input.label, input.every, monitor.max_events, mon_id, persist_note },
    ) };
}

/// Formats an explicit temporary-only warning whenever a newly started monitor
/// could not be persisted durably so start acknowledgments never imply false durability.
fn formatStartPersistenceNote(alloc: Allocator, registry: *monitor.Registry, result: monitor.PersistResult) Allocator.Error![]u8 {
    return switch (result) {
        .saved => alloc.dupe(u8, ""),
        .unsaved_session => alloc.dupe(u8, " Note: no saved session snapshot is active; this monitor is temporary for this session only and will not recover after restart."),
        .read_only => alloc.dupe(u8, " Warning: monitor snapshot is read-only; this monitor is temporary for this session only and will not recover after restart."),
        .skipped => alloc.dupe(u8, " Warning: monitor snapshot was not written; this monitor is temporary for this session only and will not recover after restart."),
        .failed => |err| blk: {
            debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
            _ = registry.noteSaveFailed();
            break :blk fmt_rt.allocPrint(
                alloc,
                " Warning: monitor snapshot could not be saved ({s}); this monitor is temporary for this session only and will not recover after restart.",
                .{@errorName(err)},
            );
        },
    };
}

/// Watches command `id` for `first_look_ms`. Returns the failure text when it
/// ended in that time, and null when it still runs. Its output stays on the
/// command's entry for the monitor's first event, and nothing else reads the
/// entry yet: the loop reads only listed monitors.
fn firstLook(ctx: tool_dispatch.DispatchContext, id: []const u8) tool_dispatch.DispatchError!?[]u8 {
    const runtime = ctx.managed_executions orelse return null;
    var prepared = runtime.wait(ctx.allocator, id, first_look_ms, ctx.cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => {
            // The turn was cancelled while the monitor started: start none.
            stopQuietly(ctx, id);
            return try ctx.allocator.dupe(u8, "monitor not started: the turn was cancelled while it started, so its command was stopped.");
        },
        else => {
            // No look at it: treat it as running, and the loop reports its end.
            debug_trace.logf("monitor", "event=first_look_skipped id={s} reason={s}", .{ monitor.traceId(id), @errorName(err) });
            return null;
        },
    };
    defer prepared.deinit(ctx.allocator);
    const snapshot = prepared.snapshot;
    if (snapshot.state == .running) {
        runtime.cancelDelivery(id, prepared.reservation_id) catch |err|
            debug_trace.logf("monitor", "event=first_look_cancel_failed id={s} err={s}", .{ monitor.traceId(id), @errorName(err) });
        return null;
    }
    runtime.commitDelivery(id, prepared.reservation_id) catch |err|
        debug_trace.logf("monitor", "event=first_look_commit_failed id={s} err={s}", .{ monitor.traceId(id), @errorName(err) });
    debug_trace.logf("monitor", "event=not_started id={s} reason=ended_at_once output_bytes={d}", .{ monitor.traceId(id), snapshot.output_delta.len });
    return try endedText(ctx.allocator, snapshot.output_delta, monitor.endedOf(snapshot.state));
}

/// The failure for a command whose shell result already reports its end,
/// read from that result's `output_delta` and `exit_code`. The parse tree
/// lives in `scratch`; the returned text is built in `alloc` before the tree
/// is freed.
fn endedAtOnce(alloc: Allocator, scratch: Allocator, body: []const u8) Allocator.Error![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return endedText(alloc, "", .unknown),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return endedText(alloc, "", .unknown);
    const object = parsed.value.object;
    const output = if (object.get("output_delta")) |value| (if (value == .string) value.string else "") else "";
    const ended: monitor.event.Ended = if (object.get("exit_code")) |value|
        (if (value == .integer) .{ .exit_code = value.integer } else .unknown)
    else
        .unknown;
    return endedText(alloc, output, ended);
}

/// "monitor not started", how the command ended, and its output as an event
/// would show it. Caller frees it.
fn endedText(alloc: Allocator, output: []const u8, ended: monitor.event.Ended) Allocator.Error![]u8 {
    const how = switch (ended) {
        .exit_code => |code| try fmt_rt.allocPrint(alloc, "it exited with code {d}", .{code}),
        .signal => |number| try fmt_rt.allocPrint(alloc, "it was killed by signal {d}", .{number}),
        .until => try alloc.dupe(u8, "until matched"),
        .event_limit => try fmt_rt.allocPrint(alloc, "it reached {d} events", .{monitor.max_events}),
        .policy_denied => |reason| try alloc.dupe(u8, reason),
        .unknown => try alloc.dupe(u8, "it is no longer running"),
    };
    defer alloc.free(how);
    const composed = try monitor.event.compose(alloc, output);
    defer composed.deinit(alloc);
    if (composed.text.len == 0) return fmt_rt.allocPrint(
        alloc,
        "monitor not started: the command ended within {d} seconds and printed nothing; {s}. Fix the command, or run it with the shell tool to see why.",
        .{ @divTrunc(first_look_ms, 1000), how },
    );
    return fmt_rt.allocPrint(
        alloc,
        "monitor not started: the command ended within {d} seconds; {s}. Its output:\n{s}",
        .{ @divTrunc(first_look_ms, 1000), how, composed.text },
    );
}

fn callStop(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, input: *const Input) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    // Out of the registry first, so the stop sends no end event: this call
    // is its answer. A stop that fails puts the exact monitor back.
    const kept = registry.removeKeeping(input.id) orelse return .{
        .failure = try fmt_rt.allocPrint(ctx.allocator, "No monitor has id {s}. Use action=list to see them.", .{input.id}),
    };
    if (kept.exec_id.len == 0) {
        registry.freeKept(kept);
        return finishToolStop(ctx, registry, input.id);
    }
    const shell_args = shellArguments(ctx.allocator, .{ .action = "stop", .session_id = kept.exec_id }) catch |err| {
        registry.restore(kept);
        return err;
    };
    defer ctx.allocator.free(shell_args);
    const stopped = runShell(ctx, shell_args) catch |err| {
        registry.restore(kept);
        return err;
    };
    switch (stopped) {
        .success => |body| {
            ctx.allocator.free(body);
            registry.freeKept(kept);
            return finishToolStop(ctx, registry, input.id);
        },
        .failure, .rich => {
            // The stop kills the command before it reads the result, so a
            // read the loop held at that moment can fail it. A command that
            // no longer runs is stopped.
            if (stillRunning(ctx, kept.exec_id)) {
                registry.restore(kept);
                return stopped;
            }
            stopped.deinit(ctx.allocator);
            registry.freeKept(kept);
            return finishToolStop(ctx, registry, input.id);
        },
    }
}

fn finishToolStop(ctx: tool_dispatch.DispatchContext, registry: *monitor.Registry, id: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    switch (registry.persistNow(ctx.allocator, io_mod.homeDir(), null, monitor.stop_save_max_attempts)) {
        .saved, .unsaved_session => {
            debug_trace.logf("monitor", "event=stop id={s} reason=agent_stop", .{monitor.traceId(id)});
            return .{ .success = try fmt_rt.allocPrint(ctx.allocator, "Monitor {s} stopped.", .{id}) };
        },
        .read_only => {
            debug_trace.logf("monitor", "event=stop id={s} reason=agent_stop_read_only", .{monitor.traceId(id)});
            return .{ .failure = try fmt_rt.allocPrint(
                ctx.allocator,
                "Monitor {s} stopped in this session, but snapshot is read-only; saved record was not updated.",
                .{id},
            ) };
        },
        .skipped => {
            debug_trace.logf("monitor", "event=stop id={s} reason=agent_stop_skipped", .{monitor.traceId(id)});
            return .{ .failure = try fmt_rt.allocPrint(
                ctx.allocator,
                "Monitor {s} stopped in this session, but snapshot save was skipped; saved record was not updated.",
                .{id},
            ) };
        },
        .failed => |err| {
            debug_trace.logf("monitor", "event=record_save_failed err={s}", .{@errorName(err)});
            debug_trace.logf("monitor", "event=stop id={s} reason=agent_stop_unsaved", .{monitor.traceId(id)});
            return .{ .failure = try fmt_rt.allocPrint(
                ctx.allocator,
                "Monitor {s} stopped in this session, but snapshot could not be saved ({s}); saved record was not updated.",
                .{ id, @errorName(err) },
            ) };
        },
    }
}

fn stillRunning(ctx: tool_dispatch.DispatchContext, id: []const u8) bool {
    const runtime = ctx.managed_executions orelse return true;
    const state = runtime.stateFor(id) orelse return false;
    return state == .running;
}

/// Stops a command the monitor could not register, so none runs unlisted.
fn stopQuietly(ctx: tool_dispatch.DispatchContext, id: []const u8) void {
    const shell_args = shellArguments(ctx.allocator, .{ .action = "stop", .session_id = id, .force = true }) catch return;
    defer ctx.allocator.free(shell_args);
    // The stop's result is read here and thrown away, so its hold on the
    // command's output is released here too, never left in the caller's sink.
    var stop_ctx = ctx;
    var stop_commit: ?result_commit.Token = null;
    stop_ctx.result_commit_sink = &stop_commit;
    defer if (stop_commit) |token| token.commit() catch |err|
        debug_trace.logf("monitor", "event=stop_commit_failed id={s} err={s}", .{ monitor.traceId(id), @errorName(err) });
    const result = runShell(stop_ctx, shell_args) catch return;
    result.deinit(ctx.allocator);
}

fn runShell(ctx: tool_dispatch.DispatchContext, shell_args: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    switch (try shell_impl.decode(ctx, shell_args)) {
        .failure => |text| return .{ .failure = text },
        .input => |shell_input| {
            defer shell_input.deinit(ctx.allocator);
            return shell_impl.call(ctx, shell_input);
        },
    }
}

fn shellArguments(alloc: Allocator, value: anytype) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The `session_id` a shell result names, owned by `alloc`. The parse tree
/// lives in `scratch`. A result without one means the command had ended and
/// left nothing to monitor.
fn sessionId(alloc: Allocator, scratch: Allocator, body: []const u8) error{ OutOfMemory, NoSessionId }![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoSessionId,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.NoSessionId;
    const id = parsed.value.object.get("session_id") orelse return error.NoSessionId;
    if (id != .string or id.string.len == 0) return error.NoSessionId;
    return alloc.dupe(u8, id.string);
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

pub fn isCapturedCommand(erased: tool_dispatch.ToolInput) bool {
    const input = erased.as(Input);
    return input.action == .start and input.command.len > 0;
}

pub fn isProcessLocal(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn readsOnly(erased: tool_dispatch.ToolInput) bool {
    return erased.as(Input).action == .list;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    const action = std.meta.stringToEnum(Action, tool_args.optionalStringArg(args, "action") orelse return null) orelse return null;
    return switch (action) {
        .start => if (tool_args.monitorStartCommand(args) == null) .{
            .activity_kind = .command,
            .action_label = "Starting monitor",
            .completed_action_label = "Started monitor",
            .label_arg_kind = .none,
            .label_arg_default = "reminder",
        } else .{
            .activity_kind = .command,
            .action_label = "Starting monitor",
            .completed_action_label = "Started monitor",
            .label_arg_kind = .command,
            .label_arg_default = "command",
        },
        .list => .{
            .activity_kind = .command,
            .action_label = "Listing",
            .completed_action_label = "Listed",
            .label_arg_kind = .action,
            .label_arg_default = "monitors",
        },
        .stop => .{
            .activity_kind = .command,
            .action_label = "Stopping monitor",
            .completed_action_label = "Stopped monitor",
            // The tool stops the monitor its `id` names, and reads no `session_id`.
            .label_arg_kind = .id,
            .label_arg_default = "monitor",
        },
    };
}

fn testDecode(args: []const u8) !tool_dispatch.ToolInput {
    return switch (try decode(.{ .allocator = std.testing.allocator }, args)) {
        .input => |input| input,
        .failure => |text| {
            std.testing.allocator.free(text);
            return error.TestExpectedInput;
        },
    };
}

fn expectRefused(args: []const u8, needle: []const u8) !void {
    switch (try decode(.{ .allocator = std.testing.allocator }, args)) {
        .input => |input| {
            input.deinit(std.testing.allocator);
            return error.TestExpectedFailure;
        },
        .failure => |text| {
            defer std.testing.allocator.free(text);
            try std.testing.expect(std.mem.find(u8, text, needle) != null);
        },
    }
}

test "monitor decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"action\":\"list\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Action.list, input.action);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "monitor start with a 64 KB label cuts it and leaves only its input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"action\":\"start\",\"command\":\"x\",\"label\":\"" ++ text_utils.repeat("a", 64 * 1024) ++ "\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(Action.start, input.action);
    try std.testing.expectEqualStrings("x", input.command);
    try std.testing.expect(input.label.len <= max_label_bytes);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "start reads its command and label, and a missing label is the command" {
    const input = try testDecode("{\"action\":\"start\",\"command\":\"gh pr checks 9 --watch\",\"label\":\"ci\"}");
    defer input.deinit(std.testing.allocator);
    try std.testing.expectEqual(Action.start, input.as(Input).action);
    try std.testing.expectEqualStrings("ci", input.as(Input).label);
    try std.testing.expect(isCapturedCommand(input));
    const plain = try testDecode("{\"action\":\"start\",\"command\":\"tail -f build.log\"}");
    defer plain.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("tail -f build.log", plain.as(Input).label);
}

test "a reminder start's row names a reminder, also when its command is a null placeholder" {
    const cases = [_][]const u8{
        "{\"action\":\"start\",\"every\":\"1h\",\"prompt\":\"Check CI\"}",
        "{\"action\":\"start\",\"command\":\"null\",\"every\":\"1h\",\"prompt\":\"Check CI\"}",
        "{\"action\":\"start\",\"command\":\" NULL \",\"every\":\"1h\",\"prompt\":\"Check CI\"}",
    };
    for (cases) |arguments| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, arguments, .{});
        defer parsed.deinit();
        const row = presentation(parsed.value.object) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(?[]const u8, null), tool_dispatch.presentationLabelValue(row, parsed.value.object));
        try std.testing.expectEqualStrings("reminder", row.label_arg_default);
    }
    var command = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"action\":\"start\",\"command\":\"tail -f build.log\"}", .{});
    defer command.deinit();
    const row = presentation(command.value.object) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("tail -f build.log", tool_dispatch.presentationLabelValue(row, command.value.object).?);
}

test "a long label is cut and a control byte in it never survives" {
    const input = try testDecode("{\"action\":\"start\",\"command\":\"x\",\"label\":\"a\\u001b[31mred \\n and a very long tail that goes past the label limit by a lot\"}");
    defer input.deinit(std.testing.allocator);
    const label = input.as(Input).label;
    try std.testing.expect(label.len <= max_label_bytes);
    try std.testing.expect(std.mem.findScalar(u8, label, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, label, '\n') == null);
}

test "a command too long for the restart record is refused" {
    const long = text_utils.repeat("x", 4097);
    try expectRefused("{\"action\":\"start\",\"command\":\"" ++ long ++ "\"}", "put it in a script");
}

test "start and stop name what they need, and list needs nothing" {
    try expectRefused("{\"action\":\"start\"}", "requires command, or every with prompt");
    try expectRefused("{\"action\":\"start\",\"command\":\"  \"}", "requires command, or every with prompt");
    try expectRefused("{\"action\":\"stop\"}", "requires the id");
    try expectRefused("{\"action\":\"watch\"}", "start, list, or stop");
    try expectRefused("[]", "must be an object");
    const list = try testDecode("{\"action\":\"list\"}");
    defer list.deinit(std.testing.allocator);
    try std.testing.expect(readsOnly(list));
    try std.testing.expect(!isCapturedCommand(list));

    // A reminder (`every` + `prompt`) is not a captured command, requires `every`,
    // refuses `until`, and enforces the 4,096-byte prompt cap.
    const rem = try testDecode("{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Triage CVEs\"}");
    defer rem.deinit(std.testing.allocator);
    try std.testing.expectEqual(Action.start, rem.as(Input).action);
    try std.testing.expectEqualStrings("1d", rem.as(Input).every);
    try std.testing.expectEqualStrings("Triage CVEs", rem.as(Input).prompt);
    try std.testing.expectEqualStrings("", rem.as(Input).command);
    try std.testing.expect(!isCapturedCommand(rem));
    try std.testing.expect(!readsOnly(rem));

    const sched = try testDecode("{\"action\":\"start\",\"every\":\"5m\",\"command\":\"curl -fs https://example.com\",\"until\":\"DOWN\"}");
    defer sched.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("5m", sched.as(Input).every);
    try std.testing.expectEqualStrings("curl -fs https://example.com", sched.as(Input).command);
    try std.testing.expectEqualStrings("DOWN", sched.as(Input).until);
    try std.testing.expect(isCapturedCommand(sched));

    try expectRefused("{\"action\":\"start\",\"every\":\"5m\",\"command\":\"echo hi\",\"prompt\":\"remind\"}", "either command or prompt");
    try expectRefused("{\"action\":\"start\",\"prompt\":\"remind\"}", "requires \"every\"");
    try expectRefused("{\"action\":\"start\",\"every\":\"5m\",\"prompt\":\"remind\",\"until\":\"x\"}", "not reminders");
    try expectRefused("{\"action\":\"start\",\"every\":\"10s\",\"command\":\"echo hi\"}", "30s and 30d");
    try expectRefused("{\"action\":\"start\",\"every\":\"\",\"command\":\"echo hi\"}", "30s and 30d");
    const long_prompt = text_utils.repeat("p", monitor.schedule.max_prompt_bytes + 1);
    try expectRefused("{\"action\":\"start\",\"every\":\"5m\",\"prompt\":\"" ++ long_prompt ++ "\"}", "longer than 4096 bytes");
}

test "monitor names a field it does not take and a wrong action in one refusal" {
    const fields_note = "; its fields are action, command, every, prompt, until, label, id";
    try expectRefused("{\"mode\":\"list\"}", "monitor has no field \"mode\"; requires string field \"action\"" ++ fields_note);
    try expectRefused("{\"action\":1,\"cmd\":\"x\"}", "monitor has no field \"cmd\"; field \"action\" must be a string" ++ fields_note);
}

test "a monitor without a registry says where it works" {
    const input = try testDecode("{\"action\":\"list\"}");
    defer input.deinit(std.testing.allocator);
    const result = try call(.{ .allocator = std.testing.allocator }, input);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expect(std.mem.find(u8, result.failure, "not available here") != null);
}

test "list and stop work on the registry, and stop of an unknown id fails" {
    const alloc = std.testing.allocator;
    var registry: monitor.Registry = .{ .alloc = alloc };
    defer registry.deinit();
    const id = try registry.add(alloc, "shell-7", "ci", "gh pr checks 1 --watch", "merged");
    defer alloc.free(id);
    try std.testing.expectEqualStrings("mon-1", id);
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .monitors = &registry };
    const list = try testDecode("{\"action\":\"list\"}");
    defer list.deinit(alloc);
    const listed = try call(ctx, list);
    defer listed.deinit(alloc);
    try std.testing.expectEqualStrings("mon-1\tci\tgh pr checks 1 --watch\tuntil: merged (0/100 events)\n", listed.success);
    const stop = try testDecode("{\"action\":\"stop\",\"id\":\"mon-9\"}");
    defer stop.deinit(alloc);
    const refused = try call(ctx, stop);
    defer refused.deinit(alloc);
    try std.testing.expect(refused == .failure);
    try std.testing.expect(registry.contains("mon-1"));
}

test "a start at the monitor limit reports its own bad every or until first, refuses another monitor, and replaces a held copy of the same one" {
    const alloc = std.testing.allocator;
    var registry: monitor.Registry = .{ .alloc = alloc };
    defer registry.deinit();
    try registry.restoreEntry(.{ .id = "mon-1", .kind = .reminder, .label = "old", .every = "1d", .prompt = "Check backups", .next_run_ms = 5, .workspace_root = "/tmp" }, null, monitor.saved.defaultPauseReason(.unapproved));
    var ids: [monitor.max_monitors - 1][]u8 = undefined;
    var filled: usize = 0;
    defer for (ids[0..filled]) |id| alloc.free(id);
    while (filled < ids.len) : (filled += 1) {
        var prompt_buf: [32]u8 = undefined;
        const prompt = try std.mem.print(&prompt_buf, "Check {d}", .{filled});
        ids[filled] = try registry.addReminder(alloc, "r", prompt, "1d", 86_400_000, 900_000, null);
    }
    try std.testing.expectEqual(@as(usize, monitor.max_monitors), registry.totalCount());
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .monitors = &registry, .workspace_root = "/tmp" };

    // The agent's own request fails on its own error, whatever the limit.
    const too_long = text_utils.repeat("a", regex.max_pattern_bytes + 1);
    const own_errors = [_]struct { args: []const u8, needle: []const u8 }{
        .{ .args = "{\"action\":\"start\",\"every\":\"10s\",\"command\":\"echo hi\"}", .needle = "30s and 30d" },
        .{ .args = "{\"action\":\"start\",\"command\":\"tail -f log\",\"until\":\"(\"}", .needle = "is never closed" },
        .{ .args = "{\"action\":\"start\",\"command\":\"tail -f log\",\"until\":\"" ++ too_long ++ "\"}", .needle = "longer than 1024 bytes" },
    };
    for (own_errors) |case| {
        switch (try decode(ctx, case.args)) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestExpectedFailure;
            },
            .failure => |text| {
                defer alloc.free(text);
                try std.testing.expect(std.mem.find(u8, text, case.needle) != null);
            },
        }
    }

    // A valid start of another monitor meets the limit, and nothing is removed.
    const other = try testDecode("{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Check releases\"}");
    defer other.deinit(alloc);
    const refused = try call(ctx, other);
    defer refused.deinit(alloc);
    try std.testing.expect(refused == .failure);
    try std.testing.expect(std.mem.find(u8, refused.failure, "monitor limit reached") != null);
    try std.testing.expectEqual(@as(usize, monitor.max_monitors), registry.totalCount());
    try std.testing.expect(registry.contains("mon-1"));

    // The same monitor under a new label replaces the held copy fx never approved.
    const same = try testDecode("{\"action\":\"start\",\"every\":\"1d\",\"prompt\":\"Check backups\",\"label\":\"new\"}");
    defer same.deinit(alloc);
    const started = try call(ctx, same);
    defer started.deinit(alloc);
    try std.testing.expect(started == .success);
    try std.testing.expect(std.mem.find(u8, started.success, "started as a reminder") != null);
    try std.testing.expect(!registry.contains("mon-1"));
    try std.testing.expectEqual(@as(usize, monitor.max_monitors), registry.totalCount());
}

test "the session id comes from a running shell result" {
    const id = try sessionId(std.testing.allocator, std.testing.allocator, "{\"session_id\":\"shell-3\",\"state\":\"running\"}");
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("shell-3", id);
    try std.testing.expectError(error.NoSessionId, sessionId(std.testing.allocator, std.testing.allocator, "{\"state\":\"completed\"}"));
    try std.testing.expectError(error.NoSessionId, sessionId(std.testing.allocator, std.testing.allocator, "not json"));
}

test "monitor session id parses the shell result in the scratch allocator and leaves only the id in the turn" {
    const body = "{\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0],\"session_id\":\"shell-3\"}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const id = try sessionId(turn.allocator(), std.testing.allocator, body);
    try std.testing.expectEqualStrings("shell-3", id);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "monitor ended-at-once text parses the shell result in the scratch allocator and leaves only the text in the turn" {
    const body = "{\"pad\":[" ++ text_utils.repeat("1,", 16 * 1024) ++ "0],\"exit_code\":1,\"output_delta\":\"done\"}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const text = try endedAtOnce(turn.allocator(), std.testing.allocator, body);
    try std.testing.expectEqualStrings(
        "monitor not started: the command ended within 2 seconds; it exited with code 1. Its output:\ndone",
        text,
    );
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "start validates until regex and treats empty until as absent" {
    const valid = try testDecode("{\"action\":\"start\",\"command\":\"gh pr checks 1 --watch\",\"until\":\"merged\"}");
    defer valid.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("merged", valid.as(Input).until);

    const empty = try testDecode("{\"action\":\"start\",\"command\":\"gh pr checks 1 --watch\",\"until\":\"\"}");
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", empty.as(Input).until);

    try expectRefused("{\"action\":\"start\",\"command\":\"gh pr checks 1 --watch\",\"until\":\"(\"}", "until");
    try expectRefused("{\"action\":\"start\",\"command\":\"gh pr checks 1 --watch\",\"until\":\"[z-a]\"}", "until");
}

test "start returns actionable rewrite guidance for each unsupported until construct and keeps PatternTooLong text" {
    const cases = [_]struct { until: []const u8, must_contain: []const []const u8 }{
        .{ .until = "(?i)error", .must_contain = &.{ "\"(?i)\" at byte 0 is not supported", "[Ee]rror", "Supported: literals" } },
        .{ .until = "foo\\\\bbar", .must_contain = &.{ "\"\\b\" at byte 3 is not supported", "[^A-Za-z0-9_]", "Supported: literals" } },
        .{ .until = "[0-9]{2}", .must_contain = &.{ "\"{2}\" at byte 5 is not supported", "[0-9][0-9]", "Supported: literals" } },
        .{ .until = "status=(?!200$)", .must_contain = &.{ "\"(?!\" at byte 7 is not supported", "status=[^2]", "Supported: literals" } },
        .{ .until = "(a)\\\\1", .must_contain = &.{ "\"\\1\" at byte 3 is not supported", "Supported: literals" } },
        .{ .until = "a)", .must_contain = &.{ "\")\" at byte 1 has no matching \"(\"", "Supported: literals" } },
    };
    for (cases) |case| {
        const args = try std.testing.allocator.print("{{\"action\":\"start\",\"command\":\"tail -f log\",\"until\":\"{s}\"}}", .{case.until});
        defer std.testing.allocator.free(args);
        switch (try decode(.{ .allocator = std.testing.allocator }, args)) {
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedFailure;
            },
            .failure => |text| {
                defer std.testing.allocator.free(text);
                for (case.must_contain) |needle| {
                    try std.testing.expect(std.mem.find(u8, text, needle) != null);
                }
            },
        }
    }

    const too_long = text_utils.repeat("a", regex.max_pattern_bytes + 1);
    try expectRefused("{\"action\":\"start\",\"command\":\"tail -f log\",\"until\":\"" ++ too_long ++ "\"}", "monitor field \"until\" is longer than 1024 bytes");
}

test "start returns actionable rewrite guidance for backreferences and common syntax errors" {
    const cases = [_]struct { until_json: []const u8, must_contain: []const []const u8 }{
        .{ .until_json = "(a)\\\\1", .must_contain = &.{ "\"\\1\" at byte 3 is not supported", "Write the repeated text out instead", "(ab)ab for (ab)\\1" } },
        .{ .until_json = "a)", .must_contain = &.{ "\")\" at byte 1 has no matching \"(\"", "\\)" } },
        .{ .until_json = "foo(bar", .must_contain = &.{ "the \"(\" at byte 3 is never closed", "\\(" } },
        .{ .until_json = "foo[a-z", .must_contain = &.{ "the \"[\" at byte 3 is never closed", "\\[" } },
        .{ .until_json = "*a", .must_contain = &.{ "\"*\" at byte 0 has nothing to repeat", "\\*" } },
        .{ .until_json = "a**", .must_contain = &.{ "\"*\" at byte 2 has nothing to repeat", "\\*" } },
        .{ .until_json = "|+", .must_contain = &.{ "\"+\" at byte 1 has nothing to repeat", "\\+" } },
        .{ .until_json = "[0-9]{2\\u001b}", .must_contain = &.{ "\"{\" at byte 5 is not valid", "Escape a literal" } },
        .{ .until_json = "[z-a]", .must_contain = &.{ "\"[\" at byte 0 is not valid", "Escape a literal" } },
    };
    for (cases) |case| {
        const args = try std.testing.allocator.print("{{\"action\":\"start\",\"command\":\"tail -f log\",\"until\":\"{s}\"}}", .{case.until_json});
        defer std.testing.allocator.free(args);
        switch (try decode(.{ .allocator = std.testing.allocator }, args)) {
            .input => |input| {
                input.deinit(std.testing.allocator);
                return error.TestExpectedFailure;
            },
            .failure => |text| {
                defer std.testing.allocator.free(text);
                try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
                for (case.must_contain) |needle| {
                    try std.testing.expect(std.mem.find(u8, text, needle) != null);
                }
            },
        }
    }
}

test "a quiet stop releases its own hold and leaves the caller's sink empty" {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    const command_admission = @import("../../core/permissions/command_admission.zig");
    const alloc = std.testing.allocator;
    var runtime = managed_execution.Runtime.init(alloc);
    defer runtime.deinit();
    const command_ctx = command_admission.CommandContext{
        .command = "sleep 30",
        .resolved_cwd = "/tmp",
        .target_os = @import("builtin").target.os.tag,
        .environment = .legacy,
    };
    var prepared = try runtime.startCaptured(alloc, .{
        .execution_id = "quiet-stop",
        .command = command_ctx.command,
        .cwd = command_ctx.resolved_cwd,
        .environment = command_ctx.environment,
        .authority = .{ .shell_allowed = .{ .fingerprint = .init(command_ctx), .source = .yolo } },
        .max_output_bytes = 4096,
        .timeout_ms = 60_000,
        .command_artifact_dir = null,
        .yield_time_ms = 0,
    });
    defer prepared.deinit(alloc);
    try runtime.commitDelivery(prepared.snapshot.execution_id, prepared.reservation_id);

    var caller_commit: ?result_commit.Token = null;
    stopQuietly(.{ .allocator = alloc, .managed_executions = &runtime, .result_commit_sink = &caller_commit }, "quiet-stop");
    try std.testing.expect(caller_commit == null);
    if (runtime.stateFor("quiet-stop")) |state| try std.testing.expect(state != .running);
}
