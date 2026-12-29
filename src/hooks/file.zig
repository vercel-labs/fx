//! Parses one hook file from its bytes, converts the old format, and names
//! the problems a hook file can have. Nothing here reads a file.
const std = @import("std");
const limits = @import("limits.zig");
const match = @import("match.zig");
const types = @import("types.zig");
const words = @import("words.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const max_json_depth: usize = 256;
/// One problem in a hook file. It stops an event or one hook from running, unless `hook_runs`.
pub const Problem = struct {
    place: Place,
    wrong: Wrong,
    /// Whether the hook still runs, for its other tools.
    hook_runs: bool = false,
    pub const Place = union(enum) {
        event: []const u8,
        hook: struct { event: []const u8, index: usize, id: ?[]const u8 },
    };
    pub const Wrong = union(enum) {
        unknown_event,
        unknown_key: []const u8,
        no_id,
        no_command,
        bad_id: []const u8,
        nul_byte: []const u8,
        bad_timeout: []const u8,
        invalid_value: []const u8,
        duplicate_id: []const u8,
        event_not_list,
        tool_name: struct { tool: []const u8, right: []const u8 },
        bad_tool_pattern: []const u8,
        old_matcher_not_supported: []const u8,
    };
};

/// A file that parsed. `hooks` and `problems` follow file order.
pub const Loaded = struct {
    hooks: []const types.Hook,
    problems: []const Problem,
};

/// The old format converted, with each removed event and skipped hook.
pub const OldFormat = struct {
    new_text: []const u8,
    removed_events: []const []const u8,
    skipped: []const Problem = &.{},
};

/// Why a whole hook file cannot be used. The host gives the last three.
pub const Refusal = union(enum) {
    invalid_json: struct { line: usize },
    duplicate_key: struct { line: usize, key: []const u8 },
    too_many_hooks: usize,
    not_an_object,
    no_hooks,
    hooks_not_object,
    unknown_key: []const u8,
    is_folder,
    too_large,
    no_permission,
};

pub const ParsedFile = union(enum) {
    hooks: Loaded,
    old_format: OldFormat,
    refused: Refusal,
};

/// Reads one hook file's bytes. Every slice in the result is in `arena`;
/// `bytes` is borrowed only during the call.
pub fn parseFile(arena: Allocator, bytes: []const u8) Allocator.Error!ParsedFile {
    if (bytes.len > limits.max_file_bytes) return .{ .refused = .too_large };
    if (try scanJson(arena, bytes)) |refusal| return .{ .refused = refusal };
    const root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = invalidLine(1) },
    };
    if (root != .object) return .{ .refused = .not_an_object };
    const root_obj = root.object;
    if (root_obj.count() == 0) return .{ .hooks = .{ .hooks = &.{}, .problems = &.{} } };
    const hooks_value = root_obj.get("hooks") orelse return .{ .refused = .no_hooks };
    if (hooks_value != .object) return .{ .refused = .hooks_not_object };
    const hooks_obj = hooks_value.object;
    for (root_obj.keys()) |key| if (!std.mem.eql(u8, key, "hooks") and !std.mem.eql(u8, key, "$schema")) return .{ .refused = .{ .unknown_key = key } };
    if (isOldFormat(hooks_obj)) {
        const total = countOldHandlers(hooks_obj);
        if (total > limits.max_hooks_per_file) return .{ .refused = .{ .too_many_hooks = total } };
        return .{ .old_format = try convertOld(arena, hooks_obj) };
    }
    const total = countNewHooks(hooks_obj);
    if (total > limits.max_hooks_per_file) return .{ .refused = .{ .too_many_hooks = total } };
    return .{ .hooks = try parseNew(arena, hooks_obj) };
}

const AtomKind = enum { object_begin, object_end, array_begin, array_end, string, number, literal, end };
const Atom = struct { kind: AtomKind, text: []const u8 = "", line: usize };
const ScanFrame = struct { keys: std.StringHashMap(void), is_object: bool, expecting_key: bool };
fn invalidLine(line: usize) Refusal {
    return .{ .invalid_json = .{ .line = line } };
}

fn objectField(value: Value, key: []const u8) ?Value {
    return if (value == .object) value.object.get(key) else null;
}

fn arrayItems(value: Value) ?[]Value {
    return switch (value) {
        .array => |list| list.items,
        else => null,
    };
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |c| if (std.mem.findScalar(u8, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-", c) == null) return false;
    return true;
}

fn hasNul(text: []const u8) bool {
    return std.mem.findScalar(u8, text, 0) != null;
}

fn hookFailure(place: Problem.Place, wrong: Problem.Wrong) HookResult {
    return .{ .problem = .{ .place = place, .wrong = wrong } };
}

fn scanFailure(err: anyerror, diagnostics: *const std.json.Diagnostics, failed: *?Refusal) Allocator.Error!?Atom {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    failed.* = invalidLine(@intCast(diagnostics.getLine()));
    return null;
}

fn scanAtom(scanner: *std.json.Scanner, arena: Allocator, diagnostics: *std.json.Diagnostics, failed: *?Refusal) Allocator.Error!?Atom {
    const token = scanner.nextAllocMax(arena, .alloc_always, scanner.input.len) catch |err| return scanFailure(err, diagnostics, failed);
    const line: usize = @intCast(diagnostics.getLine());
    return switch (token) {
        .allocated_string => |text| .{ .kind = .string, .text = text, .line = line },
        .allocated_number => |text| .{ .kind = .number, .text = text, .line = line },
        .object_begin => .{ .kind = .object_begin, .line = line },
        .object_end => .{ .kind = .object_end, .line = line },
        .array_begin => .{ .kind = .array_begin, .line = line },
        .array_end => .{ .kind = .array_end, .line = line },
        .true, .false, .null => .{ .kind = .literal, .line = line },
        .end_of_document => .{ .kind = .end, .line = line },
        else => unreachable,
    };
}

fn scanJson(arena: Allocator, bytes: []const u8) Allocator.Error!?Refusal {
    var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scanner.deinit();
    var diagnostics: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diagnostics);
    var failed: ?Refusal = null;
    var frames: std.ArrayList(ScanFrame) = .empty;
    var has_root = false;
    while (true) {
        const atom = (try scanAtom(&scanner, arena, &diagnostics, &failed)) orelse return failed.?;
        if (atom.kind == .end) {
            if (!has_root or frames.items.len > 0) return invalidLine(atom.line);
            return null;
        }
        if (frames.items.len > 0) {
            const top = &frames.items[frames.items.len - 1];
            if (top.is_object and top.expecting_key) {
                switch (atom.kind) {
                    .object_end => {
                        _ = frames.pop();
                        closeValue(frames.items, &has_root);
                        continue;
                    },
                    .string => {
                        if (top.keys.contains(atom.text)) {
                            return .{ .duplicate_key = .{ .line = atom.line, .key = atom.text } };
                        }
                        try top.keys.put(atom.text, {});
                        top.expecting_key = false;
                        continue;
                    },
                    else => return invalidLine(atom.line),
                }
            }
            if (atom.kind == .array_end) {
                if (top.is_object) return invalidLine(atom.line);
                _ = frames.pop();
                closeValue(frames.items, &has_root);
                continue;
            }
        } else if (has_root) {
            return invalidLine(atom.line);
        }
        switch (atom.kind) {
            .object_begin, .array_begin => {
                if (frames.items.len >= max_json_depth) return invalidLine(atom.line);
                const is_object = atom.kind == .object_begin;
                try frames.append(arena, .{
                    .keys = std.StringHashMap(void).init(arena),
                    .is_object = is_object,
                    .expecting_key = is_object,
                });
            },
            .string, .number, .literal => {
                if (frames.items.len > 0) {
                    const top = &frames.items[frames.items.len - 1];
                    if (top.is_object) top.expecting_key = true;
                } else {
                    has_root = true;
                }
            },
            else => return invalidLine(atom.line),
        }
    }
}

fn closeValue(frames: []ScanFrame, has_root: *bool) void {
    if (frames.len == 0) has_root.* = true else if (frames[frames.len - 1].is_object) frames[frames.len - 1].expecting_key = true;
}

fn valueHasNul(value: Value) bool {
    return switch (value) {
        .string => |text| hasNul(text),
        .array => |list| blk: {
            for (list.items) |item| if (valueHasNul(item)) break :blk true;
            break :blk false;
        },
        .object => |object| blk: {
            for (object.values()) |item| if (valueHasNul(item)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn stringList(arena: Allocator, value: Value) Allocator.Error!?[]const []const u8 {
    const items = arrayItems(value) orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |item| switch (item) {
        .string => |text| try out.append(arena, text),
        else => return null,
    };
    return try out.toOwnedSlice(arena);
}

fn toolList(arena: Allocator, value: Value) Allocator.Error!?[]const []const u8 {
    if (value == .string) {
        const list = try arena.alloc([]const u8, 1);
        list[0] = value.string;
        return list;
    }
    return stringList(arena, value);
}

fn parseTimeout(text: []const u8) ?u32 {
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(value)) return null;
    if (value < @as(f64, @floatFromInt(limits.min_timeout_seconds)) or
        value > @as(f64, @floatFromInt(limits.max_timeout_seconds))) return null;
    if (@floor(value) != value) return null;
    return @intFromFloat(value);
}

const HookResult = union(enum) { hook: types.Hook, problem: Problem };
fn isHookKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "tool") or
        std.mem.eql(u8, key, "command") or std.mem.eql(u8, key, "args") or
        std.mem.eql(u8, key, "timeout") or std.mem.eql(u8, key, "if_broken");
}

/// What is wrong with each tool name that can never fit a tool.
fn wrongTools(arena: Allocator, tools: []const []const u8) Allocator.Error![]const Problem.Wrong {
    var wrong: std.ArrayList(Problem.Wrong) = .empty;
    for (tools) |name| {
        if (match.fxNameFor(std.mem.trimEnd(u8, name, "*"))) |right| {
            try wrong.append(arena, .{ .tool_name = .{ .tool = name, .right = right } });
        } else if (!match.validPattern(name)) {
            try wrong.append(arena, .{ .bad_tool_pattern = name });
        }
    }
    return wrong.items;
}

/// Reads one hook. `notes` gets each problem that leaves the hook running.
fn parseHook(arena: Allocator, tag: types.Tag, event_name: []const u8, index: usize, item: Value, notes: *std.ArrayList(Problem)) Allocator.Error!HookResult {
    const index_place: Problem.Place = .{ .hook = .{ .event = event_name, .index = index, .id = null } };
    const obj = switch (item) {
        .object => |object| object,
        else => return hookFailure(index_place, .no_id),
    };
    const id = switch (obj.get("id") orelse return hookFailure(index_place, .no_id)) {
        .string => |text| text,
        else => return hookFailure(index_place, .no_id),
    };
    if (hasNul(id)) return hookFailure(index_place, .{ .nul_byte = "id" });
    if (id.len == 0) return hookFailure(index_place, .no_id);
    if (!validId(id)) return hookFailure(index_place, .{ .bad_id = id });
    const place: Problem.Place = .{ .hook = .{ .event = event_name, .index = index, .id = id } };
    for (obj.keys()) |key| {
        if (!isHookKey(key)) return hookFailure(place, .{ .unknown_key = key });
    }
    for (obj.keys(), obj.values()) |key, value| {
        if (valueHasNul(value)) return hookFailure(place, .{ .nul_byte = key });
    }
    const command = switch (obj.get("command") orelse return hookFailure(place, .no_command)) {
        .string => |text| if (text.len == 0) return hookFailure(place, .no_command) else text,
        else => return hookFailure(place, .no_command),
    };
    var args: []const []const u8 = try arena.alloc([]const u8, 0);
    if (obj.get("args")) |value| {
        args = (try stringList(arena, value)) orelse return hookFailure(place, .{ .invalid_value = "args" });
    }
    var tool: ?[]const []const u8 = null;
    if (obj.get("tool")) |value| {
        tool = (try toolList(arena, value)) orelse return hookFailure(place, .{ .invalid_value = "tool" });
        // A name that can never fit must not take the hook's other tools away, so then the hook stays.
        const wrong = try wrongTools(arena, tool.?);
        if (wrong.len > 0 and wrong.len == tool.?.len) return hookFailure(place, wrong[0]);
        for (wrong) |one| try notes.append(arena, .{ .place = place, .wrong = one, .hook_runs = true });
    }
    var timeout: u32 = limits.default_timeout_seconds;
    if (obj.get("timeout")) |value| {
        const text = switch (value) {
            .number_string => |slice| slice,
            else => return hookFailure(place, .{ .invalid_value = "timeout" }),
        };
        timeout = parseTimeout(text) orelse return hookFailure(place, .{ .bad_timeout = text });
    }
    var if_broken: types.IfBroken = .block;
    if (obj.get("if_broken")) |value| {
        const text = switch (value) {
            .string => |slice| slice,
            else => return hookFailure(place, .{ .invalid_value = "if_broken" }),
        };
        if_broken = std.meta.stringToEnum(types.IfBroken, text) orelse return hookFailure(place, .{ .invalid_value = "if_broken" });
    }
    return .{ .hook = .{
        .event = tag,
        .id = id,
        .tool = tool,
        .command = command,
        .args = args,
        .timeout = timeout,
        .if_broken = if_broken,
    } };
}

fn parseNew(arena: Allocator, hooks_obj: std.json.ObjectMap) Allocator.Error!Loaded {
    var hooks: std.ArrayList(types.Hook) = .empty;
    var problems: std.ArrayList(Problem) = .empty;
    var seen_ids: std.StringHashMap(void) = .init(arena);
    for (hooks_obj.keys(), hooks_obj.values()) |event_key, event_value| {
        const tag = types.Tag.fromFileName(event_key) orelse {
            try problems.append(arena, .{ .place = .{ .event = event_key }, .wrong = .unknown_event });
            continue;
        };
        const items = arrayItems(event_value) orelse {
            try problems.append(arena, .{ .place = .{ .event = event_key }, .wrong = .event_not_list });
            continue;
        };
        for (items, 0..) |item, position| {
            const index = position + 1;
            switch (try parseHook(arena, tag, event_key, index, item, &problems)) {
                .problem => |problem| try problems.append(arena, problem),
                .hook => |hook| {
                    if (seen_ids.contains(hook.id)) {
                        try problems.append(arena, .{ .place = .{ .hook = .{ .event = event_key, .index = index, .id = hook.id } }, .wrong = .{ .duplicate_id = hook.id } });
                        continue;
                    }
                    try seen_ids.put(hook.id, {});
                    try hooks.append(arena, hook);
                },
            }
        }
    }
    return .{ .hooks = try hooks.toOwnedSlice(arena), .problems = try problems.toOwnedSlice(arena) };
}

fn isOldFormat(hooks_obj: std.json.ObjectMap) bool {
    for (hooks_obj.values()) |event_value| {
        for (arrayItems(event_value) orelse continue) |group| {
            const inner = objectField(group, "hooks") orelse continue;
            if (inner == .array) return true;
        }
    }
    return false;
}

fn countNewHooks(hooks_obj: std.json.ObjectMap) usize {
    var total: usize = 0;
    for (hooks_obj.values()) |value| total += if (arrayItems(value)) |items| items.len else 0;
    return total;
}

fn countOldHandlers(hooks_obj: std.json.ObjectMap) usize {
    var total: usize = 0;
    for (hooks_obj.values()) |event_value| for (arrayItems(event_value) orelse continue) |group| {
        const handlers = objectField(group, "hooks") orelse continue;
        total += if (arrayItems(handlers)) |items| items.len else 0;
    };
    return total;
}

fn nameChars(text: []const u8, allow_pipe: bool, allow_dash: bool) bool {
    if (text.len == 0) return false;
    for (text) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '_' => {},
        '|' => if (!allow_pipe) return false,
        '-' => if (!allow_dash) return false,
        else => return false,
    };
    return true;
}

const MatcherTools = union(enum) { tools: ?[]const []const u8, unsupported: []const u8 };
fn convertMatcher(arena: Allocator, tag: types.Tag, matcher: []const u8) Allocator.Error!MatcherTools {
    if (tag != .pre_tool_use and tag != .post_tool_use) return .{ .tools = null };
    if (matcher.len == 0 or std.mem.eql(u8, matcher, "*")) return .{ .tools = null };
    if (nameChars(matcher, true, false)) {
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, matcher, '|');
        while (it.next()) |part| {
            if (part.len > 0) try names.append(arena, match.fxNameFor(part) orelse part);
        }
        if (names.items.len == 0) return .{ .unsupported = matcher };
        return .{ .tools = try names.toOwnedSlice(arena) };
    }
    if (nameChars(matcher, false, true)) {
        const names = try arena.alloc([]const u8, 1);
        names[0] = match.fxNameFor(matcher) orelse matcher;
        return .{ .tools = names };
    }
    if (std.mem.endsWith(u8, matcher, ".*")) {
        const prefix = matcher[0 .. matcher.len - 2];
        if (prefix.len == 0) return .{ .tools = null };
        if (nameChars(prefix, false, true)) {
            const names = try arena.alloc([]const u8, 1);
            names[0] = try std.mem.concat(arena, u8, &.{ match.fxNameFor(prefix) orelse prefix, "*" });
            return .{ .tools = names };
        }
    }
    return .{ .unsupported = matcher };
}

const OldIdState = struct {
    reserved: std.StringHashMap(void),
    claimed: std.StringHashMap(void),
    next_new: usize = 1,
    arena: Allocator,
    fn generate(self: *OldIdState) Allocator.Error![]const u8 {
        while (true) {
            var digits: [words.max_digits]u8 = undefined;
            const candidate = try std.mem.concat(self.arena, u8, &.{ "hook-", words.decimal(&digits, self.next_new) });
            self.next_new += 1;
            if (self.reserved.contains(candidate) or self.claimed.contains(candidate)) continue;
            try self.claimed.put(candidate, {});
            try self.reserved.put(candidate, {});
            return candidate;
        }
    }
};

fn collectOldReservedIds(hooks_obj: std.json.ObjectMap, reserved: *std.StringHashMap(void)) Allocator.Error!void {
    for (hooks_obj.values()) |event_value| for (arrayItems(event_value) orelse continue) |group| {
        const handlers = objectField(group, "hooks") orelse continue;
        for (arrayItems(handlers) orelse continue) |handler| {
            if (handler != .object) continue;
            const fields = handler.object;
            switch (fields.get("id") orelse continue) {
                .string => |text| if (!hasNul(text) and validId(text)) try reserved.put(text, {}),
                else => {},
            }
        }
    };
}

fn oldHandlerPlace(fields: std.json.ObjectMap, event_name: []const u8, index: usize) Problem.Place {
    if (fields.get("id")) |value| switch (value) {
        .string => |text| if (!hasNul(text) and validId(text)) return .{ .hook = .{ .event = event_name, .index = index, .id = text } },
        else => {},
    };
    return .{ .hook = .{ .event = event_name, .index = index, .id = null } };
}

fn oldTimeout(text: []const u8) ?u32 {
    const seconds = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(seconds) or seconds <= 0) return null;
    if (seconds >= @as(f64, @floatFromInt(limits.max_timeout_seconds))) return limits.max_timeout_seconds;
    const rounded = @round(seconds);
    return if (rounded < 1) limits.min_timeout_seconds else @intFromFloat(rounded);
}

fn oldIfBroken(text: []const u8) ?types.IfBroken {
    if (std.mem.eql(u8, text, "block")) return .block;
    if (std.mem.eql(u8, text, "continue") or std.mem.eql(u8, text, "proceed")) return .@"continue";
    return null;
}

fn oldArrayValue(arena: Allocator, items: []const []const u8) Allocator.Error!Value {
    var list = std.json.Array.init(arena);
    for (items) |item| try list.append(.{ .string = item });
    return .{ .array = list };
}

fn convertOldHandler(
    arena: Allocator,
    tag: types.Tag,
    event_name: []const u8,
    index: usize,
    matcher: []const u8,
    item: Value,
    ids: *OldIdState,
) Allocator.Error!HookResult {
    if (item != .object) return hookFailure(.{ .hook = .{ .event = event_name, .index = index, .id = null } }, .{ .invalid_value = "hook" });
    const fields = item.object;
    const place = oldHandlerPlace(fields, event_name, index);
    const type_value = fields.get("type") orelse return hookFailure(place, .{ .invalid_value = "type" });
    switch (type_value) {
        .string => |text| if (!std.mem.eql(u8, text, "command")) return hookFailure(place, .{ .invalid_value = "type" }),
        else => return hookFailure(place, .{ .invalid_value = "type" }),
    }
    const tools = switch (try convertMatcher(arena, tag, matcher)) {
        .tools => |list| list,
        .unsupported => |text| return hookFailure(place, .{ .old_matcher_not_supported = text }),
    };
    var new_obj: std.json.ObjectMap = .empty;
    var explicit_id: ?[]const u8 = null;
    if (fields.get("id")) |id_value| {
        explicit_id = switch (id_value) {
            .string => |text| if (!hasNul(text) and validId(text)) text else null,
            else => null,
        };
        try new_obj.put(arena, "id", id_value);
    } else {
        try new_obj.put(arena, "id", .{ .string = try ids.generate() });
    }
    if (tools) |names| {
        try new_obj.put(arena, "tool", if (names.len == 1) .{ .string = names[0] } else try oldArrayValue(arena, names));
    }
    const command_value = fields.get("command") orelse return hookFailure(place, .no_command);
    if (command_value == .string) {
        try new_obj.put(arena, "command", command_value);
        if (fields.get("args")) |args_value| try new_obj.put(arena, "args", args_value);
    } else {
        const parts = arrayItems(command_value) orelse return hookFailure(place, .no_command);
        if (parts.len == 0) return hookFailure(place, .no_command);
        if (fields.get("args") != null) return hookFailure(place, .{ .invalid_value = "args" });
        for (parts) |part| {
            if (part != .string or part.string.len == 0) return hookFailure(place, .no_command);
        }
        try new_obj.put(arena, "command", parts[0]);
        if (parts.len > 1) {
            var list = std.json.Array.init(arena);
            for (parts[1..]) |part| try list.append(part);
            try new_obj.put(arena, "args", .{ .array = list });
        }
    }
    if (fields.get("timeout")) |timeout_value| {
        if (timeout_value != .number_string) {
            try new_obj.put(arena, "timeout", timeout_value);
        } else {
            const text = timeout_value.number_string;
            const timeout = oldTimeout(text) orelse return hookFailure(place, .{ .bad_timeout = text });
            var digits: [words.max_digits]u8 = undefined;
            try new_obj.put(arena, "timeout", .{ .number_string = try arena.dupe(u8, words.decimal(&digits, timeout)) });
        }
    }
    var decided: ?types.IfBroken = null;
    for ([_][]const u8{ "on_failure", "onFailure" }) |key| {
        const value = fields.get(key) orelse continue;
        const parsed = oldIfBroken(switch (value) {
            .string => |slice| slice,
            else => return hookFailure(place, .{ .invalid_value = key }),
        }) orelse return hookFailure(place, .{ .invalid_value = key });
        if (decided) |earlier| {
            if (earlier != parsed) return hookFailure(place, .{ .invalid_value = "on_failure" });
        } else {
            decided = parsed;
        }
    }
    if (decided) |value| {
        if (value == .@"continue") try new_obj.put(arena, "if_broken", .{ .string = "continue" });
    }
    // The converted file is loaded next, and that load reports these notes.
    var notes: std.ArrayList(Problem) = .empty;
    switch (try parseHook(arena, tag, event_name, index, .{ .object = new_obj }, &notes)) {
        .problem => |problem| return .{ .problem = problem },
        .hook => |hook| {
            if (explicit_id) |given| {
                if (ids.claimed.contains(given)) return hookFailure(place, .{ .duplicate_id = given });
                try ids.claimed.put(given, {});
            }
            return .{ .hook = hook };
        },
    }
}

fn convertOld(arena: Allocator, hooks_obj: std.json.ObjectMap) Allocator.Error!OldFormat {
    var hooks: std.ArrayList(types.Hook) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList(Problem) = .empty;
    var ids: OldIdState = .{
        .reserved = std.StringHashMap(void).init(arena),
        .claimed = std.StringHashMap(void).init(arena),
        .arena = arena,
    };
    try collectOldReservedIds(hooks_obj, &ids.reserved);
    for (hooks_obj.keys(), hooks_obj.values()) |event_key, event_value| {
        const tag_opt = types.Tag.fromFileName(event_key);
        if (tag_opt == null) {
            try removed.append(arena, event_key);
            continue;
        }
        const groups = arrayItems(event_value) orelse {
            try skipped.append(arena, .{ .place = .{ .event = event_key }, .wrong = .event_not_list });
            continue;
        };
        var hook_index: usize = 0;
        for (groups) |group| {
            const bad_group: Problem = .{ .place = .{ .event = event_key }, .wrong = .{ .invalid_value = "hooks" } };
            if (group != .object) {
                try skipped.append(arena, bad_group);
                continue;
            }
            const group_obj = group.object;
            const matcher_value = group_obj.get("matcher");
            const matcher: []const u8 = if (matcher_value) |value| switch (value) {
                .string => |text| text,
                else => {
                    try skipped.append(arena, .{ .place = .{ .event = event_key }, .wrong = .{ .invalid_value = "matcher" } });
                    continue;
                },
            } else "";
            const handlers = group_obj.get("hooks") orelse {
                try skipped.append(arena, bad_group);
                continue;
            };
            for (arrayItems(handlers) orelse {
                try skipped.append(arena, bad_group);
                continue;
            }) |handler| {
                hook_index += 1;
                switch (try convertOldHandler(arena, tag_opt.?, event_key, hook_index, matcher, handler, &ids)) {
                    .hook => |hook| try hooks.append(arena, hook),
                    .problem => |problem| try skipped.append(arena, problem),
                }
            }
        }
    }
    return .{
        .new_text = try writeNewFile(arena, hooks.items),
        .removed_events = try removed.toOwnedSlice(arena),
        .skipped = try skipped.toOwnedSlice(arena),
    };
}

/// Writes `hooks` as the text of a new-format hook file. The result is
/// allocated in `arena`; `parseFile` reads it back to the same hooks.
pub fn writeNewFile(arena: Allocator, hooks: []const types.Hook) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    writeHooks(&out.writer, hooks) catch return error.OutOfMemory;
    return arena.dupe(u8, out.written());
}

fn writeHooks(writer: *std.Io.Writer, hooks: []const types.Hook) std.Io.Writer.Error!void {
    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("hooks");
    try json.beginObject();
    const tag_count = std.enums.values(types.Tag).len;
    var order: [tag_count]types.Tag = undefined;
    var order_len: usize = 0;
    var seen: [tag_count]bool = @splat(false);
    for (hooks) |hook| {
        const index = @backingInt(hook.event);
        if (seen[index]) continue;
        seen[index] = true;
        order[order_len] = hook.event;
        order_len += 1;
    }
    for (order[0..order_len]) |tag| {
        try json.objectField(tag.fileName());
        try json.beginArray();
        for (hooks) |hook| {
            if (hook.event != tag) continue;
            try json.beginObject();
            try json.objectField("id");
            try json.write(hook.id);
            if (hook.tool) |names| {
                try json.objectField("tool");
                if (names.len == 1) try json.write(names[0]) else try json.write(names);
            }
            try json.objectField("command");
            try json.write(hook.command);
            if (hook.args.len > 0) {
                try json.objectField("args");
                try json.write(hook.args);
            }
            if (hook.timeout != limits.default_timeout_seconds) {
                try json.objectField("timeout");
                try json.write(hook.timeout);
            }
            if (hook.if_broken != .block) {
                try json.objectField("if_broken");
                try json.write("continue");
            }
            try json.endObject();
        }
        try json.endArray();
    }
    try json.endObject();
    try json.endObject();
}

test "a new-format file parses hooks in file order with defaults" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "id": "no-rm", "tool": "shell", "command": "./guard.sh", "timeout": 10 },
        \\      { "id": "all-tools", "command": "/usr/bin/true", "args": ["a", "b"], "if_broken": "continue" }
        \\    ],
        \\    "Stop": [
        \\      { "id": "tests", "tool": "ignored", "command": "./tests.sh" }
        \\    ]
        \\  }
        \\}
    ;
    const parsed = try parseFile(arena, text);
    const loaded = switch (parsed) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
    try std.testing.expectEqual(@as(usize, 3), loaded.hooks.len);

    try std.testing.expectEqual(types.Tag.pre_tool_use, loaded.hooks[0].event);
    try std.testing.expectEqualStrings("no-rm", loaded.hooks[0].id);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks[0].tool.?.len);
    try std.testing.expectEqualStrings("shell", loaded.hooks[0].tool.?[0]);
    try std.testing.expectEqualStrings("./guard.sh", loaded.hooks[0].command);
    try std.testing.expectEqual(@as(usize, 0), loaded.hooks[0].args.len);
    try std.testing.expectEqual(@as(u32, 10), loaded.hooks[0].timeout);
    try std.testing.expectEqual(types.IfBroken.block, loaded.hooks[0].if_broken);

    try std.testing.expect(loaded.hooks[1].tool == null);
    try std.testing.expectEqual(@as(usize, 2), loaded.hooks[1].args.len);
    try std.testing.expectEqualStrings("a", loaded.hooks[1].args[0]);
    try std.testing.expectEqual(@as(u32, 60), loaded.hooks[1].timeout);
    try std.testing.expectEqual(types.IfBroken.@"continue", loaded.hooks[1].if_broken);

    try std.testing.expectEqual(types.Tag.stop, loaded.hooks[2].event);
}

test "an invalid JSON file names the line of the error" {
    const text =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "id": "a", "tool": "shell", "command": "true" },
        \\      { "id": "b" "tool": "shell", "command": "true" }
        \\    ]
        \\  }
        \\}
        \\
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseFile(arena_state.allocator(), text);
    const refused = switch (parsed) {
        .refused => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 5), refused.invalid_json.line);
}

test "a repeated key at any depth is refused with the line of the second key and its name" {
    const nested =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "id": "a", "id": "b", "tool": "shell", "command": "true" }
        \\    ]
        \\  }
        \\}
        \\
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseFile(arena_state.allocator(), nested);
    switch (parsed) {
        .refused => |refused| {
            try std.testing.expectEqual(@as(usize, 4), refused.duplicate_key.line);
            try std.testing.expectEqualStrings("id", refused.duplicate_key.key);
        },
        else => return error.TestUnexpectedResult,
    }

    const root_duplicate =
        \\{
        \\  "hooks": {},
        \\  "hooks": {}
        \\}
        \\
    ;
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    const parsed_root = try parseFile(arena2.allocator(), root_duplicate);
    switch (parsed_root) {
        .refused => |refused| {
            try std.testing.expectEqual(@as(usize, 3), refused.duplicate_key.line);
            try std.testing.expectEqualStrings("hooks", refused.duplicate_key.key);
        },
        else => return error.TestUnexpectedResult,
    }

    const deep =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "id": "a", "tool": { "a": 1, "b": 2, "a": 3 }, "command": "true" }
        \\    ]
        \\  }
        \\}
        \\
    ;
    var arena3 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena3.deinit();
    const parsed_deep = try parseFile(arena3.allocator(), deep);
    switch (parsed_deep) {
        .refused => |refused| {
            try std.testing.expectEqual(@as(usize, 4), refused.duplicate_key.line);
            try std.testing.expectEqualStrings("a", refused.duplicate_key.key);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "257 hooks are refused and 256 hooks are accepted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const too_many = try hooksFileText(arena, 257);
    const parsed_many = try parseFile(arena, too_many);
    switch (parsed_many) {
        .refused => |refused| try std.testing.expectEqual(@as(usize, 257), refused.too_many_hooks),
        else => return error.TestUnexpectedResult,
    }

    const allowed = try hooksFileText(arena, 256);
    const parsed_allowed = try parseFile(arena, allowed);
    const loaded = switch (parsed_allowed) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 256), loaded.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
}

fn hooksFileText(arena: Allocator, count: usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"hooks\":{\"PreToolUse\":[");
    var index: usize = 0;
    while (index < count) : (index += 1) {
        if (index > 0) try out.appendSlice(arena, ",");
        try out.print(arena, "{{\"id\":\"h{d}\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}}", .{index + 1});
    }
    try out.appendSlice(arena, "]}}");
    return out.toOwnedSlice(arena);
}

test "a file over 1 MiB is refused as too large" {
    const bytes = try std.testing.allocator.alloc(u8, limits.max_file_bytes + 1);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, ' ');
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try parseFile(arena_state.allocator(), bytes);
    switch (parsed) {
        .refused => |refused| try std.testing.expect(refused == .too_large),
        else => return error.TestUnexpectedResult,
    }
}

test "a file whose root is not an object or is empty is refused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (try parseFile(arena, "[]")) {
        .refused => |refused| try std.testing.expect(refused == .not_an_object),
        else => return error.TestUnexpectedResult,
    }
    switch (try parseFile(arena, "")) {
        .refused => |refused| try std.testing.expectEqual(@as(usize, 1), refused.invalid_json.line),
        else => return error.TestUnexpectedResult,
    }
}

test "the problem texts of C08 name the hook or its place and what is wrong" {
    const messages = @import("messages.zig");
    const cases = [_]struct { text: []const u8, expected: []const u8 }{
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell","command":"/usr/bin/true","foo":true}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has an unknown key \"foo\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"tool":"shell","command":"/usr/bin/true"}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook 2 of PreToolUse has no \"id\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell"}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has no \"command\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell","command":"/usr/bin/true\u0000"}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has a NUL byte in \"command\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard\u0000","tool":"shell","command":"/usr/bin/true"}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook 2 of PreToolUse has a NUL byte in \"id\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell\u0000","command":"/usr/bin/true"}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has a NUL byte in \"tool\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell","command":"/usr/bin/true","args":["x\u0000y"]}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has a NUL byte in \"args\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"my guard","tool":"shell","command":"/usr/bin/true"}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook 2 of PreToolUse has the id \"my guard\", but an id has only letters, digits, \".\", \"_\", and \"-\". This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell","command":"/usr/bin/true","timeout":0}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has a \"timeout\" of 0, but it must be from 1 to 600. This hook does not run.",
        },
        .{
            .text =
            \\{"hooks":{"PreToolUse":[
            \\{"id":"keep","tool":"shell","command":"/usr/bin/true"},
            \\{"id":"guard","tool":"shell","command":"/usr/bin/true","timeout":601}
            \\]}}
            ,
            .expected = "~/.fx/hooks.json: hook \"guard\" has a \"timeout\" of 601, but it must be from 1 to 600. This hook does not run.",
        },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = try parseFile(arena, case.text);
        const loaded = switch (parsed) {
            .hooks => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 1), loaded.hooks.len);
        try std.testing.expectEqualStrings("keep", loaded.hooks[0].id);
        try std.testing.expectEqual(@as(usize, 1), loaded.problems.len);
        const message = try written(arena, messages.writeProblem, .{ "~/.fx/hooks.json", loaded.problems[0] });
        try std.testing.expectEqualStrings(case.expected, message);
    }
}

test "an unknown event gets one problem and its hooks do not run" {
    const text =
        \\{"hooks":{"PreToolUse":[{"id":"keep","command":"/usr/bin/true"}],
        \\"PreModelSwitch":[{"id":"one","command":"/usr/bin/true"},{"id":"two","command":"/usr/bin/true"}],
        \\"Stop":[{"id":"after","command":"/usr/bin/true"}]}}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, text);
    const loaded = switch (parsed) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), loaded.hooks.len);
    try std.testing.expectEqualStrings("keep", loaded.hooks[0].id);
    try std.testing.expectEqualStrings("after", loaded.hooks[1].id);
    try std.testing.expectEqual(@as(usize, 1), loaded.problems.len);
    try std.testing.expectEqualStrings("PreModelSwitch", loaded.problems[0].place.event);
    try std.testing.expect(loaded.problems[0].wrong == .unknown_event);
    const messages = @import("messages.zig");
    const message = try written(arena, messages.writeProblem, .{ "~/.fx/hooks.json", loaded.problems[0] });
    try std.testing.expectEqualStrings(
        "~/.fx/hooks.json: fx has no event \"PreModelSwitch\". This hook does not run.",
        message,
    );
}

test "an event that is not a list gets a problem" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, "{\"hooks\":{\"PreToolUse\":{}}}");
    const loaded = switch (parsed) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), loaded.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.problems.len);
    try std.testing.expect(loaded.problems[0].wrong == .event_not_list);
}

test "C17: a non-empty file without hooks or with hooks that is not an object is refused, and {} works" {
    const messages = @import("messages.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty = try parseFile(arena, "{}");
    const empty_loaded = switch (empty) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), empty_loaded.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), empty_loaded.problems.len);

    const cases = [_]struct { text: []const u8, refusal: Refusal, expected: []const u8 }{
        .{
            .text = "{\"hook\":{\"PreToolUse\":[{\"id\":\"a\",\"command\":\"true\"}]}}",
            .refusal = .no_hooks,
            .expected = "fx cannot read ~/.fx/hooks.json: it has no \"hooks\".",
        },
        .{
            .text = "{\"schema\":1}",
            .refusal = .no_hooks,
            .expected = "fx cannot read ~/.fx/hooks.json: it has no \"hooks\".",
        },
        .{
            .text = "{\"hooks\":[]}",
            .refusal = .hooks_not_object,
            .expected = "fx cannot read ~/.fx/hooks.json: its \"hooks\" is not an object.",
        },
        .{
            .text = "{\"hooks\":\"x\"}",
            .refusal = .hooks_not_object,
            .expected = "fx cannot read ~/.fx/hooks.json: its \"hooks\" is not an object.",
        },
        .{
            .text = "{\"hooks\":{},\"hook\":{}}",
            .refusal = .{ .unknown_key = "hook" },
            .expected = "fx cannot read ~/.fx/hooks.json: it has an unknown key \"hook\".",
        },
    };
    for (cases) |case| {
        const parsed = try parseFile(arena, case.text);
        const refused = switch (parsed) {
            .refused => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expect(std.meta.activeTag(refused) == std.meta.activeTag(case.refusal));
        const message = try written(arena, messages.writeRefusal, .{ "~/.fx/hooks.json", refused });
        try std.testing.expectEqualStrings(case.expected, message);
    }
}

test "C18: a tool name another agent uses is a problem that names the fx tool" {
    const messages = @import("messages.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { tool: []const u8, right: []const u8 }{
        .{ .tool = "Bash", .right = "shell" },
        .{ .tool = "Edit", .right = "edit_file" },
        .{ .tool = "MultiEdit", .right = "edit_file" },
        .{ .tool = "Skill", .right = "toolbox" },
        .{ .tool = "AskUserQuestion", .right = "ask_user_question" },
    };
    for (cases) |case| {
        const text = try arena.print(
            "{{\"hooks\":{{\"PreToolUse\":[{{\"id\":\"guard\",\"tool\":\"{s}\",\"command\":\"/usr/bin/true\"}}]}}}}",
            .{case.tool},
        );
        const parsed = try parseFile(arena, text);
        const loaded = switch (parsed) {
            .hooks => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 0), loaded.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), loaded.problems.len);
        const message = try written(arena, messages.writeProblem, .{ "~/.fx/hooks.json", loaded.problems[0] });
        const expected = try arena.print(
            "~/.fx/hooks.json: hook \"guard\" has the tool \"{s}\", but fx calls it \"{s}\". This hook does not run.",
            .{ case.tool, case.right },
        );
        try std.testing.expectEqualStrings(expected, message);
    }

    const list = try parseFile(arena, "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":[\"shell\",\"Bash\"],\"command\":\"/usr/bin/true\"}]}}");
    const list_loaded = switch (list) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    // The wrong name does not take `shell` away from the hook.
    try std.testing.expectEqual(@as(usize, 1), list_loaded.hooks.len);
    try std.testing.expect(match.fits(list_loaded.hooks[0], .pre_tool_use, "shell"));
    try std.testing.expectEqual(@as(usize, 1), list_loaded.problems.len);
    try std.testing.expectEqualStrings(
        "~/.fx/hooks.json: hook \"guard\" has the tool \"Bash\", but fx calls it \"shell\". This hook runs for its other tools only.",
        try written(arena, messages.writeProblem, .{ "~/.fx/hooks.json", list_loaded.problems[0] }),
    );

    const all_wrong = try parseFile(arena, "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":[\"sh*ll\",\"Bash\"],\"command\":\"/usr/bin/true\"}]}}");
    switch (all_wrong) {
        .hooks => |value| {
            try std.testing.expectEqual(@as(usize, 0), value.hooks.len);
            try std.testing.expectEqualStrings("sh*ll", value.problems[0].wrong.bad_tool_pattern);
        },
        else => return error.TestUnexpectedResult,
    }

    const wildcard = try parseFile(arena, "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"Bash*\",\"command\":\"/usr/bin/true\"}]}}");
    const wildcard_loaded = switch (wildcard) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), wildcard_loaded.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), wildcard_loaded.problems.len);
    try std.testing.expectEqualStrings("shell", wildcard_loaded.problems[0].wrong.tool_name.right);

    const own = try parseFile(arena, "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}]}}");
    switch (own) {
        .hooks => |value| try std.testing.expectEqual(@as(usize, 0), value.problems.len),
        else => return error.TestUnexpectedResult,
    }
}

test "the same id twice in one file: the first runs and the second is a problem" {
    const text =
        \\{"hooks":{"PreToolUse":[
        \\  {"id":"guard","command":"first"},
        \\  {"id":"guard","command":"second"}
        \\],"Stop":[{"id":"guard","command":"stop"}]}}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, text);
    const loaded = switch (parsed) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.len);
    try std.testing.expectEqualStrings("first", loaded.hooks[0].command);
    try std.testing.expectEqual(@as(usize, 2), loaded.problems.len);
    try std.testing.expectEqualStrings("guard", loaded.problems[0].place.hook.id.?);
    try std.testing.expectEqual(@as(usize, 2), loaded.problems[0].place.hook.index);
    try std.testing.expect(loaded.problems[0].wrong == .duplicate_id);
    try std.testing.expectEqual(@as(usize, 1), loaded.problems[1].place.hook.index);
    try std.testing.expect(loaded.problems[1].wrong == .duplicate_id);
}

test "an old-format file converts to a valid new file with the same hooks" {
    const text =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "matcher": "shell", "hooks": [ { "type": "command", "id": "keep", "command": "./keep.sh" } ] }
        \\    ],
        \\    "PreCompact": [
        \\      { "matcher": "manual", "hooks": [ { "type": "command", "id": "gone", "command": "/usr/bin/true" } ] }
        \\    ]
        \\  }
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, text);
    const old = switch (parsed) {
        .old_format => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), old.removed_events.len);
    try std.testing.expectEqualStrings("PreCompact", old.removed_events[0]);
    try std.testing.expectEqual(@as(usize, 0), old.skipped.len);
    try std.testing.expect(std.mem.find(u8, old.new_text, "PreCompact") == null);
    try std.testing.expect(std.mem.find(u8, old.new_text, "\"matcher\"") == null);

    const again = try parseFile(arena, old.new_text);
    const loaded = switch (again) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.len);
    const hook = loaded.hooks[0];
    try std.testing.expectEqual(types.Tag.pre_tool_use, hook.event);
    try std.testing.expectEqualStrings("keep", hook.id);
    try std.testing.expectEqual(@as(usize, 1), hook.tool.?.len);
    try std.testing.expectEqualStrings("shell", hook.tool.?[0]);
    try std.testing.expectEqualStrings("./keep.sh", hook.command);
    try std.testing.expectEqual(@as(usize, 0), hook.args.len);

    const messages = @import("messages.zig");
    const printed = try written(arena, messages.writeOldFormat, .{ "~/.fx/hooks.json", old.removed_events });
    try std.testing.expect(std.mem.find(u8, printed, "keep.sh") == null);
    try std.testing.expect(std.mem.find(u8, printed, "fx has no event \"PreCompact\", so its hook is not in the new file.") != null);
}

test "the old format converts command lists, args, timeout, if_broken, and a missing id" {
    const text =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "matcher": "Edit|Write", "hooks": [
        \\        { "type": "command", "command": ["/bin/echo", "a", "b"], "timeout": 30, "on_failure": "proceed" },
        \\        { "type": "command", "id": "second", "command": "/bin/echo", "args": ["x", "y"] }
        \\      ] }
        \\    ],
        \\    "PostToolUse": [
        \\      { "matcher": "mcp_demo_.*", "hooks": [ { "type": "command", "id": "mcp", "command": "/usr/bin/true" } ] }
        \\    ],
        \\    "Stop": [
        \\      { "hooks": [ { "type": "command", "id": "stop", "command": "/usr/bin/true", "onFailure": "continue" } ] }
        \\    ]
        \\  }
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, text);
    const old = switch (parsed) {
        .old_format => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), old.skipped.len);
    const again = try parseFile(arena, old.new_text);
    const loaded = switch (again) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
    try std.testing.expectEqual(@as(usize, 4), loaded.hooks.len);

    const first = loaded.hooks[0];
    try std.testing.expect(validId(first.id));
    try std.testing.expectEqual(@as(usize, 2), first.tool.?.len);
    try std.testing.expectEqualStrings("edit_file", first.tool.?[0]);
    try std.testing.expectEqualStrings("write_file", first.tool.?[1]);
    try std.testing.expectEqualStrings("/bin/echo", first.command);
    try std.testing.expectEqual(@as(usize, 2), first.args.len);
    try std.testing.expectEqualStrings("a", first.args[0]);
    try std.testing.expectEqualStrings("b", first.args[1]);
    try std.testing.expectEqual(@as(u32, 30), first.timeout);
    try std.testing.expectEqual(types.IfBroken.@"continue", first.if_broken);

    try std.testing.expectEqualStrings("second", loaded.hooks[1].id);
    try std.testing.expectEqual(@as(usize, 2), loaded.hooks[1].args.len);
    try std.testing.expectEqualStrings("x", loaded.hooks[1].args[0]);

    try std.testing.expectEqual(types.Tag.post_tool_use, loaded.hooks[2].event);
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks[2].tool.?.len);
    try std.testing.expectEqualStrings("mcp_demo_*", loaded.hooks[2].tool.?[0]);

    try std.testing.expectEqual(types.Tag.stop, loaded.hooks[3].event);
    try std.testing.expect(loaded.hooks[3].tool == null);
    try std.testing.expectEqual(types.IfBroken.@"continue", loaded.hooks[3].if_broken);
    try std.testing.expect(!std.mem.eql(u8, first.id, loaded.hooks[1].id));
}

test "an old matcher fx cannot convert leaves the hook out and names it" {
    const text =
        \\{
        \\  "hooks": {
        \\    "PreToolUse": [
        \\      { "matcher": "(Edit|Write)$", "hooks": [ { "type": "command", "id": "regex", "command": "/usr/bin/true" } ] },
        \\      { "matcher": "shell", "hooks": [ { "type": "command", "id": "keep", "command": "/usr/bin/true" } ] }
        \\    ]
        \\  }
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, text);
    const old = switch (parsed) {
        .old_format => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), old.skipped.len);
    try std.testing.expectEqualStrings("regex", old.skipped[0].place.hook.id.?);
    try std.testing.expectEqualStrings("(Edit|Write)$", old.skipped[0].wrong.old_matcher_not_supported);
    try std.testing.expectEqual(@as(usize, 0), old.removed_events.len);

    const again = try parseFile(arena, old.new_text);
    const loaded = switch (again) {
        .hooks => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), loaded.hooks.len);
    try std.testing.expectEqualStrings("keep", loaded.hooks[0].id);

    const messages = @import("messages.zig");
    const message = try written(arena, messages.writeProblem, .{ "~/.fx/hooks.json", old.skipped[0] });
    try std.testing.expectEqualStrings(
        "~/.fx/hooks.json: hook \"regex\" has a matcher \"(Edit|Write)$\" that fx cannot convert, so it is not in the new file. This hook does not run.",
        message,
    );
}

test "an old removed event is named once for all its hooks" {
    const text =
        \\{"hooks":{"PreCompact":[{"matcher":"auto","hooks":[
        \\  {"type":"command","command":"a"},{"type":"command","command":"b"}
        \\]}],"PreModelSwitch":[{"hooks":[{"type":"command","command":"c"}]}]}}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try parseFile(arena, text);
    const old = switch (parsed) {
        .old_format => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), old.removed_events.len);
    try std.testing.expectEqualStrings("PreCompact", old.removed_events[0]);
    try std.testing.expectEqualStrings("PreModelSwitch", old.removed_events[1]);
    try std.testing.expectEqual(@as(usize, 0), old.skipped.len);
}

test "refusal texts of C02, C03, C14, and text of a file over 1 MiB" {
    const messages = @import("messages.zig");
    const refusals = [_]struct { refused: Refusal, expected: []const u8 }{
        .{ .refused = .{ .invalid_json = .{ .line = 5 } }, .expected = "fx cannot read ~/.fx/hooks.json: line 5 is not valid JSON." },
        .{ .refused = .{ .duplicate_key = .{ .line = 4, .key = "id" } }, .expected = "fx cannot read ~/.fx/hooks.json: line 4 has \"id\" twice." },
        .{ .refused = .{ .too_many_hooks = 257 }, .expected = "fx cannot read ~/.fx/hooks.json: it has 257 hooks, and the limit is 256." },
        .{ .refused = .no_hooks, .expected = "fx cannot read ~/.fx/hooks.json: it has no \"hooks\"." },
        .{ .refused = .hooks_not_object, .expected = "fx cannot read ~/.fx/hooks.json: its \"hooks\" is not an object." },
    };
    for (refusals) |case| {
        const text = try written(std.testing.allocator, messages.writeRefusal, .{ "~/.fx/hooks.json", case.refused });
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.expected, text);
    }
}

fn expectAnyResult(bytes: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try parseFile(arena_state.allocator(), bytes);
    switch (result) {
        .hooks => |loaded| {
            try std.testing.expect(loaded.hooks.len <= limits.max_hooks_per_file);
            for (loaded.hooks) |hook| {
                try std.testing.expect(validId(hook.id));
                try std.testing.expect(hook.timeout >= limits.min_timeout_seconds and hook.timeout <= limits.max_timeout_seconds);
            }
        },
        .old_format => |old| {
            try std.testing.expect(old.new_text.len <= limits.max_file_bytes);
        },
        .refused => {},
    }
}

test "L12: any bytes give hooks, problems, or a refusal with a reason" {
    const fixed = [_][]const u8{
        "",
        "{",
        "[]",
        "null",
        "{}",
        "{\"hooks\":{}}",
        "{\"hooks\":{\"PreToolUse\":[]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"a\",\"command\":\"true\"}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"a\",\"tool\":\"shell\",\"command\":\"x\",\"timeout\":10}]}}",
    };
    for (fixed) |text| try expectAnyResult(text);

    var prng = std.Random.DefaultPrng.init(0x12_1201);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 4000) : (iterations += 1) {
        var buffer: [512]u8 = undefined;
        const len = random.uintLessThan(usize, buffer.len + 1);
        random.bytes(buffer[0..len]);
        try expectAnyResult(buffer[0..len]);
    }
}

test "L13: a correct file that fx writes reads back as the same hooks in the same order" {
    var prng = std.Random.DefaultPrng.init(0x13_1301);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 1500) : (iterations += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const tags = shuffledTags(random);
        const event_count = random.intRangeAtMost(usize, 1, tags.len);
        var expected: std.ArrayList(types.Hook) = .empty;
        var id_counter: usize = 0;
        for (tags[0..event_count]) |tag| {
            const hook_count = random.intRangeAtMost(usize, 1, 4);
            var i: usize = 0;
            while (i < hook_count) : (i += 1) {
                const id = try arena.print("id-{d}", .{id_counter});
                id_counter += 1;
                try expected.append(arena, try randomHook(random, arena, tag, id));
            }
        }
        const text = try writeNewFile(arena, expected.items);
        const parsed = try parseFile(arena, text);
        const loaded = switch (parsed) {
            .hooks => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
        try expectSameHooks(loaded.hooks, expected.items);
        const rewritten = try writeNewFile(arena, loaded.hooks);
        try std.testing.expectEqualStrings(text, rewritten);
    }
}

const bad_hook_items = [_][]const u8{
    "{\"tool\":\"shell\",\"command\":\"/usr/bin/true\"}",
    "{\"id\":\"bad-id\",\"tool\":\"shell\",\"command\":\"/usr/bin/true\",\"foo\":true}",
    "{\"id\":\"bad-id\",\"tool\":\"shell\"}",
    "{\"id\":\"bad id\",\"command\":\"/usr/bin/true\"}",
    "{\"id\":\"bad-id\",\"command\":\"/usr/bin/true\\u0000\"}",
    "{\"id\":\"bad-id\",\"command\":\"/usr/bin/true\",\"timeout\":0}",
    "{\"id\":\"bad-id\",\"command\":\"/usr/bin/true\",\"timeout\":601}",
    "{\"id\":\"bad-id\",\"tool\":\"shell\\u0000\",\"command\":\"/usr/bin/true\"}",
    "{\"id\":\"bad-id\",\"command\":\"/usr/bin/true\",\"args\":[\"a\\u0000b\"]}",
};

fn appendJsonString(out: *std.ArrayList(u8), arena: Allocator, text: []const u8) Allocator.Error!void {
    try out.append(arena, '"');
    for (text) |c| switch (c) {
        '"' => try out.appendSlice(arena, "\\\""),
        '\\' => try out.appendSlice(arena, "\\\\"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        '\t' => try out.appendSlice(arena, "\\t"),
        0x08 => try out.appendSlice(arena, "\\b"),
        0x0c => try out.appendSlice(arena, "\\f"),
        0x00...0x07, 0x0b, 0x0e...0x1f => try out.print(arena, "\\u{x:0>4}", .{c}),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
}

fn appendHookFields(out: *std.ArrayList(u8), arena: Allocator, hook: types.Hook) Allocator.Error!void {
    try out.appendSlice(arena, "{\"id\":");
    try appendJsonString(out, arena, hook.id);
    if (hook.tool) |names| {
        if (names.len == 1) {
            try out.appendSlice(arena, ",\"tool\":");
            try appendJsonString(out, arena, names[0]);
        } else {
            try out.appendSlice(arena, ",\"tool\":[");
            for (names, 0..) |name, index| {
                if (index > 0) try out.appendSlice(arena, ",");
                try appendJsonString(out, arena, name);
            }
            try out.appendSlice(arena, "]");
        }
    }
    try out.appendSlice(arena, ",\"command\":");
    try appendJsonString(out, arena, hook.command);
    if (hook.args.len > 0) {
        try out.appendSlice(arena, ",\"args\":[");
        for (hook.args, 0..) |arg, index| {
            if (index > 0) try out.appendSlice(arena, ",");
            try appendJsonString(out, arena, arg);
        }
        try out.appendSlice(arena, "]");
    }
    if (hook.timeout != limits.default_timeout_seconds) {
        try out.print(arena, ",\"timeout\":{d}", .{hook.timeout});
    }
    if (hook.if_broken == .@"continue") try out.appendSlice(arena, ",\"if_broken\":\"continue\"");
    try out.appendSlice(arena, "}");
}

test "L14: a problem in one hook does not change the other hooks" {
    var prng = std.Random.DefaultPrng.init(0x14_1401);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 1500) : (iterations += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const tag = shuffledTags(random)[random.uintLessThan(usize, 6)];
        const valid_count = random.intRangeAtMost(usize, 1, 4);
        var expected: std.ArrayList(types.Hook) = .empty;
        var i: usize = 0;
        while (i < valid_count) : (i += 1) {
            const id = try arena.print("v{d}", .{i});
            try expected.append(arena, try randomHook(random, arena, tag, id));
        }
        const bad_at = random.intRangeAtMost(usize, 0, valid_count);
        const bad_item = bad_hook_items[random.uintLessThan(usize, bad_hook_items.len)];

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "{\"hooks\":{\"");
        try out.appendSlice(arena, tag.fileName());
        try out.appendSlice(arena, "\":[");
        var position: usize = 0;
        var first = true;
        while (position <= valid_count) : (position += 1) {
            if (!first) try out.appendSlice(arena, ",");
            first = false;
            if (position == bad_at) {
                try out.appendSlice(arena, bad_item);
            } else {
                const hook_index = if (position < bad_at) position else position - 1;
                try appendHookFields(&out, arena, expected.items[hook_index]);
            }
        }
        try out.appendSlice(arena, "]}}");

        const parsed = try parseFile(arena, out.items);
        const loaded = switch (parsed) {
            .hooks => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 1), loaded.problems.len);
        try expectSameHooks(loaded.hooks, expected.items);
    }
}

const OldExpected = struct {
    event: types.Tag,
    tool: ?[]const []const u8,
    command: []const u8,
    args: []const []const u8,
    timeout: u32,
    if_broken: types.IfBroken,
};

fn expectedOldTools(arena: Allocator, tag: types.Tag, matcher: []const u8) Allocator.Error!?[]const []const u8 {
    if (tag != .pre_tool_use and tag != .post_tool_use) return null;
    if (std.mem.eql(u8, matcher, "") or std.mem.eql(u8, matcher, "*")) return null;
    if (std.mem.eql(u8, matcher, "shell")) {
        const names = try arena.alloc([]const u8, 1);
        names[0] = "shell";
        return names;
    }
    if (std.mem.eql(u8, matcher, "Edit|Write")) {
        const names = try arena.alloc([]const u8, 2);
        names[0] = "edit_file";
        names[1] = "write_file";
        return names;
    }
    if (std.mem.eql(u8, matcher, "Bash|Read")) {
        const names = try arena.alloc([]const u8, 2);
        names[0] = "shell";
        names[1] = "read_file";
        return names;
    }
    if (std.mem.eql(u8, matcher, "Skill")) {
        const names = try arena.alloc([]const u8, 1);
        names[0] = "toolbox";
        return names;
    }
    const names = try arena.alloc([]const u8, 1);
    names[0] = "mcp_demo_*";
    return names;
}

test "L15: an old-format file converts to a correct file with the same event, tool, command, and arguments" {
    const matcher_choices = [_][]const u8{ "", "*", "shell", "Edit|Write", "Bash|Read", "Skill", "mcp_demo_.*" };
    const event_names = [_][]const u8{ "PreToolUse", "PostToolUse", "UserPromptSubmit", "Stop", "SessionStart", "Notification" };
    const tags_by_name = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };
    var prng = std.Random.DefaultPrng.init(0x15_1501);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 1000) : (iterations += 1) {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const order = shuffledTags(random);
        const event_count = random.intRangeAtMost(usize, 1, order.len);
        var expected: std.ArrayList(OldExpected) = .empty;
        var id_counter: usize = 0;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "{\"hooks\":{");
        var first_event = true;
        for (order[0..event_count]) |tag| {
            if (!first_event) try out.appendSlice(arena, ",");
            first_event = false;
            const event_index: usize = blk: {
                for (tags_by_name, 0..) |candidate, index| {
                    if (candidate == tag) break :blk index;
                }
                unreachable;
            };
            const event_name = event_names[event_index];
            try out.appendSlice(arena, "\"");
            try out.appendSlice(arena, event_name);
            try out.appendSlice(arena, "\":[");
            const group_count = random.intRangeAtMost(usize, 1, 2);
            var group_index: usize = 0;
            while (group_index < group_count) : (group_index += 1) {
                if (group_index > 0) try out.appendSlice(arena, ",");
                const matcher = matcher_choices[random.uintLessThan(usize, matcher_choices.len)];
                try out.appendSlice(arena, "{\"matcher\":");
                try appendJsonString(&out, arena, matcher);
                const tool_expected = try expectedOldTools(arena, tag, matcher);
                try out.appendSlice(arena, ",\"hooks\":[");
                const handler_count = random.intRangeAtMost(usize, 1, 2);
                var handler_index: usize = 0;
                while (handler_index < handler_count) : (handler_index += 1) {
                    if (handler_index > 0) try out.appendSlice(arena, ",");
                    try out.appendSlice(arena, "{\"type\":\"command\"");
                    const has_id = random.boolean();
                    if (has_id) {
                        const id = try arena.print("h{d}", .{id_counter});
                        id_counter += 1;
                        try out.appendSlice(arena, ",\"id\":");
                        try appendJsonString(&out, arena, id);
                    }
                    var command: []const u8 = undefined;
                    var args: []const []const u8 = try arena.alloc([]const u8, 0);
                    if (random.boolean()) {
                        const part_count = random.intRangeAtMost(usize, 1, 3);
                        const parts = try arena.alloc([]const u8, part_count);
                        for (parts) |*part| part.* = try randomText(random, arena, 1, 6);
                        command = parts[0];
                        args = parts[1..];
                        try out.appendSlice(arena, ",\"command\":[");
                        for (parts, 0..) |part, part_index| {
                            if (part_index > 0) try out.appendSlice(arena, ",");
                            try appendJsonString(&out, arena, part);
                        }
                        try out.appendSlice(arena, "]");
                    } else {
                        command = try randomText(random, arena, 1, 6);
                        try out.appendSlice(arena, ",\"command\":");
                        try appendJsonString(&out, arena, command);
                        if (random.boolean()) {
                            args = try randomArgs(random, arena, 2);
                            try out.appendSlice(arena, ",\"args\":[");
                            for (args, 0..) |arg, arg_index| {
                                if (arg_index > 0) try out.appendSlice(arena, ",");
                                try appendJsonString(&out, arena, arg);
                            }
                            try out.appendSlice(arena, "]");
                        }
                    }
                    var timeout: u32 = limits.default_timeout_seconds;
                    if (random.boolean()) {
                        timeout = random.intRangeAtMost(u32, limits.min_timeout_seconds, limits.max_timeout_seconds);
                        try out.print(arena, ",\"timeout\":{d}", .{timeout});
                    }
                    var if_broken: types.IfBroken = .block;
                    if (random.boolean()) {
                        const choice = random.uintLessThan(u8, 3);
                        const key = if (random.boolean()) "on_failure" else "onFailure";
                        const value = switch (choice) {
                            0 => "block",
                            1 => "continue",
                            else => "proceed",
                        };
                        if (choice != 0) if_broken = .@"continue";
                        try out.print(arena, ",\"{s}\":\"{s}\"", .{ key, value });
                    }
                    try out.appendSlice(arena, "}");
                    try expected.append(arena, .{
                        .event = tag,
                        .tool = tool_expected,
                        .command = command,
                        .args = args,
                        .timeout = timeout,
                        .if_broken = if_broken,
                    });
                }
                try out.appendSlice(arena, "]}");
            }
            try out.appendSlice(arena, "]");
        }
        const has_removed = random.boolean();
        if (has_removed) {
            if (!first_event) try out.appendSlice(arena, ",");
            try out.appendSlice(arena, "\"PreCompact\":[{\"matcher\":\"auto\",\"hooks\":[{\"type\":\"command\",\"command\":\"/usr/bin/true\"}]}]");
        }
        try out.appendSlice(arena, "}}");

        const parsed = try parseFile(arena, out.items);
        const old = switch (parsed) {
            .old_format => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 0), old.skipped.len);
        if (has_removed) {
            try std.testing.expectEqual(@as(usize, 1), old.removed_events.len);
            try std.testing.expectEqualStrings("PreCompact", old.removed_events[0]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), old.removed_events.len);
        }
        const again = try parseFile(arena, old.new_text);
        const loaded = switch (again) {
            .hooks => |value| value,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
        try std.testing.expectEqual(expected.items.len, loaded.hooks.len);
        for (expected.items, loaded.hooks) |want, got| {
            try std.testing.expectEqual(want.event, got.event);
            try expectSameTool(want.tool, got.tool);
            try std.testing.expectEqualStrings(want.command, got.command);
            try std.testing.expectEqual(want.args.len, got.args.len);
            for (want.args, got.args) |want_arg, got_arg| try std.testing.expectEqualStrings(want_arg, got_arg);
            try std.testing.expectEqual(want.timeout, got.timeout);
            try std.testing.expectEqual(want.if_broken, got.if_broken);
            try std.testing.expect(validId(got.id));
        }
    }
}

fn written(arena: Allocator, comptime func: anytype, args: anytype) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    try @call(.auto, func, .{&out.writer} ++ args);
    return arena.dupe(u8, out.written());
}

fn expectSameHooks(actual: []const types.Hook, expected: []const types.Hook) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |got, want| {
        try std.testing.expectEqual(want.event, got.event);
        try std.testing.expectEqualStrings(want.id, got.id);
        try expectSameTool(want.tool, got.tool);
        try std.testing.expectEqualStrings(want.command, got.command);
        try std.testing.expectEqual(want.args.len, got.args.len);
        for (want.args, got.args) |expected_arg, actual_arg| {
            try std.testing.expectEqualStrings(expected_arg, actual_arg);
        }
        try std.testing.expectEqual(want.timeout, got.timeout);
        try std.testing.expectEqual(want.if_broken, got.if_broken);
    }
}

fn expectSameTool(expected: ?[]const []const u8, actual: ?[]const []const u8) !void {
    if (expected == null or actual == null) {
        try std.testing.expect(expected == null and actual == null);
        return;
    }
    try std.testing.expectEqual(expected.?.len, actual.?.len);
    for (expected.?, actual.?) |want, got| try std.testing.expectEqualStrings(want, got);
}

const random_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-";

fn randomText(random: std.Random, arena: Allocator, min_len: usize, max_len: usize) Allocator.Error![]const u8 {
    const len = if (max_len <= min_len) min_len else random.intRangeAtMost(usize, min_len, max_len);
    const text = try arena.alloc(u8, len);
    for (text) |*byte| byte.* = random_chars[random.uintLessThan(usize, random_chars.len)];
    return text;
}

fn randomTool(random: std.Random, arena: Allocator) Allocator.Error!?[]const []const u8 {
    switch (random.uintLessThan(u8, 3)) {
        0 => return null,
        1 => {
            const name = try randomToolName(random, arena);
            const names = try arena.alloc([]const u8, 1);
            names[0] = name;
            return names;
        },
        else => {
            const count = random.uintLessThan(usize, 4);
            const names = try arena.alloc([]const u8, count);
            for (names) |*slot| slot.* = try randomToolName(random, arena);
            return names;
        },
    }
}

fn randomToolName(random: std.Random, arena: Allocator) Allocator.Error![]const u8 {
    const base = try randomText(random, arena, 1, 8);
    switch (random.uintLessThan(u8, 4)) {
        0 => return std.mem.concat(arena, u8, &.{ base, "*" }),
        else => return base,
    }
}

fn randomArgs(random: std.Random, arena: Allocator, max_count: usize) Allocator.Error![]const []const u8 {
    const count = random.uintLessThan(usize, max_count + 1);
    const args = try arena.alloc([]const u8, count);
    for (args) |*arg| arg.* = try randomText(random, arena, 0, 6);
    return args;
}

fn randomHook(random: std.Random, arena: Allocator, tag: types.Tag, id: []const u8) Allocator.Error!types.Hook {
    const command = try randomText(random, arena, 1, 10);
    return .{
        .event = tag,
        .id = id,
        .tool = try randomTool(random, arena),
        .command = command,
        .args = try randomArgs(random, arena, 3),
        .timeout = random.intRangeAtMost(u32, limits.min_timeout_seconds, limits.max_timeout_seconds),
        .if_broken = if (random.boolean()) .block else .@"continue",
    };
}

fn shuffledTags(random: std.Random) [std.enums.values(types.Tag).len]types.Tag {
    var tags = [_]types.Tag{
        .pre_tool_use,
        .post_tool_use,
        .user_prompt_submit,
        .stop,
        .session_start,
        .notification,
    };
    var i: usize = tags.len - 1;
    while (i > 0) : (i -= 1) {
        const j = random.uintLessThan(usize, i + 1);
        std.mem.swap(types.Tag, &tags[i], &tags[j]);
    }
    return tags;
}

test "hook files nested 300, 10000, and 500000 levels are refused without a crash" {
    for ([_]usize{ 300, 10_000, 500_000 }) |depth| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const bytes = try arena.alloc(u8, depth * 2);
        @memset(bytes[0..depth], '[');
        @memset(bytes[depth..], ']');
        const parsed = try parseFile(arena, bytes);
        try std.testing.expect(parsed != .hooks);
    }
}

test "old-format hook files nested 300, 10000, and 500000 levels are refused without a crash" {
    for ([_]usize{ 300, 10_000, 500_000 }) |depth| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const list = try arena.alloc(u8, depth * 2);
        @memset(list[0..depth], '[');
        @memset(list[depth..], ']');
        const bytes = try std.mem.concat(arena, u8, &.{
            "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"g\",\"command\":\"echo ",
            list,
            "\"}]}]}}",
        });
        const parsed = try parseFile(arena, bytes);
        try std.testing.expect(parsed != .hooks);
    }
}
