//! Opt-in external control directory (`--control-dir` / `FX_CONTROL_DIR`) for
//! interactive TUI sessions. When unset, fx performs no directory I/O.
//!
//! Layout under `<root>/<session_id>/`:
//! - `wait.json`: atomic snapshot of the active question, approval, or recovery
//!   prompt; removed when no modal prompt is active or on exit.
//! - `inbox/<id>.json`: one command written atomically by an external caller,
//!   named by its own `id`.
//! - `acks/<id>.json`: atomic receipt written before the inbox file is removed.
//! - `rejected/<name>.json`: a command fx did not apply, moved out of inbox/
//!   after its ack, so the caller can still read what it sent.
//!
//! An `answer_question` names the ask it answers by `wait_id`, the prompt in
//! this process's wait.json, or by `call_id`, the `ask_user_question` call a
//! stopped turn left open: a resume applies a waiting answer for that call
//! before the turn goes on (`takeResumedAnswer`). A live prompt does not know
//! its call id, so a live answer uses `wait_id`. A `quit` while a turn waits
//! or runs closes as a closed window does, so the next launch resumes that
//! turn and a waiting answer can reach it. An approval that allows a
//! tool names its `request_id`, so it can only allow the request it saw.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const types = @import("../shared/types.zig");
const continuation = @import("../continuation/continuation.zig");
const ask_user_question = @import("../../tools/agent/ask_user_question.zig");
const question_answer = @import("../agent/question_answer.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const input_question_runtime = @import("input_question_runtime.zig");
const input_approval_runtime = @import("input_approval_runtime.zig");
const input_submit_runtime = @import("input_submit_runtime.zig");

const Allocator = std.mem.Allocator;

const poll_interval_ms: i64 = 200;
const max_command_bytes: usize = 256 * 1024;
const max_id_bytes: usize = 128;
const max_answers: usize = question_answer.max_questions;

const QuitMode = enum {
    when_rest_or_waiting,
    now,
};

const CommandOp = union(enum) {
    answer_question: struct {
        wait_id: ?[]const u8 = null,
        call_id: ?[]const u8 = null,
        cancel: bool = false,
        answers: []const []const u8 = &.{},
    },
    answer_approval: struct {
        request_id: ?u64 = null,
        decision: types.ToolPermissionDecision,
    },
    answer_recovery: struct {
        wait_id: ?[]const u8 = null,
        choice: []const u8,
    },
    send_prompt: struct {
        text: []const u8,
        if_idle: bool = false,
    },
    quit: struct {
        mode: QuitMode = .when_rest_or_waiting,
    },
};

const Command = struct {
    id: []const u8,
    op_name: []const u8,
    op: CommandOp,
};

const AckStatus = enum {
    applied,
    rejected,
    busy,
};

pub const State = struct {
    root_dir: ?[]u8 = null,
    session_id: ?[]u8 = null,
    session_dir: ?[]u8 = null,
    next_poll_ms: i64 = 0,
    wait_seq: u64 = 0,
    active_wait_id: ?[]u8 = null,
    active_wait_hash: u64 = 0,
    wait_file_present: bool = false,

    fn enabled(self: *const State) bool {
        return self.root_dir != null;
    }

    pub fn configure(self: *State, alloc: Allocator, path: ?[]const u8) !void {
        if (self.root_dir) |old| alloc.free(old);
        self.root_dir = null;
        const raw = path orelse return;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return;
        self.root_dir = try alloc.dupe(u8, trimmed);
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clearWaitFile(alloc);
        if (self.active_wait_id) |id| alloc.free(id);
        if (self.session_dir) |dir| alloc.free(dir);
        if (self.session_id) |id| alloc.free(id);
        if (self.root_dir) |dir| alloc.free(dir);
        self.* = .{};
    }

    fn clearWaitFile(self: *State, alloc: Allocator) void {
        if (!self.wait_file_present) return;
        defer self.wait_file_present = false;
        const dir = self.session_dir orelse return;
        const path = std.Io.Dir.path.join(alloc, &.{ dir, "wait.json" }) catch return;
        defer alloc.free(path);
        // Safe to ignore FileNotFound or teardown I/O failure on exit.
        std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch {};
    }
};

fn isSafeId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

/// Decodes one command JSON payload into `arena`. Never panics on arbitrary
/// bytes; returns `error.InvalidCommand` on any schema or validation error.
fn decodeCommand(arena: Allocator, bytes: []const u8) !Command {
    if (bytes.len == 0 or bytes.len > max_command_bytes) return error.InvalidCommand;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCommand,
    };
    if (root != .object) return error.InvalidCommand;
    const obj = root.object;

    const id_val = obj.get("id") orelse return error.InvalidCommand;
    if (id_val != .string or !isSafeId(id_val.string)) return error.InvalidCommand;
    const op_val = obj.get("op") orelse return error.InvalidCommand;
    if (op_val != .string) return error.InvalidCommand;

    const op_name = op_val.string;
    if (std.mem.eql(u8, op_name, "answer_question")) {
        const wait_id = try optionalNonEmptyString(obj.get("wait_id"));
        const call_id = try optionalNonEmptyString(obj.get("call_id"));
        const cancel = try optionalBool(obj.get("cancel"), false);
        if (cancel) {
            return .{
                .id = id_val.string,
                .op_name = op_name,
                .op = .{ .answer_question = .{ .wait_id = wait_id, .call_id = call_id, .cancel = true } },
            };
        }
        const answers_val = obj.get("answers") orelse return error.InvalidCommand;
        if (answers_val != .array) return error.InvalidCommand;
        const items = answers_val.array.items;
        if (items.len == 0 or items.len > max_answers) return error.InvalidCommand;
        const answers = try arena.alloc([]const u8, items.len);
        for (items, 0..) |item, i| {
            if (item != .string) return error.InvalidCommand;
            if (std.mem.trim(u8, item.string, " \t\r\n").len == 0) return error.InvalidCommand;
            answers[i] = item.string;
        }
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .answer_question = .{ .wait_id = wait_id, .call_id = call_id, .cancel = false, .answers = answers } },
        };
    }

    if (std.mem.eql(u8, op_name, "answer_approval")) {
        const request_id = try optionalU64(obj.get("request_id"));
        const decision_val = obj.get("decision") orelse return error.InvalidCommand;
        if (decision_val != .string) return error.InvalidCommand;
        const decision: types.ToolPermissionDecision = if (std.mem.eql(u8, decision_val.string, "allow_once"))
            .once
        else if (std.mem.eql(u8, decision_val.string, "allow_session"))
            .always
        else if (std.mem.eql(u8, decision_val.string, "deny"))
            .deny
        else
            return error.InvalidCommand;
        // An allow without the request's id could allow a request the caller
        // never saw (RULES.md R4.2); a deny needs none.
        if (decision != .deny and request_id == null) return error.InvalidCommand;
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .answer_approval = .{ .request_id = request_id, .decision = decision } },
        };
    }

    if (std.mem.eql(u8, op_name, "answer_recovery")) {
        const wait_id = try optionalNonEmptyString(obj.get("wait_id"));
        const choice_val = obj.get("choice") orelse return error.InvalidCommand;
        if (choice_val != .string) return error.InvalidCommand;
        if (std.mem.trim(u8, choice_val.string, " \t\r\n").len == 0) return error.InvalidCommand;
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .answer_recovery = .{ .wait_id = wait_id, .choice = choice_val.string } },
        };
    }

    if (std.mem.eql(u8, op_name, "send_prompt")) {
        const text_val = obj.get("text") orelse return error.InvalidCommand;
        if (text_val != .string) return error.InvalidCommand;
        if (std.mem.trim(u8, text_val.string, " \t\r\n").len == 0) return error.InvalidCommand;
        const if_idle = try optionalBool(obj.get("if_idle"), false);
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .send_prompt = .{ .text = text_val.string, .if_idle = if_idle } },
        };
    }

    if (std.mem.eql(u8, op_name, "quit")) {
        const mode_str = try optionalNonEmptyString(obj.get("mode"));
        const mode: QuitMode = if (mode_str == null or std.mem.eql(u8, mode_str.?, "when_rest_or_waiting"))
            .when_rest_or_waiting
        else if (std.mem.eql(u8, mode_str.?, "now"))
            .now
        else
            return error.InvalidCommand;
        return .{
            .id = id_val.string,
            .op_name = op_name,
            .op = .{ .quit = .{ .mode = mode } },
        };
    }

    return error.InvalidCommand;
}

fn optionalNonEmptyString(value: ?std.json.Value) !?[]const u8 {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .string or v.string.len == 0) return error.InvalidCommand;
    return v.string;
}

fn optionalBool(value: ?std.json.Value, default_val: bool) !bool {
    const v = value orelse return default_val;
    if (v == .null) return default_val;
    if (v != .bool) return error.InvalidCommand;
    return v.bool;
}

fn optionalU64(value: ?std.json.Value) !?u64 {
    const v = value orelse return null;
    if (v == .null) return null;
    if (v != .integer or v.integer < 0) return error.InvalidCommand;
    return @intCast(v.integer);
}

/// The ids of the ask a command may answer. A live prompt knows only its
/// `wait_id`; a stopped turn's open call, read back on resume, only its
/// `call_id`.
const OpenAsk = struct {
    wait_id: ?[]const u8 = null,
    call_id: ?[]const u8 = null,
};

const AskMismatch = enum { wrong_call_id, wrong_wait_id };

/// Why a command that names `want_wait_id` and `want_call_id` does not answer
/// `open`, or null when each id it names is `open`'s.
fn askMismatch(want_wait_id: ?[]const u8, want_call_id: ?[]const u8, open: OpenAsk) ?AskMismatch {
    if (want_call_id) |want| {
        const have = open.call_id orelse return .wrong_call_id;
        if (!std.mem.eql(u8, want, have)) return .wrong_call_id;
    }
    if (want_wait_id) |want| {
        const have = open.wait_id orelse return .wrong_wait_id;
        if (!std.mem.eql(u8, want, have)) return .wrong_wait_id;
    }
    return null;
}

/// Whether `cmd` answers the call a stopped turn left open, by its call id.
/// A wait id names a prompt of the process that wrote it, so after a restart
/// it is stale and only the call id counts.
fn answersResumedCall(cmd: Command, open_call_id: []const u8) bool {
    const q = switch (cmd.op) {
        .answer_question => |value| value,
        else => return false,
    };
    const want = q.call_id orelse return false;
    return std.mem.eql(u8, want, open_call_id);
}

/// The `ask_user_question` call a stopped turn left open. Replay answers
/// such a call as one that may have partly run, as the last step of the turn.
const OpenAskCall = struct {
    result: *types.PersistedToolResult,
    arguments_json: []const u8,
};

fn openAskCall(execution: *types.ExecutionMemory) ?OpenAskCall {
    if (execution.tool_steps.len == 0) return null;
    const step = &execution.tool_steps[execution.tool_steps.len - 1];
    for (step.tool_results) |*result| {
        if (!std.mem.eql(u8, result.tool_name, "ask_user_question")) continue;
        if (result.status != .failure) continue;
        if (!std.mem.eql(u8, result.output, continuation.unfinished_call_output)) continue;
        for (step.tool_calls) |call| {
            if (std.mem.eql(u8, call.id, result.tool_call_id)) {
                return .{ .result = result, .arguments_json = call.arguments_json };
            }
        }
    }
    return null;
}

/// The answers of one waiting command, handed to `ask_user_question` as the
/// person's reply, so a resumed call's result is the one a live answer gives.
const WaitingAnswers = struct {
    answers: ?[]const []const u8,

    fn request(raw: ?*anyopaque, alloc: Allocator, entries: []const types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *const WaitingAnswers = @ptrCast(@alignCast(raw.?));
        const answers = self.answers orelse return null;
        if (answers.len != entries.len) return error.AnswerCountMismatch;
        const out = try alloc.alloc([]u8, answers.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |text| alloc.free(text);
            alloc.free(out);
        }
        for (answers) |text| {
            out[filled] = try alloc.dupe(u8, text);
            filled += 1;
        }
        return out;
    }
};

/// A waiting answer that a resumed turn took for its open `ask_user_question`
/// call. Owned by the app's allocator until `settleResumedAnswer`.
pub const ResumedAnswer = struct {
    file_name: []u8,
    cmd_id: []u8,
};

fn encodeAckJson(
    alloc: Allocator,
    id: []const u8,
    op_name: []const u8,
    status: AckStatus,
    reason: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"id\":");
    try text_utils.writeJsonCompact(id, w);
    try w.writeAll(",\"op\":");
    try text_utils.writeJsonCompact(op_name, w);
    try w.writeAll(",\"status\":");
    try text_utils.writeJsonCompact(@tagName(status), w);
    try w.writeAll(",\"reason\":");
    if (reason) |r| {
        try text_utils.writeJsonCompact(r, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

fn questionPromptHash(prompt: *const question_prompt.QuestionPrompt, source: worker_runtime.QuestionPromptSource) u64 {
    var hasher = std.hash.Wyhash.init(0x51a7_0001);
    hasher.update(@tagName(source));
    for (prompt.entries.items) |entry| {
        hasher.update(entry.question);
        hasher.update("\x00");
        for (entry.options.items) |opt| {
            if (opt.is_freeform_slot) continue;
            hasher.update(opt.label);
            hasher.update("\x01");
            if (opt.description) |desc| hasher.update(desc);
            hasher.update("\x02");
        }
    }
    return hasher.final();
}

fn approvalPromptHash(request_id: u64, label: []const u8, command: ?[]const u8) u64 {
    var hasher = std.hash.Wyhash.init(0x51a7_0002);
    hasher.update(std.mem.asBytes(&request_id));
    hasher.update(label);
    if (command) |cmd| hasher.update(cmd);
    return hasher.final();
}

fn encodeQuestionWaitJson(
    alloc: Allocator,
    session_id: []const u8,
    wait_id: []const u8,
    source: worker_runtime.QuestionPromptSource,
    prompt: *const question_prompt.QuestionPrompt,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    const kind: []const u8 = switch (source) {
        .agent_question => "question",
        .route_recovery => "route_recovery",
        .mcp_elicitation => "mcp_elicitation",
    };
    try w.writeAll("{\"schema\":1,\"session_id\":");
    try text_utils.writeJsonCompact(session_id, w);
    try w.writeAll(",\"wait_id\":");
    try text_utils.writeJsonCompact(wait_id, w);
    try w.writeAll(",\"kind\":");
    try text_utils.writeJsonCompact(kind, w);
    try w.writeAll(",\"source\":");
    try text_utils.writeJsonCompact(@tagName(source), w);
    try w.writeAll(",\"questions\":[");
    for (prompt.entries.items, 0..) |entry, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"question\":");
        try text_utils.writeJsonCompact(entry.question, w);
        try w.writeAll(",\"options\":[");
        var opt_written: usize = 0;
        for (entry.options.items) |opt| {
            if (opt.is_freeform_slot) continue;
            if (opt_written > 0) try w.writeByte(',');
            opt_written += 1;
            try w.writeAll("{\"label\":");
            try text_utils.writeJsonCompact(opt.label, w);
            try w.writeAll(",\"description\":");
            if (opt.description) |desc| {
                try text_utils.writeJsonCompact(desc, w);
            } else {
                try w.writeAll("null");
            }
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }
    try w.writeAll("]}\n");
    return out.toOwnedSlice();
}

fn encodeApprovalWaitJson(
    alloc: Allocator,
    session_id: []const u8,
    wait_id: []const u8,
    request_id: u64,
    label: []const u8,
    command: ?[]const u8,
    explanation: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    const tool_name: []const u8 = if (command != null) "shell" else blk: {
        const space = std.mem.findScalar(u8, label, ' ') orelse label.len;
        const dot = std.mem.findScalar(u8, label[0..space], '.') orelse space;
        break :blk label[0..dot];
    };
    const summary: []const u8 = command orelse explanation orelse label;
    try w.writeAll("{\"schema\":1,\"session_id\":");
    try text_utils.writeJsonCompact(session_id, w);
    try w.writeAll(",\"wait_id\":");
    try text_utils.writeJsonCompact(wait_id, w);
    try w.writeAll(",\"kind\":\"approval\",\"source\":\"approval\",\"request_id\":");
    try w.print("{d}", .{request_id});
    try w.writeAll(",\"approval\":{\"tool_name\":");
    try text_utils.writeJsonCompact(tool_name, w);
    try w.writeAll(",\"summary\":");
    try text_utils.writeJsonCompact(summary, w);
    try w.writeAll(",\"choices\":[\"allow_once\",\"allow_session\",\"deny\"]}}\n");
    return out.toOwnedSlice();
}

fn pathIsSymlink(path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

fn ensureSafeDirectoryLayout(alloc: Allocator, root_dir: []const u8, session_id: []const u8) ![]u8 {
    if (!isSafeId(session_id)) return error.InvalidSessionId;
    if (pathIsSymlink(root_dir)) return error.SymlinkRefused;
    const io = io_mod.getIo();
    try std.Io.Dir.cwd().createDirPath(io, root_dir);

    const session_dir = try std.Io.Dir.path.join(alloc, &.{ root_dir, session_id });
    errdefer alloc.free(session_dir);
    if (pathIsSymlink(session_dir)) return error.SymlinkRefused;
    try std.Io.Dir.cwd().createDirPath(io, session_dir);

    inline for (.{ "inbox", "acks", "rejected" }) |sub| {
        const sub_path = try std.Io.Dir.path.join(alloc, &.{ session_dir, sub });
        defer alloc.free(sub_path);
        if (pathIsSymlink(sub_path)) return error.SymlinkRefused;
        try std.Io.Dir.cwd().createDirPath(io, sub_path);
    }

    return session_dir;
}

fn dupeResumedAnswer(alloc: Allocator, file_name: []const u8, cmd_id: []const u8) !ResumedAnswer {
    const owned_name = try alloc.dupe(u8, file_name);
    errdefer alloc.free(owned_name);
    return .{ .file_name = owned_name, .cmd_id = try alloc.dupe(u8, cmd_id) };
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const SessionRt = app_session_runtime.Runtime(App);
        const QuestionRt = input_question_runtime.QuestionRuntime(App);
        const ApprovalRt = input_approval_runtime.ApprovalRuntime(App);
        const SubmitRt = input_submit_runtime.SubmitRuntime(App);
        const AppAgent = @FieldType(App, "main_agent");

        pub fn tick(app: *App) void {
            if (!app.control.enabled()) return;
            const agent = &app.main_agent;
            const session_id = SessionRt.activeSessionId(agent) orelse return;
            if (!ensureSessionReady(app, session_id)) return;

            syncWaitFile(app, session_id);

            const now = io_mod.milliTimestamp();
            if (now < app.control.next_poll_ms) return;
            app.control.next_poll_ms = now + poll_interval_ms;

            pollInbox(app);
        }

        pub fn deinit(app: *App) void {
            app.control.deinit(app.alloc);
        }

        fn ensureSessionReady(app: *App, session_id: []const u8) bool {
            if (app.control.session_id) |current| {
                if (std.mem.eql(u8, current, session_id) and app.control.session_dir != null) return true;
                app.control.clearWaitFile(app.alloc);
                app.alloc.free(current);
                app.control.session_id = null;
                if (app.control.session_dir) |old_dir| app.alloc.free(old_dir);
                app.control.session_dir = null;
                if (app.control.active_wait_id) |old_wait| app.alloc.free(old_wait);
                app.control.active_wait_id = null;
                app.control.active_wait_hash = 0;
            }
            const root_dir = app.control.root_dir orelse return false;
            const dir = ensureSafeDirectoryLayout(app.alloc, root_dir, session_id) catch |err| {
                debug_trace.logf("control", "init_failed err={s} control=off", .{@errorName(err)});
                noteSetupFailed(app, root_dir, err);
                // Off for the rest of the process, so no tick tries again.
                app.alloc.free(root_dir);
                app.control.root_dir = null;
                return false;
            };
            const sid_copy = app.alloc.dupe(u8, session_id) catch {
                app.alloc.free(dir);
                return false;
            };
            app.control.session_id = sid_copy;
            app.control.session_dir = dir;
            app.control.next_poll_ms = 0;
            return true;
        }

        /// Says once that the control dir cannot be used (RULES.md R2.3).
        fn noteSetupFailed(app: *App, root_dir: []const u8, err: anyerror) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buffer: [512]u8 = undefined;
            const body = std.mem.print(&buffer, "fx could not use the control dir {f} ({s}), so control through files is off for this session.", .{ text_utils.terminalSafe(root_dir), @errorName(err) }) catch "fx could not use the control dir, so control through files is off for this session.";
            app.writeDomainNotice(.{ .topic = "control", .tone = .@"error", .body = body }, true) catch |write_err|
                debug_trace.logf("control", "init_failed_notice_failed err={s}", .{@errorName(write_err)});
        }

        fn syncWaitFile(app: *App, session_id: []const u8) void {
            const agent = &app.main_agent;
            const session_dir = app.control.session_dir orelse return;

            if (agent.question_prompt.isActive()) {
                const source = agent.worker.pendingQuestionBatchSource();
                const hash = questionPromptHash(&agent.question_prompt, source);
                if (app.control.wait_file_present and app.control.active_wait_hash == hash) return;
                const wait_id = nextWaitId(app) orelse return;
                const payload = encodeQuestionWaitJson(app.alloc, session_id, wait_id, source, &agent.question_prompt) catch return;
                defer app.alloc.free(payload);
                writeWaitAtomic(app, session_dir, payload, hash);
                return;
            }

            if (agent.approval_prompt.isActive()) {
                const req = agent.approval_prompt.request orelse return;
                const view = req.view();
                const hash = approvalPromptHash(view.id, view.label, view.command);
                if (app.control.wait_file_present and app.control.active_wait_hash == hash) return;
                const wait_id = nextWaitId(app) orelse return;
                const payload = encodeApprovalWaitJson(
                    app.alloc,
                    session_id,
                    wait_id,
                    view.id,
                    view.label,
                    view.command,
                    view.explanation,
                ) catch return;
                defer app.alloc.free(payload);
                writeWaitAtomic(app, session_dir, payload, hash);
                return;
            }

            if (app.control.wait_file_present) {
                app.control.clearWaitFile(app.alloc);
                if (app.control.active_wait_id) |old| app.alloc.free(old);
                app.control.active_wait_id = null;
                app.control.active_wait_hash = 0;
            }
        }

        fn nextWaitId(app: *App) ?[]const u8 {
            app.control.wait_seq += 1;
            const id = app.alloc.print("w_{d}", .{app.control.wait_seq}) catch return null;
            if (app.control.active_wait_id) |old| app.alloc.free(old);
            app.control.active_wait_id = id;
            return id;
        }

        fn writeWaitAtomic(app: *App, session_dir: []const u8, payload: []const u8, hash: u64) void {
            const path = std.Io.Dir.path.join(app.alloc, &.{ session_dir, "wait.json" }) catch return;
            defer app.alloc.free(path);
            if (pathIsSymlink(path)) {
                debug_trace.logf("control", "wait_write_refused reason=symlink", .{});
                return;
            }
            io_mod.writeFileAtomic(app.alloc, path, payload) catch |err| {
                debug_trace.logf("control", "wait_write_failed err={s}", .{@errorName(err)});
                return;
            };
            app.control.active_wait_hash = hash;
            app.control.wait_file_present = true;
        }

        fn pollInbox(app: *App) void {
            const session_dir = app.control.session_dir orelse return;
            const io = io_mod.getIo();
            var inbox_dir = openInbox(app, session_dir) orelse return;
            defer inbox_dir.close(io);

            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const names = inboxNames(arena_state.allocator(), inbox_dir);
            for (names) |name| {
                processInboxFile(app, session_dir, inbox_dir, name);
                if (app.should_exit) break;
            }
        }

        fn openInbox(app: *App, session_dir: []const u8) ?std.Io.Dir {
            const inbox_path = std.Io.Dir.path.join(app.alloc, &.{ session_dir, "inbox" }) catch return null;
            defer app.alloc.free(inbox_path);
            return std.Io.Dir.cwd().openDir(io_mod.getIo(), inbox_path, .{ .iterate = true, .follow_symlinks = false }) catch null;
        }

        /// The inbox's command files, in name order. Allocated in `arena`.
        fn inboxNames(arena: Allocator, inbox_dir: std.Io.Dir) []const []const u8 {
            const io = io_mod.getIo();
            var names: std.ArrayList([]const u8) = .empty;
            var it = inbox_dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .file) continue;
                if (std.mem.startsWith(u8, entry.name, ".")) continue;
                if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
                const copy = arena.dupe(u8, entry.name) catch break;
                names.append(arena, copy) catch break;
            }
            sort_utils.sort([]const u8, names.items, {}, stringLessThan);
            return names.items;
        }

        const InboxRead = union(enum) {
            bytes: []const u8,
            too_large,
        };

        /// Reads one command file. Null when it is not a regular file or
        /// cannot be read.
        fn readInboxFile(arena: Allocator, inbox_dir: std.Io.Dir, name: []const u8) ?InboxRead {
            const io = io_mod.getIo();
            const stat = inbox_dir.statFile(io, name, .{ .follow_symlinks = false }) catch return null;
            if (stat.kind != .file) return null;
            if (stat.size > max_command_bytes) return .too_large;
            var file = inbox_dir.openFile(io, name, .{ .follow_symlinks = false }) catch return null;
            defer file.close(io);
            const bytes = io_mod.readFileToEnd(arena, &file, max_command_bytes) catch |err| switch (err) {
                error.StreamTooLong => return .too_large,
                else => return null,
            };
            return .{ .bytes = bytes };
        }

        fn processInboxFile(app: *App, session_dir: []const u8, inbox_dir: std.Io.Dir, name: []const u8) void {
            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const read = readInboxFile(arena, inbox_dir, name) orelse return;

            const file_id = name[0 .. name.len - ".json".len];
            const bytes = switch (read) {
                .bytes => |value| value,
                .too_large => {
                    writeAck(app, session_dir, file_id, "unknown", .rejected, "command_too_large");
                    keepRejected(app, session_dir, inbox_dir, name, "command_too_large");
                    return;
                },
            };

            const cmd = decodeCommand(arena, bytes) catch {
                writeAck(app, session_dir, file_id, "unknown", .rejected, "invalid_command");
                keepRejected(app, session_dir, inbox_dir, name, "invalid_command");
                return;
            };
            // The caller watches for the ack under the file's name.
            if (!std.mem.eql(u8, cmd.id, file_id)) {
                writeAck(app, session_dir, file_id, cmd.op_name, .rejected, "id_not_file_name");
                keepRejected(app, session_dir, inbox_dir, name, "id_not_file_name");
                return;
            }

            const outcome = applyCommand(app, cmd);
            writeAck(app, session_dir, cmd.id, cmd.op_name, outcome.status, outcome.reason);
            if (outcome.status == .applied) {
                // Safe to ignore: the command is applied and acked, and the
                // caller may have removed its file already.
                inbox_dir.deleteFile(io_mod.getIo(), name) catch {};
            } else {
                keepRejected(app, session_dir, inbox_dir, name, outcome.reason orelse @tagName(outcome.status));
            }
            if (outcome.exit_now) {
                app.control.clearWaitFile(app.alloc);
                // A turn that waits or runs stays open for the next launch, as
                // a closed window leaves it; a graceful exit would cancel it,
                // and its waiting answer could never reach it. Returns only
                // when no turn runs (`app_lifecycle.closeOnHangup`).
                if (comptime @hasDecl(App, "closeOnHangup")) app.closeOnHangup();
                app.should_exit = true;
            } else if (app.control.session_id) |sid| {
                syncWaitFile(app, sid);
            }
        }

        /// Moves a command fx did not apply from inbox/ to rejected/, after its
        /// ack, so it is never dropped unseen (RULES.md R3.8). A command that
        /// cannot move is deleted, so it is not read again on every poll.
        fn keepRejected(app: *App, session_dir: []const u8, inbox_dir: std.Io.Dir, name: []const u8, reason: []const u8) void {
            const io = io_mod.getIo();
            const kept = blk: {
                const dest = std.Io.Dir.path.join(app.alloc, &.{ session_dir, "rejected", name }) catch break :blk false;
                defer app.alloc.free(dest);
                if (pathIsSymlink(dest)) break :blk false;
                inbox_dir.rename(name, std.Io.Dir.cwd(), dest, io) catch break :blk false;
                break :blk true;
            };
            if (kept) {
                debug_trace.logf("control", "command_not_applied file={s} reason={s} kept=rejected", .{ name, reason });
                return;
            }
            debug_trace.logf("control", "command_not_applied file={s} reason={s} dropped=command why=move_failed", .{ name, reason });
            // Safe to ignore: the caller may have removed the file already.
            inbox_dir.deleteFile(io, name) catch {};
        }

        /// Answers the `ask_user_question` call a stopped turn left open with
        /// an `answer_question` waiting in inbox/ for that call, in `execution`,
        /// the turn about to go on. The result is the one a live answer gives.
        /// The caller settles the answer once the turn is queued. Null when the
        /// control dir is off, no call is open, or no answer waits for it.
        pub fn takeResumedAnswer(app: *App, agent: *AppAgent, execution: *types.ExecutionMemory) ?ResumedAnswer {
            if (!app.control.enabled() or agent != &app.main_agent) return null;
            const open = openAskCall(execution) orelse return null;
            const session_id = SessionRt.activeSessionId(agent) orelse return null;
            if (!ensureSessionReady(app, session_id)) return null;
            const session_dir = app.control.session_dir orelse return null;
            const io = io_mod.getIo();
            var inbox_dir = openInbox(app, session_dir) orelse return null;
            defer inbox_dir.close(io);

            var arena_state = std.heap.ArenaAllocator.init(app.alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (inboxNames(arena, inbox_dir)) |name| {
                // A command that is too large, fails to decode, or is not named
                // by its id is the poll's to reject.
                const bytes = switch (readInboxFile(arena, inbox_dir, name) orelse continue) {
                    .bytes => |value| value,
                    .too_large => continue,
                };
                const cmd = decodeCommand(arena, bytes) catch continue;
                if (!std.mem.eql(u8, cmd.id, name[0 .. name.len - ".json".len])) continue;
                const q = switch (cmd.op) {
                    .answer_question => |value| value,
                    else => continue,
                };
                if (!answersResumedCall(cmd, open.result.tool_call_id)) continue;

                var waiting: WaitingAnswers = .{ .answers = if (q.cancel) null else q.answers };
                const output = ask_user_question.executeWithRequester(app.alloc, arena, open.arguments_json, .{
                    .ctx = &waiting,
                    .response_alloc = app.alloc,
                    .request = WaitingAnswers.request,
                }) catch |err| {
                    const reason = if (err == error.AnswerCountMismatch) "answer_count_mismatch" else "submit_failed";
                    writeAck(app, session_dir, cmd.id, cmd.op_name, .rejected, reason);
                    keepRejected(app, session_dir, inbox_dir, name, reason);
                    return null;
                };
                const taken = dupeResumedAnswer(app.alloc, name, cmd.id) catch {
                    app.alloc.free(output);
                    return null;
                };
                app.alloc.free(open.result.output);
                open.result.output = output;
                open.result.status = .success;
                open.result.output_bytes = output.len;
                open.result.stored_output_bytes = output.len;
                debug_trace.logf("control", "resumed_answer_taken id={s} answers={d}", .{ cmd.id, q.answers.len });
                return taken;
            }
            return null;
        }

        /// Acks the answer `takeResumedAnswer` took and removes its file once
        /// its turn is queued, or keeps it in rejected/ when the turn could
        /// not go on. Frees `taken`.
        pub fn settleResumedAnswer(app: *App, taken: ResumedAnswer, applied: bool) void {
            defer {
                app.alloc.free(taken.file_name);
                app.alloc.free(taken.cmd_id);
            }
            const session_dir = app.control.session_dir orelse return;
            const io = io_mod.getIo();
            var inbox_dir = openInbox(app, session_dir) orelse return;
            defer inbox_dir.close(io);
            if (applied) {
                writeAck(app, session_dir, taken.cmd_id, "answer_question", .applied, null);
                // Safe to ignore: the answer is applied and acked, and the
                // caller may have removed its file already.
                inbox_dir.deleteFile(io, taken.file_name) catch {};
                return;
            }
            writeAck(app, session_dir, taken.cmd_id, "answer_question", .rejected, "resume_failed");
            keepRejected(app, session_dir, inbox_dir, taken.file_name, "resume_failed");
        }

        const Outcome = struct {
            status: AckStatus,
            reason: ?[]const u8 = null,
            exit_now: bool = false,
        };

        fn applyCommand(app: *App, cmd: Command) Outcome {
            const agent = &app.main_agent;
            switch (cmd.op) {
                .answer_question => |q| {
                    if (askMismatch(q.wait_id, q.call_id, .{ .wait_id = app.control.active_wait_id })) |why| {
                        return .{ .status = .rejected, .reason = @tagName(why) };
                    }
                    if (!agent.question_prompt.isActive()) {
                        return .{ .status = .rejected, .reason = "no_active_question" };
                    }
                    if (q.cancel) {
                        QuestionRt.cancelQuestionPrompt(app, agent) catch {
                            return .{ .status = .rejected, .reason = "cancel_failed" };
                        };
                        return .{ .status = .applied };
                    }
                    if (q.answers.len != agent.question_prompt.entries.items.len) {
                        return .{ .status = .rejected, .reason = "answer_count_mismatch" };
                    }
                    const applied = QuestionRt.submitExternalAnswers(app, agent, q.answers) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return if (applied) .{ .status = .applied } else .{ .status = .rejected, .reason = "no_active_question" };
                },
                .answer_approval => |a| {
                    if (!agent.approval_prompt.isActive()) {
                        return .{ .status = .rejected, .reason = "no_active_approval" };
                    }
                    if (a.request_id) |want_id| {
                        const req = agent.approval_prompt.request orelse return .{ .status = .rejected, .reason = "no_active_approval" };
                        if (req.id != want_id) {
                            return .{ .status = .rejected, .reason = "wrong_request_id" };
                        }
                    }
                    const applied = ApprovalRt.submitExternalDecision(app, agent, a.decision) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return if (applied) .{ .status = .applied } else .{ .status = .rejected, .reason = "no_active_approval" };
                },
                .answer_recovery => |r| {
                    if (!agent.question_prompt.isActive() or
                        agent.worker.pendingQuestionBatchSource() != .route_recovery)
                    {
                        return .{ .status = .rejected, .reason = "no_active_recovery" };
                    }
                    if (askMismatch(r.wait_id, null, .{ .wait_id = app.control.active_wait_id })) |why| {
                        return .{ .status = .rejected, .reason = @tagName(why) };
                    }
                    const single = [_][]const u8{r.choice};
                    const applied = QuestionRt.submitExternalAnswers(app, agent, &single) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return if (applied) .{ .status = .applied } else .{ .status = .rejected, .reason = "no_active_recovery" };
                },
                .send_prompt => |p| {
                    if (p.if_idle and (agent.worker.isProcessing() or
                        agent.question_prompt.isActive() or
                        agent.approval_prompt.isActive()))
                    {
                        return .{ .status = .busy, .reason = "agent_busy" };
                    }
                    const result = SubmitRt.submitExternalPrompt(app, agent, p.text) catch {
                        return .{ .status = .rejected, .reason = "submit_failed" };
                    };
                    return switch (result) {
                        .applied => .{ .status = .applied },
                        .busy => .{ .status = .busy, .reason = "held_list_full" },
                        .rejected => .{ .status = .rejected, .reason = "prompt_rejected" },
                    };
                },
                .quit => |q| {
                    const resting_or_waiting = !agent.worker.isProcessing() or
                        agent.question_prompt.isActive() or
                        agent.approval_prompt.isActive();
                    if (q.mode == .when_rest_or_waiting and !resting_or_waiting) {
                        return .{ .status = .busy, .reason = "turn_running" };
                    }
                    return .{ .status = .applied, .exit_now = true };
                },
            }
        }

        fn writeAck(
            app: *App,
            session_dir: []const u8,
            id: []const u8,
            op_name: []const u8,
            status: AckStatus,
            reason: ?[]const u8,
        ) void {
            if (!isSafeId(id)) return;
            const file_name = app.alloc.print("{s}.json", .{id}) catch return;
            defer app.alloc.free(file_name);
            const path = std.Io.Dir.path.join(app.alloc, &.{ session_dir, "acks", file_name }) catch return;
            defer app.alloc.free(path);
            if (pathIsSymlink(path)) return;
            const payload = encodeAckJson(app.alloc, id, op_name, status, reason) catch return;
            defer app.alloc.free(payload);
            io_mod.writeFileAtomic(app.alloc, path, payload) catch |err| {
                debug_trace.logf("control", "ack_write_failed id={s} err={s}", .{ id, @errorName(err) });
            };
        }
    };
}

test "decodeCommand parses every supported op and rejects unsafe ids and malformed input" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q = try decodeCommand(
        arena,
        "{\"id\":\"cmd-1\",\"op\":\"answer_question\",\"wait_id\":\"w_1\",\"answers\":[\"Release\",\"Custom text\"]}",
    );
    try std.testing.expectEqualStrings("cmd-1", q.id);
    try std.testing.expectEqual(@as(usize, 2), q.op.answer_question.answers.len);
    try std.testing.expectEqualStrings("w_1", q.op.answer_question.wait_id.?);

    const cancel_q = try decodeCommand(
        arena,
        "{\"id\":\"cmd-2\",\"op\":\"answer_question\",\"cancel\":true}",
    );
    try std.testing.expect(cancel_q.op.answer_question.cancel);

    const a = try decodeCommand(
        arena,
        "{\"id\":\"cmd-3\",\"op\":\"answer_approval\",\"request_id\":7,\"decision\":\"deny\"}",
    );
    try std.testing.expectEqual(@as(?u64, 7), a.op.answer_approval.request_id);
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, a.op.answer_approval.decision);

    const p = try decodeCommand(
        arena,
        "{\"id\":\"cmd-4\",\"op\":\"send_prompt\",\"text\":\"run tests\",\"if_idle\":true}",
    );
    try std.testing.expectEqualStrings("run tests", p.op.send_prompt.text);
    try std.testing.expect(p.op.send_prompt.if_idle);

    const quit = try decodeCommand(arena, "{\"id\":\"cmd-5\",\"op\":\"quit\"}");
    const by_call = try decodeCommand(
        arena,
        "{\"id\":\"cmd-6\",\"op\":\"answer_question\",\"call_id\":\"call_1\",\"answers\":[\"Yes\"]}",
    );
    try std.testing.expectEqualStrings("call_1", by_call.op.answer_question.call_id.?);
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_question\",\"call_id\":\"\",\"answers\":[\"Yes\"]}"));
    try std.testing.expectEqual(QuitMode.when_rest_or_waiting, quit.op.quit.mode);

    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"../escape\",\"op\":\"quit\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"unknown\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_question\",\"answers\":[]}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"send_prompt\",\"text\":\"   \"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "not json"));
    // An allow must name the request it allows; a deny need not.
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"decision\":\"allow_once\"}"));
    try std.testing.expectError(error.InvalidCommand, decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"decision\":\"allow_session\"}"));
    const bare_deny = try decodeCommand(arena, "{\"id\":\"ok\",\"op\":\"answer_approval\",\"decision\":\"deny\"}");
    try std.testing.expectEqual(@as(?u64, null), bare_deny.op.answer_approval.request_id);
}

test "ensureSafeDirectoryLayout creates inbox and acks and refuses symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;
    const base = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(base);

    const root = try std.Io.Dir.path.join(alloc, &.{ base, "ctrl" });
    defer alloc.free(root);
    const sdir = try ensureSafeDirectoryLayout(alloc, root, "sess-1");
    defer alloc.free(sdir);

    const inbox = try std.Io.Dir.path.join(alloc, &.{ sdir, "inbox" });
    defer alloc.free(inbox);
    const acks = try std.Io.Dir.path.join(alloc, &.{ sdir, "acks" });
    defer alloc.free(acks);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, inbox, .{ .follow_symlinks = false });
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, acks, .{ .follow_symlinks = false });
    const rejected = try std.Io.Dir.path.join(alloc, &.{ sdir, "rejected" });
    defer alloc.free(rejected);
    _ = try std.Io.Dir.cwd().statFile(std.testing.io, rejected, .{ .follow_symlinks = false });

    if (builtin.target.os.tag != .windows) {
        const target = try std.Io.Dir.path.join(alloc, &.{ base, "elsewhere" });
        defer alloc.free(target);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, target);
        const linked = try std.Io.Dir.path.join(alloc, &.{ base, "linked-ctrl" });
        defer alloc.free(linked);
        try std.Io.Dir.cwd().symLink(std.testing.io, target, linked, .{ .is_directory = true });
        try std.testing.expectError(error.SymlinkRefused, ensureSafeDirectoryLayout(alloc, linked, "sess-2"));
    }
}

test "an answer matches a live ask by wait_id and a resumed open call by call_id" {
    try std.testing.expectEqual(@as(?AskMismatch, null), askMismatch(null, null, .{ .wait_id = "w_3" }));
    try std.testing.expectEqual(@as(?AskMismatch, null), askMismatch("w_3", null, .{ .wait_id = "w_3" }));
    try std.testing.expectEqual(@as(?AskMismatch, .wrong_wait_id), askMismatch("w_2", null, .{ .wait_id = "w_3" }));
    try std.testing.expectEqual(@as(?AskMismatch, .wrong_wait_id), askMismatch("w_2", null, .{}));
    // A live prompt has no call id, so an answer for a call waits for a resume.
    try std.testing.expectEqual(@as(?AskMismatch, .wrong_call_id), askMismatch(null, "call_1", .{ .wait_id = "w_3" }));
}

test "after a restart an answer matches the open call by call_id and a stale wait_id does not matter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stale_wait = try decodeCommand(arena, "{\"id\":\"c1\",\"op\":\"answer_question\",\"call_id\":\"call_1\",\"wait_id\":\"w_9\",\"answers\":[\"Blue\",\"Two\"]}");
    try std.testing.expect(answersResumedCall(stale_wait, "call_1"));
    try std.testing.expect(!answersResumedCall(stale_wait, "call_2"));
    const by_wait = try decodeCommand(arena, "{\"id\":\"c2\",\"op\":\"answer_question\",\"wait_id\":\"w_9\",\"answers\":[\"Blue\"]}");
    try std.testing.expect(!answersResumedCall(by_wait, "call_1"));
    const prompt = try decodeCommand(arena, "{\"id\":\"c3\",\"op\":\"send_prompt\",\"text\":\"call_1\"}");
    try std.testing.expect(!answersResumedCall(prompt, "call_1"));
}

fn unfinishedResult(call_id: []const u8, tool_name: []const u8) types.PersistedToolResult {
    const output = continuation.unfinished_call_output;
    return .{
        .tool_call_id = @constCast(call_id),
        .tool_name = @constCast(tool_name),
        .status = .failure,
        .output = @constCast(output),
        .output_bytes = output.len,
        .stored_output_bytes = output.len,
    };
}

test "openAskCall finds only the ask_user_question call a stopped turn left open" {
    const ask_args = "{\"questions\":[]}";
    var calls = [_]types.ToolCall{
        .{ .id = "call_sh", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call_ask", .name = "ask_user_question", .arguments_json = ask_args },
    };
    var results = [_]types.PersistedToolResult{
        unfinishedResult("call_sh", "shell"),
        unfinishedResult("call_ask", "ask_user_question"),
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var execution: types.ExecutionMemory = .{ .tool_steps = &steps };

    const open = openAskCall(&execution).?;
    try std.testing.expectEqualStrings("call_ask", open.result.tool_call_id);
    try std.testing.expectEqualStrings(ask_args, open.arguments_json);

    // An answered call is not open.
    results[1].status = .success;
    try std.testing.expect(openAskCall(&execution) == null);
    var empty: types.ExecutionMemory = .{};
    try std.testing.expect(openAskCall(&empty) == null);
}

test "a waiting answer gives the open call the result a live answer gives" {
    const alloc = std.testing.allocator;
    const args = "{\"questions\":[{\"question\":\"Which branch?\",\"options\":[{\"label\":\"Main\"},{\"label\":\"Feature\"}]}]}";
    const run = struct {
        fn run(answers: ?[]const []const u8) ![]u8 {
            var waiting: WaitingAnswers = .{ .answers = answers };
            return ask_user_question.executeWithRequester(std.testing.allocator, std.testing.allocator, args, .{
                .ctx = &waiting,
                .response_alloc = std.testing.allocator,
                .request = WaitingAnswers.request,
            });
        }
    }.run;

    const answered = try run(&.{"Feature"});
    defer alloc.free(answered);
    try std.testing.expectEqualStrings("[{\"question\":\"Which branch?\",\"answer\":\"Feature\"}]", answered);

    const cancelled = try run(null);
    defer alloc.free(cancelled);
    try std.testing.expectEqualStrings(ask_user_question.cancel_sentinel, cancelled);

    try std.testing.expectError(error.AnswerCountMismatch, run(&.{ "Main", "Extra" }));
}

const control_dir_command_buffer_bytes = 4096;

fn fuzzDecodeCommand(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var buffer: [control_dir_command_buffer_bytes]u8 = undefined;
    const input = buffer[0..@intCast(smith.slice(&buffer))];
    const cmd = decodeCommand(arena_state.allocator(), input) catch return;
    try std.testing.expect(isSafeId(cmd.id));
    const ack = try encodeAckJson(arena_state.allocator(), cmd.id, cmd.op_name, .applied, null);
    try std.testing.expect(ack.len > 0);
}

test "control dir command decoder parses or rejects fuzzed bytes" {
    try std.testing.fuzz({}, fuzzDecodeCommand, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"id\":\"cmd-1\",\"op\":\"answer_question\",\"wait_id\":\"w_1\",\"answers\":[\"Yes\"]}",
            "{\"id\":\"cmd-2\",\"op\":\"answer_approval\",\"request_id\":1,\"decision\":\"deny\"}",
            "{\"id\":\"cmd-3\",\"op\":\"send_prompt\",\"text\":\"hello\"}",
            "{\"id\":\"cmd-4\",\"op\":\"quit\"}",
            "{\"id\":\"../bad\",\"op\":\"quit\"}",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").control_dir_command.*),
    });
}

test "control dir command saved fuzz inputs fit the fuzz buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").control_dir_command, control_dir_command_buffer_bytes);
}
