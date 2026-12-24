const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const result_store = @import("../../core/session/result_store.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const io_mod = @import("../../core/shared/io.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const model_context_encoding = @import("../../core/shared/model_context_encoding.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const compactor = @import("../../core/compactor/compactor.zig");
const read_result_presentation = @import("../../core/tooling/read_tool_result_presentation.zig");
const types = @import("../../core/shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    handle: []u8,
    selector: union(enum) {
        range: struct {
            start_byte: usize = 1,
            byte_count: usize = result_store.read_default_bytes,
        },
        query: []u8,
        /// Searches every turn, tool call and earlier compaction saved by
        /// context compaction.
        search: [][]u8,
    } = .{ .range = .{} },
    /// `handle` is the file of a record compaction saved, which `validate`
    /// found for its ID.
    opens_record: bool = false,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.handle);
        switch (self.selector) {
            .range => {},
            .query => |query| alloc.free(query),
            .search => |phrases| {
                for (phrases) |phrase| alloc.free(phrase);
                alloc.free(phrases);
            },
        }
        self.* = .{ .handle = &.{} };
    }
};

/// The fields read_tool_result takes, in the order its schema advertises them
/// (`src/builtins/tools.zig` pins the two lists equal).
pub const fields = [_][]const u8{ "handle", "query", "start_byte", "byte_count", "search" };

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var decoder: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "read_tool_result" };
    var parsed = decoder.parse(args_json) catch |err| return .{ .failure = try decoder.takeFailure(err) };
    defer parsed.deinit();
    if (try besideRequestFailure(ctx.allocator, parsed.value.object)) |failure| return .{ .failure = failure };
    // The row reads the request the same way (read_tool_result_presentation.zig).
    const args = (try tool_args.unwrapRequest(parsed.arena.allocator(), parsed.value.object)) orelse {
        return .{ .failure = try ctx.allocator.dupe(u8, "read_tool_result field \"request\" must be an object") };
    };
    decoder.onlyFields(args, &fields) catch |err| return .{ .failure = try decoder.takeFailure(err) };
    if (args.get("search")) |value| {
        // search reads saved history and ignores a handle, so a call that
        // sends both meant to look inside the handle's output.
        if (args.get("handle")) |handle| if (handle != .null) {
            return .{ .failure = try ctx.allocator.dupe(u8, "read_tool_result: search finds saved turns and takes no handle; to find text in this handle's output, pass query instead") };
        };
        return decodeSearch(ctx.allocator, value);
    }
    const handle = decoder.requiredString(args, "handle") catch |err| return .{ .failure = try decoder.takeFailure(err) };

    // Check the selector fields before allocating the input, so a rejected
    // call leaves nothing to free.
    var start_byte: ?usize = null;
    if (args.get("start_byte")) |value| {
        const parsed_start = parsePositiveInteger(value) orelse {
            return .{ .failure = try ctx.allocator.dupe(u8, "read_tool_result field \"start_byte\" must be a positive integer") };
        };
        start_byte = @intCast(parsed_start);
    }
    var byte_count: ?usize = null;
    if (args.get("byte_count")) |value| {
        const parsed_count = parsePositiveInteger(value) orelse {
            return .{ .failure = try ctx.allocator.dupe(u8, "read_tool_result field \"byte_count\" must be a positive integer") };
        };
        byte_count = @intCast(@min(parsed_count, result_store.read_max_bytes));
    }
    var query: ?[]const u8 = null;
    if (args.get("query")) |value| {
        if (value != .string) {
            return .{ .failure = try ctx.allocator.dupe(u8, "read_tool_result field \"query\" must be a string") };
        }
        if (value.string.len > 0) query = value.string;
    }

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .handle = try ctx.allocator.dupe(u8, handle) };
    errdefer input.deinit(ctx.allocator);
    if (start_byte) |value| input.selector.range.start_byte = value;
    if (byte_count) |value| input.selector.range.byte_count = value;
    if (query) |value| input.selector = .{ .query = try ctx.allocator.dupe(u8, value) };

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

/// A call that wraps its fields in `request` sends nothing beside it, since
/// unwrapping reads only `request`. Returns the refusal, owned by the caller,
/// or null when the call has no wrapper or nothing beside it.
fn besideRequestFailure(alloc: Allocator, args: std.json.ObjectMap) Allocator.Error!?[]u8 {
    const request = args.get("request") orelse return null;
    if (request == .null) return null;
    const unknown = tool_args.unknownFields(args, &.{"request"});
    if (unknown.count == 0) return null;
    return try alloc.print(
        "read_tool_result {s} {f} beside \"request\"; its fields are {s}, all inside \"request\" or all without it",
        .{ unknown.hasNoText(), unknown, comptime tool_args.fieldList(&fields) },
    );
}

/// Takes any number of phrases: `compactor.search` looks for the first
/// `compactor.max_search_phrases` and names the rest in its result.
fn decodeSearch(alloc: Allocator, value: std.json.Value) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const invalid = "read_tool_result field \"search\" must be one or more non-empty strings";
    const items: []const std.json.Value = switch (value) {
        .string => (&value)[0..1],
        .array => |array| array.items,
        else => return .{ .failure = try alloc.dupe(u8, invalid) },
    };
    if (items.len == 0) return .{ .failure = try alloc.dupe(u8, invalid) };
    for (items) |item| {
        if (item != .string or std.mem.trim(u8, item.string, " \t\r\n").len == 0) return .{ .failure = try alloc.dupe(u8, invalid) };
    }
    const input = try alloc.create(Input);
    errdefer alloc.destroy(input);
    input.* = .{ .handle = &.{} };
    const phrases = try alloc.alloc([]u8, items.len);
    var copied: usize = 0;
    errdefer {
        for (phrases[0..copied]) |phrase| alloc.free(phrase);
        alloc.free(phrases);
    }
    for (items, phrases) |item, *phrase| {
        phrase.* = try alloc.dupe(u8, item.string);
        copied += 1;
    }
    input.selector = .{ .search = phrases };
    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn parsePositiveInteger(value: std.json.Value) ?i64 {
    if (value != .integer or value.integer < 1) return null;
    return value.integer;
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn validate(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    const input = erased.as(Input);
    if (input.selector == .search) return null;
    const normalization = read_result_presentation.classifyHandleNormalization(input.handle);
    if (normalization.trimmed.len == 0) return try ctx.allocator.dupe(u8, "read_tool_result field \"handle\" must not be empty");
    var record_buffer: compactor.RecordFileBuffer = undefined;
    if (compactor.recordFile(&record_buffer, normalization.trimmed)) |file| {
        // A turn, tool call or earlier compaction saved by compaction, opened
        // by its ID (M12, T12, L2).
        const owned = try ctx.allocator.dupe(u8, file);
        ctx.allocator.free(input.handle);
        input.handle = owned;
        input.opens_record = true;
        return null;
    }
    if (normalization.suffix.len > 0 or !std.mem.eql(u8, input.handle, normalization.trimmed)) {
        const owned = try std.mem.concat(ctx.allocator, u8, &.{ normalization.trimmed, normalization.suffix });
        ctx.allocator.free(input.handle);
        input.handle = owned;
    }
    return null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    if (input.selector == .search) {
        const capability = ctx.session_child_capability orelse return .{
            .failure = try ctx.allocator.dupe(u8, "Nothing is saved: this session has no tool-result store."),
        };
        const queries: []const []const u8 = input.selector.search;
        const output = compactor.search(ctx.allocator, result_store.compactorStore(capability), queries) catch |err| return tool_result_errors.failureForError(
            ctx,
            try fmt_rt.allocPrint(ctx.allocator, "Searching saved turns, tool calls and earlier compactions failed: {s}", .{@errorName(err)}),
            err,
        );
        return .{ .success = output };
    }
    if (result_store.isImageHandle(input.handle)) {
        const capability = ctx.session_child_capability orelse return .{
            .failure = try ctx.allocator.dupe(u8, "No active session image store is available."),
        };
        if (input.selector == .query or input.selector.range.start_byte != 1) return .{
            .failure = try ctx.allocator.dupe(u8, "Stored images are read as complete images. Use the handle without a query or byte offset."),
        };
        const images = result_store.loadToolImages(ctx.allocator, capability, input.handle) catch |err| {
            return formatReadFailureResult(ctx, input.handle, err);
        };
        errdefer @import("../../core/shared/types.zig").freeToolImages(ctx.allocator, images);
        return .{ .rich = .{
            .text = try ctx.allocator.dupe(u8, "Stored tool images attached to this result. They are sent to the model with your next request when this model accepts image input; when they cannot be sent, that request notes why and what to do instead."),
            .images = images,
            .is_error = false,
        } };
    }
    if (ctx.session_child_capability == null and
        ctx.ephemeral_command_replay == null and
        ctx.tool_result_dir == null)
    {
        return .{ .failure = try ctx.allocator.dupe(u8, "No active session tool-result store is available.") };
    }

    const output = readOutput(ctx, input) catch |err| {
        return formatReadFailureResult(ctx, input.handle, err);
    };
    errdefer ctx.allocator.free(output);
    if (input.opens_record) if (ctx.session_child_capability) |capability| try reportOpenedRecord(ctx, capability, input.handle);
    return .{ .success = output };
}

/// The most bytes of a record `reportOpenedRecord` reads: its index line, the
/// call's id, and arguments of any common call.
const max_record_head_bytes = 8 * 1024;

/// Reports what the saved call a record holds did, read from the record's
/// head, so the call's row can say it live and after a resume (D105). The
/// result the model reads does not change. A head that names no call, or
/// one fx cannot read, leaves the row without a name.
fn reportOpenedRecord(
    ctx: tool_dispatch.DispatchContext,
    capability: *session_child_store.SessionChildCapability,
    file: []const u8,
) Allocator.Error!void {
    if (ctx.tool_result_memory_sink == null) return;
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = result_store.compactorStore(capability).read(arena, file, max_record_head_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The record was just read whole, so this is rare, and the store
        // traces a failure other than a missing file. The row only goes
        // without the saved call's name.
        else => return,
    };
    const record = try read_result_presentation.openedRecord(arena, head) orelse return;
    tool_dispatch.reportToolResultMemory(ctx, .{ .opened_record = .{
        .kind = record.kind,
        .target = try ctx.allocator.dupe(u8, record.target),
    } });
}

fn readOutput(ctx: tool_dispatch.DispatchContext, input: *Input) ![]u8 {
    const response_cap = @min(result_store.read_max_bytes, ctx.max_tool_result_bytes);
    if (ctx.session_child_capability) |capability| {
        const ordinary = switch (input.selector) {
            .query => |query| result_store.searchByQueryManagedWithCap(ctx.allocator, capability, input.handle, query, response_cap),
            .range => |range| result_store.readByRangeManagedWithCap(ctx.allocator, capability, input.handle, range.start_byte, range.byte_count, response_cap),
            .search => unreachable,
        };
        return ordinary catch |err| switch (err) {
            error.ResultHandleNotFound => switch (input.selector) {
                .query => |query| command_replay_store.searchAgentQueryManaged(
                    ctx.allocator,
                    capability,
                    input.handle,
                    query,
                    response_cap,
                ),
                .range => |range| command_replay_store.readAgentPageManagedWithCap(
                    ctx.allocator,
                    capability,
                    input.handle,
                    range.start_byte,
                    range.byte_count,
                    response_cap,
                ),
                .search => unreachable,
            },
            else => return err,
        };
    }

    if (ctx.ephemeral_command_replay) |store| {
        return switch (input.selector) {
            .query => |query| command_replay_store.searchAgentQueryEphemeral(
                ctx.allocator,
                store,
                input.handle,
                query,
                response_cap,
            ),
            .range => |range| command_replay_store.readAgentPageEphemeralWithCap(
                ctx.allocator,
                store,
                input.handle,
                range.start_byte,
                range.byte_count,
                response_cap,
            ),
            .search => unreachable,
        };
    }

    const dir = ctx.tool_result_dir.?;
    return switch (input.selector) {
        .query => |query| result_store.searchByQueryWithCap(ctx.allocator, dir, input.handle, query, response_cap),
        .range => |range| result_store.readByRangeWithCap(ctx.allocator, dir, input.handle, range.start_byte, range.byte_count, response_cap),
        .search => unreachable,
    };
}

fn formatReadFailureResult(ctx: tool_dispatch.DispatchContext, handle: []const u8, err: anyerror) !tool_dispatch.ToolResult {
    const safe_handle = model_context_encoding.scalar(handle);
    const model_text = if (err == error.ResultHandleNotFound)
        try ctx.allocator.print(
            "read_tool_result failed for handle {f}: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.",
            .{safe_handle},
        )
    else
        try ctx.allocator.print("read_tool_result failed for handle {f}: {s}", .{ safe_handle, @errorName(err) });
    return tool_result_errors.failureForError(ctx, model_text, err);
}

fn formatReadFailure(alloc: Allocator, handle: []const u8, err: anyerror) ![]u8 {
    const res = try formatReadFailureResult(.{ .allocator = alloc }, handle, err);
    return res.failure;
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

/// Labels each call by what it reads. See `read_tool_result_presentation.zig`.
pub const presentation = read_result_presentation.presentation;

test "read_tool_result decode parses its arguments in the scratch allocator and leaves only the input in the turn" {
    // The null field's escaped name decodes to 8 KiB, which only the parse holds.
    const arguments = "{\"handle\":\"result-1\",\"" ++ text_utils.repeat("\\u0070", 8 * 1024) ++ "\":null}";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const input = switch (try decode(.{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator }, arguments)) {
        .input => |value| value.as(Input),
        .failure => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("result-1", input.handle);
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "read_tool_result decodes range and query inputs" {
    const alloc = std.testing.allocator;
    const decoded_range = try decode(.{ .allocator = alloc }, "{\"handle\":\"h.txt\",\"start_byte\":2,\"byte_count\":9}");
    const range_input = switch (decoded_range) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer range_input.deinit(alloc);
    const typed_range = range_input.as(Input);
    switch (typed_range.selector) {
        .range => |range| {
            try std.testing.expectEqual(@as(usize, 2), range.start_byte);
            try std.testing.expectEqual(@as(usize, 9), range.byte_count);
        },
        .query => return error.TestUnexpectedDecodeFailure,
        .search => return error.TestUnexpectedDecodeFailure,
    }

    const decoded_query = try decode(.{ .allocator = alloc }, "{\"handle\":\"h.txt\",\"query\":\"needle\"}");
    const query_input = switch (decoded_query) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer query_input.deinit(alloc);
    const typed_query = query_input.as(Input);
    try std.testing.expectEqualStrings("h.txt", typed_query.handle);
    switch (typed_query.selector) {
        .query => |query| try std.testing.expectEqualStrings("needle", query),
        .range => return error.TestUnexpectedDecodeFailure,
        .search => return error.TestUnexpectedDecodeFailure,
    }
}

test "read_tool_result rejects bad range and query fields without leaking" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { args: []const u8, message: []const u8 }{
        .{ .args = "{\"handle\":\"h.txt\",\"start_byte\":0}", .message = "read_tool_result field \"start_byte\" must be a positive integer" },
        .{ .args = "{\"handle\":\"h.txt\",\"byte_count\":-1}", .message = "read_tool_result field \"byte_count\" must be a positive integer" },
        .{ .args = "{\"handle\":\"h.txt\",\"query\":7}", .message = "read_tool_result field \"query\" must be a string" },
    };
    for (cases) |case| {
        const decoded = try decode(.{ .allocator = alloc }, case.args);
        switch (decoded) {
            .input => |input| {
                input.deinit(alloc);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| {
                defer alloc.free(failure);
                try std.testing.expectEqualStrings(case.message, failure);
            },
        }
    }
}

test "read_tool_result refuses search with a handle and points to query" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"handle\":\"h.txt\",\"search\":[\"CHECKSUM\"]}");
    switch (decoded) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expect(std.mem.find(u8, failure, "pass query") != null);
        },
    }
    const without_handle = try decode(.{ .allocator = alloc }, "{\"handle\":null,\"search\":[\"CHECKSUM\"]}");
    switch (without_handle) {
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expect(input.as(Input).selector == .search);
        },
        .failure => |failure| {
            alloc.free(failure);
            return error.TestUnexpectedResult;
        },
    }
}

test "read_tool_result decodes nested model requests" {
    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"request\":{\"handle\":\"h.txt\",\"query\":\"needle\"}}",
    );
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer input.deinit(alloc);
    const typed = input.as(Input);
    try std.testing.expectEqualStrings("h.txt", typed.handle);
    switch (typed.selector) {
        .query => |query| try std.testing.expectEqualStrings("needle", query),
        .range => return error.TestUnexpectedDecodeFailure,
        .search => return error.TestUnexpectedDecodeFailure,
    }
}

test "read_tool_result refuses a field beside its request wrapper, even one it takes inside" {
    const fields_text = "its fields are handle, query, start_byte, byte_count, search, all inside \"request\" or all without it";
    try expectDecodeFailure(
        "{\"request\":{\"handle\":\"T1\"},\"byte_cout\":10}",
        "read_tool_result has no field \"byte_cout\" beside \"request\"; " ++ fields_text,
    );
    try expectDecodeFailure(
        "{\"query\":\"x\",\"request\":{\"handle\":\"T1\"}}",
        "read_tool_result has no field \"query\" beside \"request\"; " ++ fields_text,
    );
    try expectDecodeFailure(
        "{\"request\":\"{\\\"handle\\\":\\\"T1\\\"}\",\"a\\u001b[2J\":1}",
        "read_tool_result has no field \"a\\u001b[2J\" beside \"request\"; " ++ fields_text,
    );
    // Every field beside the wrapper is named in one refusal.
    try expectDecodeFailure(
        "{\"request\":{\"handle\":\"T1\"},\"byte_cout\":10,\"skip\":null,\"query\":\"x\"}",
        "read_tool_result has no fields \"byte_cout\", \"query\" beside \"request\"; " ++ fields_text,
    );
    // A null request is refused for what it is, not for the fields beside it.
    try expectDecodeFailure("{\"request\":null,\"handle\":\"T1\"}", request_refusal);

    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"request\":{\"handle\":\"T1\"},\"byte_cout\":null}");
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |failure| {
            alloc.free(failure);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    try std.testing.expectEqualStrings("T1", input.as(Input).handle);
}

const request_refusal = "read_tool_result field \"request\" must be an object";

fn expectDecodeFailure(args_json: []const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    switch (try decode(.{ .allocator = alloc }, args_json)) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expectEqualStrings(expected, failure);
        },
    }
}

test "read_tool_result decodes a request sent as JSON text" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc }, "{\"request\":\"{\\\"handle\\\":\\\"h.txt\\\",\\\"query\\\":\\\"needle\\\"}\"}");
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer input.deinit(alloc);
    const typed = input.as(Input);
    try std.testing.expectEqualStrings("h.txt", typed.handle);
    switch (typed.selector) {
        .query => |query| try std.testing.expectEqualStrings("needle", query),
        .range, .search => return error.TestUnexpectedDecodeFailure,
    }

    const search = try decode(.{ .allocator = alloc }, "{\"request\":\"{\\\"search\\\":[\\\"retry budget\\\"]}\"}");
    switch (search) {
        .input => |value| {
            defer value.deinit(alloc);
            try std.testing.expect(value.as(Input).selector == .search);
        },
        .failure => return error.TestUnexpectedDecodeFailure,
    }

    // Text that is not one object, an object encoded twice, and text nested
    // deeper than tool input may be are refused as before.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const twice = try std.json.Stringify.valueAlloc(arena, "{\"handle\":\"h.txt\"}", .{});
    const deep = text_utils.repeat("{\"a\":", 300) ++ "1" ++ text_utils.repeat("}", 300);
    for ([_][]const u8{ "[1]", "x", "null", "", twice, deep }) |text| {
        try expectDecodeFailure(try std.json.Stringify.valueAlloc(arena, .{ .request = text }, .{}), request_refusal);
    }
}

const max_fuzz_request_text_bytes: usize = 16 * 1024;

/// The most bytes of an input that `fuzzRequestText` reads. A saved input past it
/// reads as empty.
const read_tool_result_request_text_buffer_bytes = max_fuzz_request_text_bytes + 1;

fn fuzzRequestText(_: void, smith: *std.testing.Smith) !void {
    var buffer: [read_tool_result_request_text_buffer_bytes]u8 = undefined;
    const text = buffer[0..smith.slice(&buffer)];
    try expectBoundedOpenedRecord(text);
    // Text that is not UTF-8 fails the argument parse before request is read.
    if (!std.unicode.utf8ValidateSlice(text)) return;

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args_json = try std.json.Stringify.valueAlloc(arena, .{ .request = text }, .{});
    const args = (try std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{})).object;
    const request = try tool_args.unwrapRequest(arena, args);

    // decode refuses the request exactly when the row finds no object in it.
    switch (try decode(.{ .allocator = alloc }, args_json)) {
        .input => |input| {
            input.deinit(alloc);
            try std.testing.expect(request != null);
        },
        .failure => |failure| {
            defer alloc.free(failure);
            try std.testing.expectEqual(request == null, std.mem.eql(u8, failure, request_refusal));
        },
    }

    // The row reads the text in place, whatever its length, and gives it the
    // label of the object a full parse finds in it. Its two differences are
    // here. A parse refuses a text that repeats a field, at any depth, but the
    // row sees only a repeat of a field it reads. And a handle written with
    // escapes that decodes to more than the row has room for keeps the tool's
    // default label.
    const from_text = presentation(args);
    const object = request orelse {
        if (from_text != null) try expectRefusedOnlyForRepeatedField(arena, text);
        return;
    };
    const object_json = try std.json.Stringify.valueAlloc(arena, .{ .request = std.json.Value{ .object = object } }, .{});
    const object_args = (try std.json.parseFromSliceLeaky(std.json.Value, arena, object_json, .{})).object;
    const from_object = presentation(object_args);
    const label = from_text orelse {
        if (from_object != null) {
            try std.testing.expect(object.get("search") == null);
            const handle = object.get("handle") orelse return error.TestExpectedHandle;
            try std.testing.expect(handle == .string);
            try std.testing.expect(handle.string.len > read_result_presentation.max_escaped_handle_bytes);
            try std.testing.expect(std.mem.findScalar(u8, text, '\\') != null);
        }
        return;
    };
    const expected = from_object orelse return error.TestRowNamesWhatTheObjectDoesNot;
    try std.testing.expectEqual(expected.activity_kind, label.activity_kind);
    try std.testing.expectEqualStrings(expected.action_label, label.action_label);
    try std.testing.expectEqualStrings(expected.completed_action_label, label.completed_action_label);
    try std.testing.expectEqualStrings(expected.label_arg_default, label.label_arg_default);
}

/// The text a parse refuses and the row names anyway: a parse of it fails only
/// on a field that repeats.
fn expectRefusedOnlyForRepeatedField(arena: Allocator, text: []const u8) !void {
    try std.testing.expect(!json_depth.exceeds(text));
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .allocate = .alloc_always });
    if (parsed) |_| return error.TestParseAcceptedTheText else |err| {
        if (err != error.DuplicateField) return error.TestParseFailedForAnotherReason;
    }
}

test "read_tool_result requests sent as JSON text decode and label alike" {
    try std.testing.fuzz({}, fuzzRequestText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"handle\":\"fx-command-replay-0123.bin\",\"query\":\"error:\"}",
            "{\"handle\":\"result-x\",\"start_byte\":9}",
            "{\"handle\":\" t5 \"}",
            "{\"search\":[\"retry budget\"]}",
            "{\"handle\":\"h.txt\",\"search\":[\"x\"]}",
            "[1]",
            "\"{\\\"handle\\\":\\\"h.txt\\\"}\"",
            "{",
            // Text past what a parse in a small buffer once held, a repeated field the row reads and one it does not, and a handle with escapes past its room.
            "{\"handle\":\"result-x\",\"query\":\"" ++ text_utils.repeat("q", 5000) ++ "\"}",
            "{\"handle\":\"t5\",\"handle\":\"t6\"}",
            "{\"handle\":\"t5\",\"x\":1,\"x\":2}",
            "{\"h\\u0061ndle\":\"result-\\u0078\",\"query\":\"e\"}",
            "{\"handle\":\"" ++ text_utils.repeat("\\u0078", 1030) ++ "\"}",
            // Heads of saved records a call reopens (D105).
            "T51 grep_files: ws.ping src\nCall ID: c\n\nArguments:\n{\"pattern\":\"ws.ping\",\"path\":\"src\"}\n\nResult:\nx",
            "T9 toolbox: web_fetch\nCall ID: c\n\nArguments:\n{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://example.com\"}}\n\nResult:\n",
        }) ++ @import("fuzz_corpus").read_tool_result_request_text.*),
    });
}

test "every saved input of the read_tool_result_request_text fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").read_tool_result_request_text, read_tool_result_request_text_buffer_bytes);
}

/// The same bytes read as the head of a saved record a call reopens
/// (D105): a call it names is one the head holds, named by a target within
/// the limit a saved session keeps.
fn expectBoundedOpenedRecord(head: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const record = try read_result_presentation.openedRecord(arena_state.allocator(), head) orelse return;
    try std.testing.expect(compactor.recordedToolCall(head) != null);
    try std.testing.expect(types.OpenedRecord.validTarget(record.target));
}

test "read_tool_result treats exact empty legacy query as range" {
    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"handle\":\"h.txt\",\"start_byte\":2,\"byte_count\":9,\"query\":\"\"}",
    );
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer input.deinit(alloc);
    const typed = input.as(Input);
    switch (typed.selector) {
        .range => |range| {
            try std.testing.expectEqual(@as(usize, 2), range.start_byte);
            try std.testing.expectEqual(@as(usize, 9), range.byte_count);
        },
        .query => return error.TestUnexpectedDecodeFailure,
        .search => return error.TestUnexpectedDecodeFailure,
    }
}

test "read_tool_result admission restores only omitted stored-result suffixes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        arguments_json: []const u8,
        expected_handle: []const u8,
    }{
        .{
            .arguments_json = "{\"handle\":\"result-web_fetch-1705079ba6e278c4-553514ccf082aeb9\"}",
            .expected_handle = "result-web_fetch-1705079ba6e278c4-553514ccf082aeb9.txt",
        },
        .{
            .arguments_json = "{\"handle\":\"result-web_fetch-1705079ba6e278c4-553514ccf082aeb9.txt\"}",
            .expected_handle = "result-web_fetch-1705079ba6e278c4-553514ccf082aeb9.txt",
        },
        .{
            .arguments_json = "{\"handle\":\"fx-command-replay-canonical.bin\"}",
            .expected_handle = "fx-command-replay-canonical.bin",
        },
        .{
            .arguments_json = "{\"handle\":\"fx-command-replay-canonical\"}",
            .expected_handle = "fx-command-replay-canonical.bin",
        },
        .{
            .arguments_json = "{\"handle\":\" fx-command-replay-canonical \"}",
            .expected_handle = "fx-command-replay-canonical.bin",
        },
        .{
            .arguments_json = "{\"handle\":\"fx-command-replay-canonical.txt\"}",
            .expected_handle = "fx-command-replay-canonical.txt",
        },
        .{
            .arguments_json = "{\"handle\":\"fx-command-replay-../escape\"}",
            .expected_handle = "fx-command-replay-../escape",
        },
        .{
            .arguments_json = "{\"handle\":\"artifact-0123\"}",
            .expected_handle = "artifact-0123",
        },
        .{
            .arguments_json = "{\"handle\":\"unknown-dogfood-handle\"}",
            .expected_handle = "unknown-dogfood-handle",
        },
    };

    for (cases) |case| {
        const decoded = try decode(.{ .allocator = alloc }, case.arguments_json);
        const input = switch (decoded) {
            .input => |value| value,
            .failure => return error.TestUnexpectedDecodeFailure,
        };
        defer input.deinit(alloc);
        if (try validate(.{ .allocator = alloc }, input)) |failure| {
            defer alloc.free(failure);
            return error.TestUnexpectedDecodeFailure;
        }
        try std.testing.expectEqualStrings(case.expected_handle, input.as(Input).handle);
    }
}

test "read_tool_result admission treats an empty query as a range read" {
    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"handle\":\"result-read_file-1705079ba6e278c4-553514ccf082aeb9.txt\",\"start_byte\":2,\"byte_count\":9,\"query\":\"\"}",
    );
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer input.deinit(alloc);
    try std.testing.expect((try validate(.{ .allocator = alloc }, input)) == null);
    const typed = input.as(Input);
    switch (typed.selector) {
        .range => |range| {
            try std.testing.expectEqual(@as(usize, 2), range.start_byte);
            try std.testing.expectEqual(@as(usize, 9), range.byte_count);
        },
        .query => return error.TestUnexpectedQuery,
        .search => return error.TestUnexpectedQuery,
    }
}

test "unknown read_tool_result handle returns failure for legacy and managed stores" {
    const alloc = std.testing.allocator;
    const expected = "read_tool_result failed for handle unknown-dogfood-handle: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "legacy",
        std.Io.File.Permissions.fromMode(0o700),
    );
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "legacy");
    defer alloc.free(dir);

    const legacy_decoded = try decode(.{ .allocator = alloc }, "{\"handle\":\"unknown-dogfood-handle\",\"start_byte\":1,\"byte_count\":64}");
    const legacy_input = switch (legacy_decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer legacy_input.deinit(alloc);
    const legacy_result = try call(.{ .allocator = alloc, .tool_result_dir = dir }, legacy_input);
    defer legacy_result.deinit(alloc);
    switch (legacy_result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| try std.testing.expectEqualStrings(expected, body),
        .success => return error.TestExpectedFailure,
    }

    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .read_only,
        .{},
    );
    defer capability.deinit();

    const managed_decoded = try decode(.{ .allocator = alloc }, "{\"handle\":\"unknown-dogfood-handle\",\"start_byte\":1,\"byte_count\":64}");
    const managed_input = switch (managed_decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer managed_input.deinit(alloc);
    const managed_result = try call(.{ .allocator = alloc, .session_child_capability = &capability }, managed_input);
    defer managed_result.deinit(alloc);
    switch (managed_result) {
        .rich => return error.TestUnexpectedRichResult,
        .failure => |body| try std.testing.expectEqualStrings(expected, body),
        .success => return error.TestExpectedFailure,
    }
}

test "read_tool_result pages and searches saved command replay handles" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try command_replay_store.Capture.create(arena, 64 * 1024, &capability);
    try capture.appendAcceptedRequired(arena, .stdout, "TOKEN=secret-value\nneedle tail\n");
    const descriptor = (try capture.retainRequired(arena)) orelse
        return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    var page_input = Input{
        .handle = try alloc.dupe(u8, descriptor.handle),
        .selector = .{ .range = .{
            .start_byte = 1,
            .byte_count = 4096,
        } },
    };
    defer page_input.deinit(alloc);
    const page = try readOutput(.{
        .allocator = alloc,
        .session_child_capability = &capability,
    }, &page_input);
    defer alloc.free(page);
    try std.testing.expect(std.mem.find(u8, page, "[stdout]") != null);
    try std.testing.expect(std.mem.find(u8, page, "TOKEN=secret-value") != null);
    try std.testing.expect(std.mem.find(u8, page, "[redacted]") == null);
    try std.testing.expect(std.mem.find(u8, page, "needle tail") != null);

    var query_input = Input{
        .handle = try alloc.dupe(u8, descriptor.handle),
        .selector = .{ .query = try alloc.dupe(u8, "needle") },
    };
    defer query_input.deinit(alloc);
    const query = try readOutput(.{
        .allocator = alloc,
        .session_child_capability = &capability,
    }, &query_input);
    defer alloc.free(query);
    try std.testing.expect(std.mem.find(u8, query, "needle tail") != null);
}

test "read_tool_result reads v2 blob and ephemeral command replays without .bin suffix" {
    const alloc = std.testing.allocator;
    var capture_arena = std.heap.ArenaAllocator.init(alloc);
    defer capture_arena.deinit();
    const capture_alloc = capture_arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const blob_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(blob_dir);

    var memory = session_child_store.MemoryBlobsForTesting.initWithFiles(alloc, blob_dir);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(alloc, memory.blobs(), "", .writable);
    defer capability.deinit();
    const capture = try command_replay_store.Capture.create(capture_alloc, 64 * 1024, &capability);
    try capture.appendAcceptedRequired(capture_alloc, .stdout, "needle without suffix\n");
    const descriptor = (try capture.retainRequired(capture_alloc)) orelse return error.TestExpectedReplay;
    defer capture.releaseRetained(capture_alloc);
    const stem = descriptor.handle[0 .. descriptor.handle.len - ".bin".len];
    const args_json = try alloc.print("{{\"handle\":\"{s}\",\"query\":\"needle\"}}", .{stem});
    defer alloc.free(args_json);
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .session_child_capability = &capability };
    const opened = try runForTest(ctx, args_json);
    defer alloc.free(opened.text);
    try std.testing.expect(std.mem.find(u8, opened.text, descriptor.handle) != null);
    try std.testing.expect(std.mem.find(u8, opened.text, "needle without suffix") != null);

    var ephemeral = command_replay_store.EphemeralStore.initForTesting(alloc, blob_dir);
    defer ephemeral.deinit();
    const eph_capture = try command_replay_store.Capture.createEphemeral(capture_alloc, 64 * 1024, &ephemeral);
    try eph_capture.appendAcceptedRequired(capture_alloc, .stdout, "ephemeral needle\n");
    const eph_desc = (try eph_capture.retainRequired(capture_alloc)) orelse return error.TestExpectedReplay;
    defer eph_capture.releaseRetained(capture_alloc);
    const eph_args = try alloc.print("{{\"handle\":\"{s}\",\"query\":\"ephemeral\"}}", .{eph_desc.handle[0 .. eph_desc.handle.len - ".bin".len]});
    defer alloc.free(eph_args);
    const eph_opened = try runForTest(.{ .allocator = alloc, .ephemeral_command_replay = &ephemeral }, eph_args);
    defer alloc.free(eph_opened.text);
    try std.testing.expect(std.mem.find(u8, eph_opened.text, "ephemeral needle") != null);

    for ([_]struct { args: []const u8, expected: []const u8 }{
        .{ .args = "{\"handle\":\"fx-command-replay-/etc/passwd\"}", .expected = "InvalidHandle" },
        .{ .args = "{\"handle\":\"fx-command-replay-../etc/passwd\"}", .expected = "InvalidHandle" },
        .{ .args = "{\"handle\":\"fx-command-replay-" ++ text_utils.repeat("0", 64) ++ "\"}", .expected = "ResultHandleNotFound" },
    }) |bad| {
        const input = (try decode(ctx, bad.args)).input;
        defer input.deinit(alloc);
        try std.testing.expect((try validate(ctx, input)) == null);
        const res = try call(ctx, input);
        defer res.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, res.failure, bad.expected) != null);
    }
}

test "large web_search result is previewed and available through read_tool_result" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../../core/shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);
    try output.appendSlice(alloc, "search preview\nneedle from full search result\n");
    try output.appendNTimes(alloc, 'x', 64 * 1024 + 64);

    const prepared = try result_store.prepare(alloc, dir, "call_search", "web_search", output.items.len, output.items, 1024);
    defer alloc.free(@constCast(prepared.model_output));
    defer alloc.free(@constCast(prepared.memory.output_handle.?));
    defer alloc.free(@constCast(prepared.memory.preview.?));
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "<tool_result_preview") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "Use read_tool_result") != null);

    const args_json = try alloc.print("{{\"handle\":\"{s}\",\"query\":\"needle\"}}", .{prepared.memory.output_handle.?});
    defer alloc.free(args_json);
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer input.deinit(alloc);
    if (try validate(.{ .allocator = alloc }, input)) |failure| {
        defer alloc.free(failure);
        return error.TestUnexpectedDecodeFailure;
    }
    const result = try call(.{ .allocator = alloc, .tool_result_dir = dir }, input);
    defer result.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, result.success, "needle from full search result") != null);
}

test "persisted provider search results remain readable" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try @import("../../core/shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    const handle = try result_store.storeLargeResult(alloc, dir, "legacy_provider_call", "perplexity_search", "historical provider search result");
    defer alloc.free(handle);

    const args_json = try alloc.print("{{\"handle\":\"{s}\"}}", .{handle});
    defer alloc.free(args_json);
    const decoded = try decode(.{ .allocator = alloc }, args_json);
    const input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer input.deinit(alloc);

    const result = try call(.{ .allocator = alloc, .tool_result_dir = dir }, input);
    defer result.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, result.success, "historical provider search result") != null);
}

test "read_tool_result opens and searches turns and tool calls saved by compaction" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    const saved = [_]struct { []const u8, []const u8 }{
        .{ "T12", "T12 shell: zig build test\nCall ID: c12\n\nResult:\nall tests passed\n" },
        .{ "M3", "M3 turn: run the tests\nUser 3:\nrun the tests\n\nAssistant, final reply:\nThey pass.\n" },
    };
    for (saved) |record| {
        const id, const content = record;
        var name: compactor.RecordFileBuffer = undefined;
        var entry = try capability.atomicReplace(alloc, .tool_results, compactor.recordFile(&name, id).?, content);
        entry.deinit(alloc);
    }
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .session_child_capability = &capability };
    const requests = [_]struct { []const u8, []const u8 }{
        .{ "{\"request\":{\"handle\":\"T12\"}}", "T12" },
        .{ "{\"request\":{\"handle\":\"t12\",\"query\":\"passed\"}}", "all tests passed" },
        .{ "{\"request\":{\"handle\":\"M3\"}}", "They pass." },
        .{ "{\"request\":{\"search\":[\"zig build\",\"missing phrase\"]}}", "[1] T12 shell" },
        .{ "{\"request\":{\"search\":\"run the tests\"}}", "[1] M3 turn" },
    };
    for (requests) |request| {
        const args, const expected = request;
        const decoded = try decode(ctx, args);
        const input = switch (decoded) {
            .input => |value| value,
            .failure => |text| {
                alloc.free(text);
                return error.TestUnexpectedDecodeFailure;
            },
        };
        defer input.deinit(alloc);
        if (try validate(ctx, input)) |text| {
            alloc.free(text);
            return error.TestUnexpectedValidationFailure;
        }
        const result = try call(ctx, input);
        defer result.deinit(alloc);
        switch (result) {
            .success => |text| try std.testing.expect(std.mem.find(u8, text, expected) != null),
            else => return error.TestUnexpectedResult,
        }
    }
    for ([_][]const u8{
        "{\"request\":{\"search\":[]}}",
        "{\"request\":{\"search\":[\" \"]}}",
    }) |args| switch (try decode(ctx, args)) {
        .failure => |text| alloc.free(text),
        .input => |value| {
            value.deinit(alloc);
            return error.TestExpectedDecodeFailure;
        },
    };
}

test "read_tool_result search takes six phrases and finds each, and past six searches the first six and names the rest" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    // One record per phrase, so each phrase is found in its own record.
    const saved = [_]struct { []const u8, []const u8 }{
        .{ "M1", "M1 turn: deploy code\nUser 1:\nthe deploy code is ZEBRA-4471\n" },
        .{ "M2", "M2 turn: customer\nUser 2:\nthe customer is Acme Fjord\n" },
        .{ "T3", "T3 read_file: notes/plan.md\nCall ID: c3\n\nResult:\nplan token TULIP-903\n" },
        .{ "M4", "M4 turn: release manager\nUser 4:\nthe release manager is Ilse Varga\n" },
        .{ "T5", "T5 read_file: data/part-01.txt\nCall ID: c5\n\nResult:\nfirst checksum 1A2B3\n" },
        .{ "M6", "M6 turn: pending task\nUser 6:\nremind me to rotate the staging key\n" },
    };
    for (saved) |record| {
        const id, const content = record;
        var name: compactor.RecordFileBuffer = undefined;
        var entry = try capability.atomicReplace(alloc, .tool_results, compactor.recordFile(&name, id).?, content);
        entry.deinit(alloc);
    }
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .session_child_capability = &capability };

    const six = "{\"search\":[\"deploy code\",\"Acme Fjord\",\"plan token\",\"release manager\",\"first checksum\",\"staging key\"]}";
    switch (try decode(ctx, six)) {
        .input => |value| value.deinit(alloc),
        .failure => |text| {
            defer alloc.free(text);
            std.debug.print("six phrases refused: {s}\n", .{text});
            return error.TestUnexpectedDecodeFailure;
        },
    }
    const found = try runForTest(ctx, six);
    defer alloc.free(found.text);
    for ([_][]const u8{
        "Every word of \"deploy code\" is in 1 turn (M1).",
        "Every word of \"Acme Fjord\" is in 1 turn (M2).",
        "Every word of \"plan token\" is in 1 tool call (T3).",
        "Every word of \"release manager\" is in 1 turn (M4).",
        "Every word of \"first checksum\" is in 1 tool call (T5).",
        "Every word of \"staging key\" is in 1 turn (M6).",
    }) |line| {
        if (std.mem.find(u8, found.text, line) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ line, found.text });
            return error.TestExpectedEqual;
        }
    }

    // Past the limit nothing is refused: the first six are searched and the
    // result names the rest, so the model can search them in another call.
    const ten = "{\"search\":[\"deploy code\",\"Acme Fjord\",\"plan token\",\"release manager\",\"first checksum\",\"staging key\",\"codename\",\"database password\",\"image code\",\"vendor folder\"]}";
    switch (try decode(ctx, ten)) {
        .input => |value| value.deinit(alloc),
        .failure => |text| {
            defer alloc.free(text);
            std.debug.print("ten phrases refused: {s}\n", .{text});
            return error.TestUnexpectedDecodeFailure;
        },
    }
    const partial = try runForTest(ctx, ten);
    defer alloc.free(partial.text);
    const note = "Searched the first 6 of 10 phrases. Not searched: \"codename\", \"database password\", \"image code\", \"vendor folder\". Search them in another read_tool_result call.\n";
    if (!std.mem.startsWith(u8, partial.text, note)) {
        std.debug.print("expected the result to start with:\n{s}got:\n{s}\n", .{ note, partial.text });
        return error.TestExpectedEqual;
    }
    // The six it searched are found as before; the four it did not are not
    // reported as missing.
    try std.testing.expect(std.mem.find(u8, partial.text, "Every word of \"staging key\" is in 1 turn (M6).") != null);
    try std.testing.expect(std.mem.find(u8, partial.text, "Every word of \"codename\"") == null);
}

/// Runs one `read_tool_result` call through decode, validate, and call, and
/// returns its text with the memory it reported. Free both.
fn runForTest(ctx: tool_dispatch.DispatchContext, args: []const u8) !struct { text: []u8, memory: ?types.ToolResultMemory } {
    const alloc = ctx.allocator;
    var memory: ?types.ToolResultMemory = null;
    var with_sink = ctx;
    with_sink.tool_result_memory_sink = &memory;
    const input = switch (try decode(with_sink, args)) {
        .input => |value| value,
        .failure => |text| {
            alloc.free(text);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    if (try validate(with_sink, input)) |text| {
        alloc.free(text);
        return error.TestUnexpectedValidationFailure;
    }
    return switch (try call(with_sink, input)) {
        .success => |text| .{ .text = text, .memory = memory },
        else => |result| {
            result.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    };
}

test "a reopened tool call record reports what the saved call did, and the model reads the same text (D105)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    const saved = [_]struct { []const u8, []const u8 }{
        .{ "T2270", "T2270 read_file: src/client.rs\nCall ID: c1\n\nArguments:\n{\"path\":\"src/client.rs\"}\n\nResult:\nfn keepalive() { ws.ping(); }\n" },
        .{ "T2271", "T2271 grep_files: ws.ping src\nCall ID: c2\n\nArguments:\n{\"pattern\":\"ws.ping\",\"path\":\"src\"}\n\nResult:\nsrc/client.rs:1: ws.ping\n" },
        .{ "T9", "T9 subagent: message scout\nCall ID: c3\n\nArguments:\n{\"action\":\"message\",\"agent\":\"scout\"}\n\nResult:\nsent\n" },
        .{ "M3", "M3 turn: run the tests\nUser 3:\nrun the tests\n\nAssistant, final reply:\nThey pass.\n" },
    };
    for (saved) |record| {
        const id, const content = record;
        var name: compactor.RecordFileBuffer = undefined;
        var entry = try capability.atomicReplace(alloc, .tool_results, compactor.recordFile(&name, id).?, content);
        entry.deinit(alloc);
    }
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .session_child_capability = &capability };
    const Case = struct { args: []const u8, kind: ?types.OpenedRecord.Kind = null, target: []const u8 = "" };
    const cases = [_]Case{
        .{ .args = "{\"handle\":\"T2270\"}", .kind = .read, .target = "src/client.rs" },
        .{ .args = "{\"handle\":\"t2271\",\"query\":\"ws.ping\"}", .kind = .search, .target = "ws.ping" },
        // A later page does not hold the record's first line.
        .{ .args = "{\"request\":{\"handle\":\"T2270\",\"start_byte\":40}}", .kind = .read, .target = "src/client.rs" },
        .{ .args = "{\"handle\":\"T9\"}" },
        .{ .args = "{\"handle\":\"M3\"}" },
    };
    for (cases) |case| {
        const reported = try runForTest(ctx, case.args);
        defer alloc.free(reported.text);
        defer if (reported.memory) |memory| types.freeToolResultMemory(alloc, memory);
        if (case.kind) |kind| {
            const memory = reported.memory orelse return error.TestExpectedResultMemory;
            const opened = memory.opened_record orelse return error.TestExpectedOpenedRecord;
            try std.testing.expectEqual(kind, opened.kind);
            try std.testing.expectEqualStrings(case.target, opened.target);
        } else {
            try std.testing.expect(reported.memory == null);
        }
        // Without a sink the call reports nothing and the text is the same.
        const decoded = try decode(ctx, case.args);
        const input = decoded.input;
        defer input.deinit(alloc);
        try std.testing.expect(try validate(ctx, input) == null);
        const plain = try call(ctx, input);
        defer plain.deinit(alloc);
        try std.testing.expectEqualStrings(plain.success, reported.text);
    }
}

test "a reopened record's head is read and parsed in the scratch allocator and leaves only its target in the turn" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    // A 6 KiB note keeps the call's arguments inside the head the report reads.
    const note = text_utils.repeat("a line\\n", 768);
    var name: compactor.RecordFileBuffer = undefined;
    const file = compactor.recordFile(&name, "T7").?;
    var entry = try capability.atomicReplace(alloc, .tool_results, file, "T7 read_file: notes.txt\nCall ID: c7\n\nArguments:\n{\"path\":\"notes.txt\",\"note\":\"" ++ note ++ "\"}\n\nResult:\nnotes\n");
    entry.deinit(alloc);

    var memory: ?types.ToolResultMemory = null;
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    try reportOpenedRecord(.{
        .allocator = turn.allocator(),
        .scratch_allocator = std.testing.allocator,
        .tool_result_memory_sink = &memory,
    }, &capability, file);
    const opened = (memory orelse return error.TestExpectedResultMemory).opened_record orelse return error.TestExpectedOpenedRecord;
    try std.testing.expectEqual(types.OpenedRecord.Kind.read, opened.kind);
    try std.testing.expectEqualStrings("notes.txt", opened.target);
    // The turn keeps the target. The head and its parse, each with the note,
    // went back when the report returned.
    try std.testing.expect(turn.requested_bytes < 1024);
}

test "read_tool_result formatReadFailure encodes control bytes and quotes and leaves plain handles unchanged" {
    const alloc = std.testing.allocator;
    const raw_handle = "bad\x1b[31m\x07\n\"handle";
    const encoded_handle = "bad&#x1b;[31m&#x07;&#x0a;&quot;handle";

    const not_found = try formatReadFailure(alloc, raw_handle, error.ResultHandleNotFound);
    defer alloc.free(not_found);
    try std.testing.expect(std.mem.startsWith(u8, not_found, "read_tool_result failed for handle "));
    try std.testing.expect(std.mem.findScalar(u8, not_found, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, not_found, 0x07) == null);
    try std.testing.expect(std.mem.findScalar(u8, not_found, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, not_found, '"') == null);
    try std.testing.expect(std.mem.find(u8, not_found, encoded_handle) != null);

    const other_err = try formatReadFailure(alloc, raw_handle, error.InvalidHandle);
    defer alloc.free(other_err);
    try std.testing.expectEqualStrings("read_tool_result failed for handle " ++ encoded_handle ++ ": InvalidHandle", other_err);

    const plain_not_found = try formatReadFailure(alloc, "unknown-dogfood-handle", error.ResultHandleNotFound);
    defer alloc.free(plain_not_found);
    try std.testing.expectEqualStrings(
        "read_tool_result failed for handle unknown-dogfood-handle: ResultHandleNotFound. No exact match exists in the active tool-result store; handles are session-scoped and must be copied exactly from the tool result preview.",
        plain_not_found,
    );

    const plain_other = try formatReadFailure(alloc, "plain-handle-1", error.InvalidHandle);
    defer alloc.free(plain_other);
    try std.testing.expectEqualStrings("read_tool_result failed for handle plain-handle-1: InvalidHandle", plain_other);
}

test "w11 read_tool_result honors max_tool_result_bytes below 65536 on range and query" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var replay_store = command_replay_store.EphemeralStore.initForTesting(alloc, dir);
    defer replay_store.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = text_utils.repeat("match-line-payload-0123456789\n", 400);
    const rs_handle = try result_store.storeLargeResult(alloc, dir, "call-cap", "read_file", body);
    defer alloc.free(rs_handle);

    const capture = try command_replay_store.Capture.createEphemeral(arena, 0, &replay_store);
    try capture.appendAcceptedRequired(arena, .stdout, body);
    const sh_desc = (try capture.retainRequired(arena)) orelse return error.TestExpectedReplay;
    defer capture.releaseRetained(arena);

    const small_cap: usize = 2048;
    const rs_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .tool_result_dir = dir,
        .max_tool_result_bytes = small_cap,
    };
    const sh_ctx: tool_dispatch.DispatchContext = .{
        .allocator = alloc,
        .ephemeral_command_replay = &replay_store,
        .max_tool_result_bytes = small_cap,
    };

    var rs_range: Input = .{ .handle = try alloc.dupe(u8, rs_handle), .selector = .{ .range = .{ .start_byte = 1, .byte_count = 8192 } } };
    defer rs_range.deinit(alloc);
    const rs_page = try readOutput(rs_ctx, &rs_range);
    defer alloc.free(rs_page);
    try std.testing.expect(rs_page.len <= small_cap);
    try std.testing.expect(std.mem.endsWith(u8, rs_page, "\n</tool_result>"));

    var rs_q: Input = .{ .handle = try alloc.dupe(u8, rs_handle), .selector = .{ .query = try alloc.dupe(u8, "match-line") } };
    defer rs_q.deinit(alloc);
    const rs_q_out = try readOutput(rs_ctx, &rs_q);
    defer alloc.free(rs_q_out);
    try std.testing.expect(rs_q_out.len <= small_cap);
    try std.testing.expect(std.mem.endsWith(u8, rs_q_out, "</tool_result_query>"));

    var sh_range: Input = .{ .handle = try alloc.dupe(u8, sh_desc.handle), .selector = .{ .range = .{ .start_byte = 1, .byte_count = 8192 } } };
    defer sh_range.deinit(alloc);
    const sh_page = try readOutput(sh_ctx, &sh_range);
    defer alloc.free(sh_page);
    try std.testing.expect(sh_page.len <= small_cap);
    try std.testing.expect(std.mem.endsWith(u8, sh_page, "</command_output>"));

    var sh_q: Input = .{ .handle = try alloc.dupe(u8, sh_desc.handle), .selector = .{ .query = try alloc.dupe(u8, "match-line") } };
    defer sh_q.deinit(alloc);
    const sh_q_out = try readOutput(sh_ctx, &sh_q);
    defer alloc.free(sh_q_out);
    try std.testing.expect(sh_q_out.len <= small_cap);
    try std.testing.expect(std.mem.endsWith(u8, sh_q_out, "</command_output_query>"));
}
