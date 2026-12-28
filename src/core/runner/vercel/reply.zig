//! Parsing of the Vercel answers the built-in runner reads (spec RULES A4): the one
//! place that turns outside JSON into a value, checks its shape, and bounds its
//! text. The files of this folder import it; code outside this folder does not.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const secret = @import("../../auth/secret.zig");
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;

pub const ParseError = Allocator.Error || error{BadReply};

/// A reply parser: it decodes and checks `bytes` on `scratch`, and its result may point into
/// `scratch`. It never sees the caller's arena, so a field it decoded before a later field
/// failed its check cannot reach memory that is given back unwiped.
pub fn Parse(comptime T: type) type {
    return fn (scratch: Allocator, bytes: []const u8) ParseError!T;
}

/// Runs `parse` with a scratch arena that is wiped before it gives its blocks back, then copies
/// its result onto `arena`. A decoded reply can hold the sent token that its bytes only quote
/// escaped, such as in a field fx skips or one that fails its check, and the caller's arena gives
/// its blocks back as they are (RULES S3). Only a result that passed every check is copied, so a
/// refused reply leaves nothing on `arena`. The result holds nothing of the scratch arena.
pub fn parseWiped(comptime T: type, arena: Allocator, bytes: []const u8, comptime parse: Parse(T)) ParseError!T {
    var wiping: secret.Wiping = .init(arena);
    var scratch: std.heap.ArenaAllocator = .init(wiping.allocator());
    defer scratch.deinit();
    return copyOut(T, arena, try parse(scratch.allocator(), bytes));
}

/// A copy of `value` on `arena`, with every slice in it copied too. A `Problem` names its field by
/// fixed text in our code, so it stays as it is and outlives `arena`.
fn copyOut(comptime T: type, arena: Allocator, value: T) Allocator.Error!T {
    if (T == Problem) return value;
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum", .void => return value,
        .optional => |info| return if (value) |inner| try copyOut(info.child, arena, inner) else null,
        .pointer => |info| {
            if (info.size != .slice or info.sentinel_ptr != null) @compileError("a parsed reply holds slices only, not " ++ @typeName(T));
            if (info.child == u8) return arena.dupe(u8, value);
            const copy = try arena.alloc(info.child, value.len);
            for (copy, value) |*to, from| to.* = try copyOut(info.child, arena, from);
            return copy;
        },
        .@"struct" => |info| {
            var copy: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(copy, name) = try copyOut(Field, arena, @field(value, name));
            }
            return copy;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try copyOut(@TypeOf(payload), arena, payload)),
        },
        else => @compileError("a parsed reply holds no " ++ @typeName(T)),
    }
}

/// The JSON value of `bytes`, on `arena`. A Vercel reply is parsed on the scratch arena of
/// `parseWiped`, so that its decoded text is wiped.
pub fn parseRoot(arena: Allocator, bytes: []const u8) ParseError!std.json.Value {
    if (bytes.len > transport.max_response_bytes) return error.BadReply;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadReply,
    };
}

pub fn objectOf(value: std.json.Value) ParseError!std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => error.BadReply,
    };
}

/// A required string: present, a JSON string, non-empty, and at most `max` bytes.
/// The result is copied out of the reply, so it outlives the reply's bytes.
pub fn requiredText(arena: Allocator, value: ?std.json.Value, max: usize) ParseError![]const u8 {
    var ignored: Problem = .{};
    return textField(arena, value, "", max, &ignored);
}

/// The first field that made a reply unreadable, and what was wrong with it (N1). `field` is a path
/// in the reply, such as `session.startedAt`: fixed text in our code, never a value from the reply
/// (RULES S3). A parser records its problem here before it returns BadReply.
pub const Problem = struct {
    field: []const u8 = "",
    reason: Reason = .shape,

    pub const Reason = enum { not_json, not_object, missing, not_integer, not_text, empty, too_long, out_of_range, dot_segment, shape };

    /// Records the failure, and returns the error a parser returns.
    pub fn fail(self: *Problem, field: []const u8, reason: Reason) ParseError {
        self.* = .{ .field = field, .reason = reason };
        return error.BadReply;
    }

    /// The reason text, such as `session.startedAt is missing`. The caller adds the step.
    pub fn describe(self: Problem, alloc: Allocator) Allocator.Error![]u8 {
        return switch (self.reason) {
            .not_json => alloc.dupe(u8, "the body is not JSON"),
            .not_object => fmt_rt.allocPrint(alloc, "{s} is not an object", .{self.field}),
            .missing => fmt_rt.allocPrint(alloc, "{s} is missing", .{self.field}),
            .not_integer => fmt_rt.allocPrint(alloc, "{s} is not an integer", .{self.field}),
            .not_text => fmt_rt.allocPrint(alloc, "{s} is not a string", .{self.field}),
            .empty => fmt_rt.allocPrint(alloc, "{s} is empty", .{self.field}),
            .too_long => fmt_rt.allocPrint(alloc, "{s} is too long", .{self.field}),
            .out_of_range => fmt_rt.allocPrint(alloc, "{s} is out of range", .{self.field}),
            .dot_segment => fmt_rt.allocPrint(alloc, "{s} is . or ..", .{self.field}),
            .shape => alloc.dupe(u8, "the body does not have the expected shape"),
        };
    }
};

/// The root of a reply, which must be a JSON object. A body that is not one records why.
pub fn rootOf(arena: Allocator, bytes: []const u8, problem: *Problem) ParseError!std.json.ObjectMap {
    const root = parseRoot(arena, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadReply => problem.fail("the body", .not_json),
    };
    return switch (root) {
        .object => |object| object,
        else => problem.fail("the body", .not_object),
    };
}

/// A required object field, which must be a JSON object.
pub fn objectField(value: ?std.json.Value, field: []const u8, problem: *Problem) ParseError!std.json.ObjectMap {
    const found = value orelse return problem.fail(field, .missing);
    return switch (found) {
        .object => |object| object,
        else => problem.fail(field, .not_object),
    };
}

/// A required integer field.
pub fn integerField(value: ?std.json.Value, field: []const u8, problem: *Problem) ParseError!i64 {
    const found = value orelse return problem.fail(field, .missing);
    return switch (found) {
        .integer => |integer| integer,
        else => problem.fail(field, .not_integer),
    };
}

/// A required string field: present, a JSON string, non-empty, and at most `max` bytes. The result
/// is copied out of the reply, so it outlives the reply's bytes.
pub fn textField(arena: Allocator, value: ?std.json.Value, field: []const u8, max: usize, problem: *Problem) ParseError![]const u8 {
    const found = value orelse return problem.fail(field, .missing);
    const text = switch (found) {
        .string => |string| string,
        else => return problem.fail(field, .not_text),
    };
    if (text.len == 0) return problem.fail(field, .empty);
    if (text.len > max) return problem.fail(field, .too_long);
    return arena.dupe(u8, text);
}
