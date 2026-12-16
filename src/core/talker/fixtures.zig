//! Shared fake transports for Fast Talker tests, on any provider. A
//! `FakeTransport` stands in for a stream provider: it keeps what each
//! request asked for, and answers each input as a test sets it, at once or
//! once the test releases it. A provider adapter's tests can also hand each
//! request to that provider's own serializer (`build_fn`) and keep the exact
//! body it would send. Waits use signals, never sleeps (RULES.md R7.3).

const std = @import("std");
const types = @import("../shared/types.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const reply = @import("reply.zig");

const Allocator = std.mem.Allocator;

/// Requests and inputs one fake keeps.
pub const max_inputs: usize = 8;

/// What the transport returns for one input. Completions borrow static text.
pub const Answer = union(enum) {
    completion: types.ModelCompletion,
    /// The provider refused the request, such as with an HTTP status.
    failure: stream_provider.FailureKind,
    /// The send failed, such as `error.Timeout` past the deadline.
    send_error: anyerror,

    pub fn status(text: []const u8) Answer {
        return .{ .completion = .{ .content = text, .finish_reason = .stop, .usage = sample_usage } };
    }
};

pub const sample_usage: types.Usage = .{ .input_tokens = 120, .output_tokens = 18 };

pub const question_args =
    \\{"questions":[{"question":"Compare the databases or switch to Postgres?","options":[{"label":"Compare them"},{"label":"Switch to Postgres"}]}]}
;

/// Valid and malformed replies, for every provider's tests.
pub const answers = struct {
    pub const status: Answer = .status("{\"intent\":\"status\",\"reply\":\"It's still running.\"}");
    pub const redirect: Answer = .status("{\"intent\":\"redirect\",\"reply\":\"I'll switch to Postgres.\"}");
    pub const clarify: Answer = .{ .completion = .{
        .tool_calls = &.{.{ .id = "call_1", .name = reply.ask_tool_name, .arguments_json = question_args }},
        .finish_reason = .tool_calls,
        .usage = sample_usage,
    } };
    pub const other_tool: Answer = .{ .completion = .{
        .tool_calls = &.{.{ .id = "call_1", .name = "permission_decision", .arguments_json = "{}" }},
        .finish_reason = .tool_calls,
        .usage = sample_usage,
    } };
    pub const bad: Answer = .status("Sure, I'll do that.");
    pub const unavailable: Answer = .{ .failure = .unavailable };
    pub const timeout: Answer = .{ .send_error = error.Timeout };
};

/// Model catalogs for the Codex and Grok routes, read by each provider's own
/// parser (`openai_codex_models.catalogFromBody`,
/// `xai_grok_models.catalogFromBodies`). Each lists a main and a mini model
/// with levels of their own. Codex's `gpt-plain` lists no level, and its
/// parser requires the permission reviewer's model. Grok's main model takes
/// no effort, and `grok-chat` runs on another backend, so Grok's parser
/// leaves it out.
pub const codex_catalog =
    \\{"models":[
    \\{"slug":"gpt-main","visibility":"list","supported_in_api":true,"supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}],"context_window":272000},
    \\{"slug":"gpt-mini","visibility":"list","supported_in_api":true,"supported_reasoning_levels":[{"effort":"none"},{"effort":"low"}],"context_window":272000},
    \\{"slug":"gpt-plain","visibility":"list","supported_in_api":true,"supported_reasoning_levels":[],"context_window":272000},
    \\{"slug":"gpt-5.6-luna","visibility":"list","supported_in_api":true,"supported_reasoning_levels":[{"effort":"low"}],"context_window":272000}
    \\]}
;
pub const grok_catalog =
    \\{"data":[
    \\{"id":"grok-main","model":"grok-main","api_backend":"responses","context_window":500000,"supports_reasoning_effort":false,"reasoning_efforts":[]},
    \\{"id":"grok-mini","model":"grok-mini","api_backend":"responses","context_window":500000,"supports_reasoning_effort":true,"reasoning_efforts":[{"value":"low"},{"value":"high"}]},
    \\{"id":"grok-chat","model":"grok-chat","api_backend":"chat_completions","context_window":500000,"supports_reasoning_effort":true,"reasoning_efforts":[{"value":"low"}]}
    \\]}
;

/// What one request asked for. Text is owned by the fake.
pub const Seen = struct {
    input: u64,
    model: []u8,
    effort: ?types.ReasoningEffort,
    provider_order: [][]u8,
    provider_strict: bool,
    tools: [4][]const u8 = undefined,
    tool_count: usize = 0,
    tool_choice: types.ToolChoice,
    max_output_tokens: ?u32,
    has_deadline: bool,
    secret: ?[]u8,
    tenant: ?[]u8,
    session_id: ?[]u8,
    instructions: []u8,
    message: []u8,
    /// The provider's own body for the request, when `build_fn` is set.
    wire: ?[]u8 = null,

    pub fn toolNames(self: *const Seen) []const []const u8 {
        return self.tools[0..self.tool_count];
    }

    fn deinit(self: *Seen, alloc: Allocator) void {
        alloc.free(self.model);
        for (self.provider_order) |name| alloc.free(name);
        alloc.free(self.provider_order);
        if (self.secret) |text| alloc.free(text);
        if (self.tenant) |text| alloc.free(text);
        if (self.session_id) |text| alloc.free(text);
        alloc.free(self.instructions);
        alloc.free(self.message);
        if (self.wire) |text| alloc.free(text);
    }
};

const Slot = struct {
    input: u64 = 0,
    answer: ?Answer = null,
    /// A request for the input waits for its answer.
    waiting: bool = false,
};

pub const FakeTransport = struct {
    alloc: Allocator,
    io: std.Io,
    /// The provider's serializer, kept in `Seen.wire` for each request.
    build_fn: ?stream_provider.BuildRequestFn = null,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    slots: [max_inputs]Slot = @splat(.{}),
    seen: [max_inputs]Seen = undefined,
    seen_count: usize = 0,

    pub fn init(alloc: Allocator, io: std.Io) FakeTransport {
        return .{ .alloc = alloc, .io = io };
    }

    pub fn deinit(self: *FakeTransport) void {
        for (self.seen[0..self.seen_count]) |*seen| seen.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn provider(self: *FakeTransport) stream_provider.Provider {
        return .{ .context = self, .stream_fn = stream, .trace_name = "fake" };
    }

    /// Answer input `input` with `answer`: at once if its request already
    /// waits, or as soon as it comes.
    pub fn answer(self: *FakeTransport, input: u64, value: Answer) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = self.slotFor(input) orelse @panic("fake transport: too many inputs");
        slot.answer = value;
        self.changed.broadcast(self.io);
    }

    /// Waits until input `input`'s request has come and waits for its answer.
    pub fn waitHeld(self: *FakeTransport, input: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.find(input)) |slot| if (slot.waiting) return;
            self.changed.waitUncancelable(self.io, &self.mutex);
        }
    }

    /// The requests so far, in the order they came. Read only while no
    /// request is being sent.
    pub fn requests(self: *FakeTransport) []const Seen {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.seen[0..self.seen_count];
    }

    fn find(self: *FakeTransport, input: u64) ?*Slot {
        for (&self.slots) |*slot| if (slot.input == input) return slot;
        return null;
    }

    fn slotFor(self: *FakeTransport, input: u64) ?*Slot {
        if (self.find(input)) |slot| return slot;
        for (&self.slots) |*slot| if (slot.input == 0) {
            slot.* = .{ .input = input };
            return slot;
        };
        return null;
    }

    /// Answers as the test says, whatever the request's cancel flag holds: a
    /// transport may return after a cancel, and the attempt decides.
    fn stream(context: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
        const self: *FakeTransport = @ptrCast(@alignCast(context.?));
        const input = inputOf(request) orelse return error.TestRequestWithoutInput;
        try self.keep(input, request);
        try request.admission.admit();
        return switch (try self.wait(input)) {
            .completion => |completion| .{ .completed = .{ .completion = completion } },
            .failure => |kind| .{ .failed = .{ .kind = kind } },
            .send_error => |err| err,
        };
    }

    fn wait(self: *FakeTransport, input: u64) !Answer {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = self.slotFor(input) orelse return error.TestTooManyInputs;
        slot.waiting = true;
        self.changed.broadcast(self.io);
        defer slot.waiting = false;
        while (slot.answer == null) {
            // An owner that stops its tasks cancels this wait.
            self.changed.wait(self.io, &self.mutex) catch return error.Canceled;
        }
        return slot.answer.?;
    }

    fn keep(self: *FakeTransport, input: u64, request: stream_provider.ModelRequest) !void {
        const alloc = self.alloc;
        const wire = if (self.build_fn) |build| try build(null, alloc, request.data()) else null;
        errdefer if (wire) |body| alloc.free(body);
        const model = try alloc.dupe(u8, request.model);
        errdefer alloc.free(model);
        const secret = try dupeOptional(alloc, request.credential.secret());
        errdefer if (secret) |text| alloc.free(text);
        const tenant = try dupeOptional(alloc, request.credential.tenant());
        errdefer if (tenant) |text| alloc.free(text);
        const session_id = try dupeOptional(alloc, request.session_id);
        errdefer if (session_id) |text| alloc.free(text);
        const instructions = try alloc.dupe(u8, if (request.instructions.len == 1) request.instructions[0].content orelse "" else "");
        errdefer alloc.free(instructions);
        const message = try alloc.dupe(u8, request.messages[0].content orelse "");
        errdefer alloc.free(message);
        const order = try dupeList(alloc, request.provider_options.provider_order);
        errdefer {
            for (order) |name| alloc.free(name);
            alloc.free(order);
        }
        var seen: Seen = .{
            .input = input,
            .model = model,
            .effort = request.provider_options.reasoning,
            .provider_order = order,
            .provider_strict = request.provider_options.provider_strict,
            .tool_choice = request.tool_choice,
            .max_output_tokens = request.max_output_tokens,
            .has_deadline = request.deadline != null,
            .secret = secret,
            .tenant = tenant,
            .session_id = session_id,
            .instructions = instructions,
            .message = message,
            .wire = wire,
        };
        for (request.tools.additional_functions) |function| {
            if (seen.tool_count == seen.tools.len) break;
            seen.tools[seen.tool_count] = function.name;
            seen.tool_count += 1;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.seen_count == self.seen.len) return error.TestTooManyRequests;
        self.seen[self.seen_count] = seen;
        self.seen_count += 1;
    }
};

fn dupeList(alloc: Allocator, names: []const []const u8) Allocator.Error![][]u8 {
    const list = try alloc.alloc([]u8, names.len);
    @memset(list, &.{});
    errdefer {
        for (list) |name| alloc.free(name);
        alloc.free(list);
    }
    for (names, list) |name, *kept| kept.* = try alloc.dupe(u8, name);
    return list;
}

fn dupeOptional(alloc: Allocator, text: ?[]const u8) Allocator.Error!?[]u8 {
    return if (text) |value| try alloc.dupe(u8, value) else null;
}

/// The `input` a Talker request's message names.
fn inputOf(request: stream_provider.ModelRequest) ?u64 {
    if (request.messages.len != 1) return null;
    const message = request.messages[0].content orelse return null;
    const prefix = "{\"input\":";
    if (!std.mem.startsWith(u8, message, prefix)) return null;
    const rest = message[prefix.len..];
    const end = std.mem.findScalar(u8, rest, ',') orelse return null;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}
