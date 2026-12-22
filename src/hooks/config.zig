//! Reads one hook file into owned hooks and diagnostics. A bad entry is
//! skipped with a diagnostic, and the rest of the file still loads.

const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");
const match = @import("match.zig");
const limits = @import("limits.zig");

/// Where a hook comes from. Later layers run after earlier ones.
pub const Layer = enum { profile, workspace, project };

/// The profile key that once made fx read hooks from Claude Code settings files. fx reads hooks only from its own
/// files now (`RULES.md` R4.10), so a file that still sets it is told why its Claude Code hooks stopped.
const removed_claude_settings_key = "claude_settings";
const removed_claude_settings_message = "fx no longer reads Claude Code settings files, so this key does nothing; move their hooks into an fx hook file such as ~/.fx/hooks.json";

/// How fx starts a hook process.
pub const Command = union(enum) {
    /// Runs through `/bin/sh -c`.
    shell: []u8,
    /// Runs without a shell; the first item is the program.
    argv: [][]u8,
};

/// One hook from a file. Owns its memory.
pub const Hook = struct {
    id: []u8,
    event: event.EventName,
    matcher_text: []u8,
    matcher: match.Matcher,
    command: Command,
    timeout_ms: u32,
    on_failure: answer.OnFailure,
    layer: Layer,
    /// SHA-256 of what the hook does; fx stores trust by this hash.
    hash: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    /// Where the hook is in its file, such as "hooks.PreToolUse[0].hooks[1]".
    where: []u8,
};

/// One problem fx found in a file. Owns its memory. `cause` is the error that
/// made it, such as `SyntaxError` for a file that is not JSON; the engine has
/// no words for errors, so the host that shows the problem says it in words
/// after `message`.
const Diagnostic = struct { where: []u8, message: []u8, cause: ?anyerror = null };

/// Everything fx read from one file. Owns its memory; free it with deinit.
pub const File = struct {
    hooks: []Hook = &.{},
    diagnostics: []Diagnostic = &.{},

    pub fn deinit(self: *File, alloc: std.mem.Allocator) void {
        for (self.hooks) |*hook| freeHook(alloc, hook);
        for (self.diagnostics) |diagnostic| {
            alloc.free(diagnostic.where);
            alloc.free(diagnostic.message);
        }
        if (self.hooks.len > 0) alloc.free(self.hooks);
        if (self.diagnostics.len > 0) alloc.free(self.diagnostics);
        self.* = undefined;
    }
};

pub const ParseOptions = struct {
    layer: Layer,
    /// For the profile file: also read `workspaces["<workspace_root>"].hooks`.
    workspace_root: ?[]const u8 = null,
};

/// Parses `bytes`. The caller owns the result. Only running out of memory is an error;
/// every problem in the file becomes a diagnostic.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) std.mem.Allocator.Error!File {
    if (limits.exceedsJsonDepth(bytes, limits.max_json_depth)) {
        return singleDiagnostic(alloc, "", comptime std.fmt.comptimePrint("JSON nests deeper than {d} levels", .{limits.max_json_depth}));
    }
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var file = try singleDiagnostic(alloc, "", "not valid JSON");
            file.diagnostics[0].cause = err;
            return file;
        },
    };
    defer parsed.deinit();

    var builder: Builder = .{ .alloc = alloc, .options = options };
    errdefer builder.deinit();

    try builder.readTop(parsed.value);
    return builder.finish();
}

/// How many bytes of a hook's hash its default id uses. Each byte takes two hex digits.
const default_id_hash_bytes = 6;

/// The default id of a hook: the first `default_id_hash_bytes` bytes of its hash, in lowercase hex.
fn defaultId(hash: [std.crypto.hash.sha2.Sha256.digest_length]u8) [default_id_hash_bytes * 2]u8 {
    const digits = "0123456789abcdef";
    var id: [default_id_hash_bytes * 2]u8 = undefined;
    for (hash[0..default_id_hash_bytes], 0..) |byte, index| {
        id[index * 2] = digits[byte >> 4];
        id[index * 2 + 1] = digits[byte & 0x0f];
    }
    return id;
}

/// Frees the memory of one hook.
fn freeHook(alloc: std.mem.Allocator, hook: *Hook) void {
    alloc.free(hook.id);
    alloc.free(hook.matcher_text);
    hook.matcher.deinit(alloc);
    freeCommand(alloc, hook.command);
    alloc.free(hook.where);
}

fn freeCommand(alloc: std.mem.Allocator, command: Command) void {
    switch (command) {
        .shell => |text| alloc.free(text),
        .argv => |items| {
            for (items) |item| alloc.free(item);
            if (items.len > 0) alloc.free(items);
        },
    }
}

/// A file holding one diagnostic. On error nothing is left allocated.
fn singleDiagnostic(alloc: std.mem.Allocator, where: []const u8, message: []const u8) std.mem.Allocator.Error!File {
    const owned_where = try alloc.dupe(u8, where);
    errdefer alloc.free(owned_where);
    const owned_message = try alloc.dupe(u8, message);
    errdefer alloc.free(owned_message);
    const diagnostics = try alloc.alloc(Diagnostic, 1);
    diagnostics[0] = .{ .where = owned_where, .message = owned_message };
    return .{ .diagnostics = diagnostics };
}

/// Keys of a handler that fx reads. Any other key causes the handler to be skipped.
const read_handler_keys = [_][]const u8{
    "type", "command", "args", "timeout", "on_failure", "id",
};

/// The keys a hook group may hold besides its `hooks` list.
fn isKnownGroupKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "matcher") or std.mem.eql(u8, key, "hooks");
}

fn isKnownHandlerKey(key: []const u8) bool {
    for (read_handler_keys) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > limits.hook_id_bytes) return false;
    for (id) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
            else => return false,
        }
    }
    return true;
}

/// Collects hooks and diagnostics while the file is read, and owns them until finish.
const Builder = struct {
    alloc: std.mem.Allocator,
    options: ParseOptions,
    hooks: std.ArrayList(Hook) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    /// Whether the cap diagnostic was already added.
    capped: bool = false,

    fn deinit(self: *Builder) void {
        for (self.hooks.items) |*hook| freeHook(self.alloc, hook);
        self.hooks.deinit(self.alloc);
        for (self.diagnostics.items) |diagnostic| {
            self.alloc.free(diagnostic.where);
            self.alloc.free(diagnostic.message);
        }
        self.diagnostics.deinit(self.alloc);
    }

    fn finish(self: *Builder) std.mem.Allocator.Error!File {
        var file = File{};
        errdefer file.deinit(self.alloc);
        file.hooks = try self.hooks.toOwnedSlice(self.alloc);
        file.diagnostics = try self.diagnostics.toOwnedSlice(self.alloc);
        return file;
    }

    noinline fn report(self: *Builder, where: []const u8, message: []const u8) std.mem.Allocator.Error!void {
        const owned_message = try self.alloc.dupe(u8, message);
        try self.reportOwned(where, owned_message);
    }

    noinline fn reportOwned(self: *Builder, where: []const u8, owned_message: []u8) std.mem.Allocator.Error!void {
        errdefer self.alloc.free(owned_message);
        const owned_where = try self.alloc.dupe(u8, where);
        errdefer self.alloc.free(owned_where);
        try self.diagnostics.append(self.alloc, .{ .where = owned_where, .message = owned_message });
    }

    noinline fn concat3(self: *Builder, a: []const u8, b: []const u8, c: []const u8) std.mem.Allocator.Error![]u8 {
        return std.mem.concat(self.alloc, u8, &.{ a, b, c });
    }

    noinline fn reportParts(self: *Builder, where: []const u8, a: []const u8, b: []const u8, c: []const u8) std.mem.Allocator.Error!void {
        const message = try self.concat3(a, b, c);
        try self.reportOwned(where, message);
    }

    /// Reports each key that `isKnown` does not accept and returns whether any was reported.
    noinline fn reportUnknownKeys(
        self: *Builder,
        where: []const u8,
        keys: []const []const u8,
        isKnown: *const fn ([]const u8) bool,
    ) std.mem.Allocator.Error!bool {
        var found = false;
        for (keys) |key| {
            if (isKnown(key)) continue;
            found = true;
            const key_path = try self.concat3(where, ".", key);
            defer self.alloc.free(key_path);
            try self.reportParts(key_path, "unknown key \"", key, "\"");
        }
        return found;
    }

    fn readTop(self: *Builder, root: std.json.Value) std.mem.Allocator.Error!void {
        if (root != .object) {
            try self.report("", "the file must hold a JSON object");
            return;
        }
        if (root.object.get("hooks")) |hooks_value| {
            try self.readEvents(hooks_value, self.options.layer, "hooks");
        }
        if (root.object.get("workspaces")) |workspaces_value| {
            try self.readWorkspaces(workspaces_value);
        }
        if (root.object.get(removed_claude_settings_key) != null) {
            try self.report(removed_claude_settings_key, removed_claude_settings_message);
        }
        for (root.object.keys()) |key| {
            if (std.mem.eql(u8, key, "hooks") or std.mem.eql(u8, key, "workspaces") or
                std.mem.eql(u8, key, removed_claude_settings_key) or std.mem.eql(u8, key, "$schema")) continue;
            try self.reportParts(key, "unknown key \"", key, "\"");
        }
    }

    fn readWorkspaces(self: *Builder, value: std.json.Value) std.mem.Allocator.Error!void {
        if (self.options.layer != .profile) {
            try self.report("workspaces", "workspaces is read only from the profile hook file");
            return;
        }
        if (value != .object) {
            try self.report("workspaces", "workspaces must be an object");
            return;
        }
        const root = self.options.workspace_root orelse return;
        const entry = value.object.get(root) orelse return;
        if (entry != .object) {
            try self.report("workspaces", "a workspace must be an object");
            return;
        }

        const prefix = try self.concat3("workspaces[\"", root, "\"].hooks");
        defer self.alloc.free(prefix);
        if (entry.object.get("hooks")) |hooks_value| {
            try self.readEvents(hooks_value, .workspace, prefix);
        }
        for (entry.object.keys()) |key| {
            if (std.mem.eql(u8, key, "hooks")) continue;
            const where = try self.concat3("workspaces[\"", root, "\"]");
            defer self.alloc.free(where);
            const key_path = try self.concat3(where, ".", key);
            defer self.alloc.free(key_path);
            try self.reportParts(key_path, "unknown key \"", key, "\"");
        }
    }

    fn readEvents(
        self: *Builder,
        value: std.json.Value,
        layer: Layer,
        prefix: []const u8,
    ) std.mem.Allocator.Error!void {
        if (value != .object) {
            try self.report(prefix, "hooks must be an object");
            return;
        }
        for (value.object.keys(), value.object.values()) |key, event_value| {
            const where = try self.concat3(prefix, ".", key);
            defer self.alloc.free(where);

            const name = event.EventName.fromFileName(key) orelse {
                try self.reportParts(where, "unknown event \"", key, "\"");
                continue;
            };
            if (event_value != .array) {
                try self.reportParts(where, "", key, " must be a list");
                continue;
            }
            for (event_value.array.items, 0..) |group, index| {
                try self.readGroup(group, name, layer, where, index);
            }
        }
    }

    fn readGroup(
        self: *Builder,
        value: std.json.Value,
        name: event.EventName,
        layer: Layer,
        event_path: []const u8,
        index: usize,
    ) std.mem.Allocator.Error!void {
        const where = try self.alloc.print("{s}[{d}]", .{ event_path, index });
        defer self.alloc.free(where);

        if (value != .object) {
            try self.report(where, "a hook group must be an object");
            return;
        }

        var matcher_text: []const u8 = "";
        if (value.object.get("matcher")) |matcher_value| {
            if (matcher_value != .string) {
                try self.report(where, "matcher must be a string");
                return;
            }
            matcher_text = matcher_value.string;
        }
        if (name.capabilities().match == .none and matcher_text.len > 0 and !std.mem.eql(u8, matcher_text, "*")) {
            try self.reportParts(where, "", name.fileName(), " has no matcher; this matcher is ignored");
            matcher_text = "";
        }
        {
            const probe = try self.compileMatcher(where, matcher_text);
            if (probe == null) return;
            var compiled = probe.?;
            compiled.deinit(self.alloc);
        }

        const handlers = value.object.get("hooks") orelse {
            try self.report(where, "a hook group needs a \"hooks\" list");
            return;
        };
        if (handlers != .array) {
            try self.report(where, "a hook group needs a \"hooks\" list");
            return;
        }

        _ = try self.reportUnknownKeys(where, value.object.keys(), &isKnownGroupKey);

        for (handlers.array.items, 0..) |handler, handler_index| {
            const handler_path = try self.alloc.print("{s}.hooks[{d}]", .{ where, handler_index });
            defer self.alloc.free(handler_path);
            try self.readHandler(handler, name, layer, matcher_text, handler_path);
        }
    }

    /// Compiles a matcher, or reports why it cannot be compiled. The caller owns a success.
    fn compileMatcher(self: *Builder, where: []const u8, matcher_text: []const u8) std.mem.Allocator.Error!?match.Matcher {
        if (match.compile(self.alloc, matcher_text)) |compiled| {
            return compiled;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMatcher => {
                try self.reportParts(where, "matcher \"", matcher_text, "\" is not valid");
                return null;
            },
            error.MatcherTooLong => {
                try self.report(where, comptime std.fmt.comptimePrint("matcher is longer than {d} bytes", .{limits.matcher_bytes}));
                return null;
            },
        }
    }

    fn readHandler(
        self: *Builder,
        value: std.json.Value,
        name: event.EventName,
        layer: Layer,
        matcher_text: []const u8,
        where: []const u8,
    ) std.mem.Allocator.Error!void {
        if (self.hooks.items.len >= limits.hooks_per_file) {
            if (!self.capped) {
                self.capped = true;
                try self.report(where, comptime std.fmt.comptimePrint("this file has more than {d} hooks; fx reads the first {d}", .{
                    limits.hooks_per_file,
                    limits.hooks_per_file,
                }));
            }
            return;
        }

        if (value != .object) {
            try self.report(where, "a hook must be an object");
            return;
        }

        const type_value = value.object.get("type") orelse {
            try self.report(where, "type must be \"command\"");
            return;
        };
        if (type_value != .string) {
            try self.report(where, "type must be \"command\"");
            return;
        }
        const type_text = type_value.string;
        if (!std.mem.eql(u8, type_text, "command")) {
            if (std.mem.eql(u8, type_text, "http") or std.mem.eql(u8, type_text, "prompt") or
                std.mem.eql(u8, type_text, "agent") or std.mem.eql(u8, type_text, "mcp_tool"))
            {
                try self.reportParts(where, "type \"", type_text, "\" is not supported yet");
            } else {
                try self.report(where, "type must be \"command\"");
            }
            return;
        }

        if (try self.reportUnknownKeys(where, value.object.keys(), &isKnownHandlerKey)) return;

        var command: ?Command = null;
        defer {
            if (command) |held| freeCommand(self.alloc, held);
        }

        const command_value = value.object.get("command") orelse {
            try self.report(where, "command must be a non-empty string or a list of strings");
            return;
        };
        switch (command_value) {
            .string => |text| {
                if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
                    try self.report(where, "command must be a non-empty string or a list of strings");
                    return;
                }
                if (std.mem.findScalar(u8, text, 0) != null) {
                    try self.report(where, "command must not contain a NUL byte");
                    return;
                }
                command = Command{ .shell = try self.alloc.dupe(u8, text) };
            },
            .array => |array| {
                for (array.items) |item| {
                    if (item == .string and std.mem.findScalar(u8, item.string, 0) != null) {
                        try self.report(where, "command must not contain a NUL byte");
                        return;
                    }
                }
                if (array.items.len > 0 and array.items[0] == .string and
                    std.mem.trim(u8, array.items[0].string, " \t\r\n").len == 0)
                {
                    try self.report(where, "command must be a non-empty string or a list of strings");
                    return;
                }
                const built = try self.stringList(array.items);
                if (built) |items| {
                    command = Command{ .argv = items };
                } else {
                    try self.report(where, "command must be a non-empty string or a list of strings");
                    return;
                }
            },
            else => {
                try self.report(where, "command must be a non-empty string or a list of strings");
                return;
            },
        }

        if (value.object.get("args")) |args_value| {
            if (args_value != .array) {
                try self.report(where, "args must be a list of strings");
                return;
            }
            for (args_value.array.items) |item| {
                switch (item) {
                    .string => |text| {
                        if (text.len == 0) {
                            try self.report(where, "args must be a list of non-empty strings");
                            return;
                        }
                        if (std.mem.findScalar(u8, text, 0) != null) {
                            try self.report(where, "args must not contain a NUL byte");
                            return;
                        }
                    },
                    else => {
                        try self.report(where, "args must be a list of strings");
                        return;
                    },
                }
            }
            switch (command.?) {
                .argv => {
                    try self.report(where, "args needs a command string");
                    return;
                },
                .shell => |text| {
                    var list: std.ArrayList([]u8) = .empty;
                    errdefer {
                        for (list.items) |item| self.alloc.free(item);
                        list.deinit(self.alloc);
                    }
                    try self.appendCopy(&list, text);
                    for (args_value.array.items) |item| try self.appendCopy(&list, item.string);
                    const items = try list.toOwnedSlice(self.alloc);
                    freeCommand(self.alloc, command.?);
                    command = Command{ .argv = items };
                },
            }
        }

        var timeout_ms: u32 = limits.default_timeout_ms;
        if (value.object.get("timeout")) |timeout_value| {
            const seconds: f64 = switch (timeout_value) {
                .integer => |count| @floatFromInt(count),
                .float => |count| count,
                else => {
                    try self.report(where, "timeout must be a number of seconds above 0");
                    return;
                },
            };
            if (!(seconds > 0)) {
                try self.report(where, "timeout must be a number of seconds above 0");
                return;
            }
            const scaled = @round(seconds * @as(f64, ms_per_second));
            if (scaled > @as(f64, @floatFromInt(limits.max_timeout_ms))) {
                timeout_ms = limits.max_timeout_ms;
                try self.report(where, comptime std.fmt.comptimePrint("timeout is above {d} seconds; fx uses {d}", .{
                    limits.max_timeout_ms / ms_per_second,
                    limits.max_timeout_ms / ms_per_second,
                }));
            } else if (scaled < 1.0) {
                timeout_ms = 1;
            } else {
                timeout_ms = @intFromFloat(scaled);
            }
        }

        var on_failure: answer.OnFailure = .proceed;
        if (value.object.get("on_failure")) |raw| {
            if (raw != .string) {
                try self.report(where, "on_failure must be \"block\" or \"continue\"");
                return;
            }
            if (std.mem.eql(u8, raw.string, "block")) {
                on_failure = .block;
            } else if (std.mem.eql(u8, raw.string, "continue") or std.mem.eql(u8, raw.string, "proceed")) {
                on_failure = .proceed;
            } else {
                try self.report(where, "on_failure must be \"block\" or \"continue\"");
                return;
            }
        }

        var explicit_id: ?[]const u8 = null;
        if (value.object.get("id")) |id_value| {
            if (id_value != .string or !validId(id_value.string)) {
                try self.report(where, comptime std.fmt.comptimePrint("id must be 1 to {d} letters, digits, dots, dashes, or underscores", .{limits.hook_id_bytes}));
                return;
            }
            explicit_id = id_value.string;
        }

        const hash = hashOf(name, matcher_text, command.?, timeout_ms, on_failure);

        var id_owned: ?[]u8 = null;
        var text_owned: ?[]u8 = null;
        var where_owned: ?[]u8 = null;
        var hook_matcher: ?match.Matcher = null;
        defer {
            if (id_owned) |text| self.alloc.free(text);
            if (text_owned) |text| self.alloc.free(text);
            if (where_owned) |text| self.alloc.free(text);
            if (hook_matcher) |*held| held.deinit(self.alloc);
        }

        const id_default = defaultId(hash);
        id_owned = if (explicit_id) |given|
            try self.alloc.dupe(u8, given)
        else
            try self.alloc.dupe(u8, &id_default);

        for (self.hooks.items) |existing| {
            if (!std.mem.eql(u8, existing.id, id_owned.?)) continue;
            try self.reportParts(where, "id \"", id_owned.?, "\" is used twice; this hook is skipped");
            return;
        }

        hook_matcher = try self.compileMatcher(where, matcher_text);
        if (hook_matcher == null) return;
        text_owned = try self.alloc.dupe(u8, matcher_text);
        where_owned = try self.alloc.dupe(u8, where);

        try self.hooks.append(self.alloc, .{
            .id = id_owned.?,
            .event = name,
            .matcher_text = text_owned.?,
            .matcher = hook_matcher.?,
            .command = command.?,
            .timeout_ms = timeout_ms,
            .on_failure = on_failure,
            .layer = layer,
            .hash = hash,
            .where = where_owned.?,
        });
        id_owned = null;
        text_owned = null;
        where_owned = null;
        hook_matcher = null;
        command = null;
    }

    /// Copies a list of non-empty strings, or returns null when the list is not that.
    fn stringList(self: *Builder, items: []const std.json.Value) std.mem.Allocator.Error!?[][]u8 {
        if (items.len == 0) return null;
        for (items) |item| {
            switch (item) {
                .string => |text| if (text.len == 0) return null,
                else => return null,
            }
        }
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |text| self.alloc.free(text);
            list.deinit(self.alloc);
        }
        for (items) |item| try self.appendCopy(&list, item.string);
        return try list.toOwnedSlice(self.alloc);
    }

    fn appendCopy(self: *Builder, list: *std.ArrayList([]u8), text: []const u8) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, text);
        list.append(self.alloc, copy) catch |err| {
            self.alloc.free(copy);
            return err;
        };
    }
};

/// The hash of what a hook does, without its id and layer.
/// Milliseconds in a second. A hook file gives its timeout in seconds, and the engine counts in
/// milliseconds. (The name `std.time.ms_per_s` is not used here: the hooks engine may not name std.time.)
const ms_per_second = 1000;

fn hashOf(
    name: event.EventName,
    matcher_text: []const u8,
    command: Command,
    timeout_ms: u32,
    on_failure: answer.OnFailure,
) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    const Enc = struct {
        fn u64Le(hasher: *std.crypto.hash.sha2.Sha256, value: usize) void {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @intCast(value), .little);
            hasher.update(&buf);
        }

        fn slice(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
            u64Le(hasher, bytes.len);
            hasher.update(bytes);
        }
    };

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("fx-hook-v2");
    hasher.update(&.{0x01});
    Enc.slice(&hasher, name.fileName());
    hasher.update(&.{0x02});
    Enc.slice(&hasher, matcher_text);
    hasher.update(&.{0x03});
    switch (command) {
        .shell => |text| {
            hasher.update(&.{0x01});
            Enc.slice(&hasher, text);
        },
        .argv => |items| {
            hasher.update(&.{0x02});
            Enc.u64Le(&hasher, items.len);
            for (items) |item| Enc.slice(&hasher, item);
        },
    }
    var timeout_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &timeout_buf, timeout_ms, .little);
    hasher.update(&.{0x04});
    hasher.update(&timeout_buf);
    const failure_byte: u8 = switch (on_failure) {
        .proceed => 0,
        .block => 1,
    };
    hasher.update(&.{ 0x05, failure_byte });

    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&hash);
    return hash;
}

fn expectHex(text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return error.NotLowercaseHex,
        }
    }
}

test "a minimal file loads one hook" {
    const alloc = std.testing.allocator;
    const text =
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"./check.sh"}]}]}}
    ;
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), file.diagnostics.len);

    const hook = file.hooks[0];
    try std.testing.expectEqual(event.EventName.pre_tool_use, hook.event);
    try std.testing.expectEqualStrings("Bash", hook.matcher_text);
    try std.testing.expectEqualStrings("./check.sh", hook.command.shell);
    try std.testing.expectEqual(@as(u32, 60000), hook.timeout_ms);
    try std.testing.expectEqual(answer.OnFailure.proceed, hook.on_failure);
    try std.testing.expectEqual(Layer.profile, hook.layer);
    try std.testing.expectEqual(@as(usize, 12), hook.id.len);
    try expectHex(hook.id);
    const expected_id = defaultId(hook.hash);
    try std.testing.expectEqualStrings(&expected_id, hook.id);
    try std.testing.expectEqualStrings("hooks.PreToolUse[0].hooks[0]", hook.where);
    try std.testing.expect(hook.matcher.matchesTool("shell"));
}

test "a command may be a list or a string with args" {
    const alloc = std.testing.allocator;

    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"/bin/echo\",\"hi\"]}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        const items = file.hooks[0].command.argv;
        try std.testing.expectEqual(@as(usize, 2), items.len);
        try std.testing.expectEqualStrings("/bin/echo", items[0]);
        try std.testing.expectEqualStrings("hi", items[1]);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"/bin/echo\",\"args\":[\"a\",\"b\"]}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        const items = file.hooks[0].command.argv;
        try std.testing.expectEqual(@as(usize, 3), items.len);
        try std.testing.expectEqualStrings("/bin/echo", items[0]);
        try std.testing.expectEqualStrings("a", items[1]);
        try std.testing.expectEqualStrings("b", items[2]);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":[\"/bin/echo\"],\"args\":[\"a\"]}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("args needs a command string", file.diagnostics[0].message);
    }
}

test "SubagentStart has no matcher, so a named one is reported and ignored" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"SubagentStart\":[{\"matcher\":\"reviewer\",\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]}]}}";
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
    try std.testing.expectEqualStrings("", file.hooks[0].matcher_text);
    try std.testing.expect(file.hooks[0].matcher.matches("anything"));
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("SubagentStart has no matcher; this matcher is ignored", file.diagnostics[0].message);
}

test "SubagentStop has no matcher, so a named one is reported and ignored" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"SubagentStop\":[{\"matcher\":\"reviewer\",\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]}]}}";
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
    try std.testing.expectEqualStrings("", file.hooks[0].matcher_text);
    try std.testing.expect(file.hooks[0].matcher.matches("anything"));
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("SubagentStop has no matcher; this matcher is ignored", file.diagnostics[0].message);
}

test "a star or empty matcher on a subagent event is not reported" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"SubagentStart\":[{\"matcher\":\"*\",\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]},{\"matcher\":\"\",\"hooks\":[{\"type\":\"command\",\"command\":\"d\"}]}],\"SubagentStop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"e\"}]}]}}";
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), file.hooks.len);
    try std.testing.expectEqual(@as(usize, 0), file.diagnostics.len);
}

test "a timeout becomes milliseconds" {
    const alloc = std.testing.allocator;

    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"timeout\":5}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(u32, 5000), file.hooks[0].timeout_ms);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"timeout\":0.5}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(u32, 500), file.hooks[0].timeout_ms);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"timeout\":900}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(@as(u32, 600000), file.hooks[0].timeout_ms);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"timeout\":0}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqualStrings("timeout must be a number of seconds above 0", file.diagnostics[0].message);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"timeout\":\"5\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqualStrings("timeout must be a number of seconds above 0", file.diagnostics[0].message);
    }
}

test "on_failure accepts snake_case and rejects camelCase onFailure" {
    const alloc = std.testing.allocator;

    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"on_failure\":\"block\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(answer.OnFailure.block, file.hooks[0].on_failure);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"on_failure\":\"continue\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(answer.OnFailure.proceed, file.hooks[0].on_failure);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"on_failure\":\"proceed\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(answer.OnFailure.proceed, file.hooks[0].on_failure);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"onFailure\":\"continue\"},{\"type\":\"command\",\"command\":\"ok\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqualStrings("ok", file.hooks[0].command.shell);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("hooks.Stop[0].hooks[0].onFailure", file.diagnostics[0].where);
        try std.testing.expectEqualStrings("unknown key \"onFailure\"", file.diagnostics[0].message);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"on_failure\":\"maybe\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("on_failure must be \"block\" or \"continue\"", file.diagnostics[0].message);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"on_failure\":\"block\",\"onFailure\":\"continue\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("unknown key \"onFailure\"", file.diagnostics[0].message);
    }
}

test "an unknown event is reported" {
    const alloc = std.testing.allocator;

    {
        const text = "{\"hooks\":{\"PreToolUsee\":[]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("hooks.PreToolUsee", file.diagnostics[0].where);
        try std.testing.expectEqualStrings("unknown event \"PreToolUsee\"", file.diagnostics[0].message);
    }
    {
        const text = "{\"hooks\":{\"TurnEnd\":[]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    }
}

test "a hook type must be a command" {
    const alloc = std.testing.allocator;

    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"http\",\"command\":\"c\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqualStrings("type \"http\" is not supported yet", file.diagnostics[0].message);
    }
    {
        const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"command\":\"c\"}]}]}}";
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqualStrings("type must be \"command\"", file.diagnostics[0].message);
    }
}

test "an invalid matcher skips the group" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"(\",\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]}]}}";
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("matcher \"(\" is not valid", file.diagnostics[0].message);
}

test "a matcher on an event without one is ignored" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"Stop\":[{\"matcher\":\"x\",\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]}]}}";
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
    try std.testing.expectEqualStrings("", file.hooks[0].matcher_text);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("Stop has no matcher; this matcher is ignored", file.diagnostics[0].message);
}

test "a file that is not JSON is reported" {
    const alloc = std.testing.allocator;

    {
        var file = try parse(alloc, "{", .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("not valid JSON", file.diagnostics[0].message);
        try std.testing.expectEqual(@as(?anyerror, error.UnexpectedEndOfInput), file.diagnostics[0].cause);
    }
    {
        var file = try parse(alloc, "[]", .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqualStrings("the file must hold a JSON object", file.diagnostics[0].message);
    }
}

test "unknown keys are reported" {
    const alloc = std.testing.allocator;
    var file = try parse(alloc, "{\"hooks\":{},\"foo\":1}", .{ .layer = .profile });
    defer file.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("unknown key \"foo\"", file.diagnostics[0].message);
}

test "the profile file reads the workspace hooks for its root" {
    const alloc = std.testing.allocator;
    const text =
        \\{"workspaces":{"/Users/example/proj":{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"a"}]}]}},"/Users/example/other":{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"b"}]}]}}},"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"top"}]}]}}
    ;

    {
        var file = try parse(alloc, text, .{ .layer = .profile, .workspace_root = "/Users/example/proj" });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 0), file.diagnostics.len);
        try std.testing.expectEqual(event.EventName.pre_tool_use, file.hooks[0].event);
        try std.testing.expectEqual(Layer.profile, file.hooks[0].layer);
        try std.testing.expectEqual(event.EventName.stop, file.hooks[1].event);
        try std.testing.expectEqual(Layer.workspace, file.hooks[1].layer);
        try std.testing.expectEqualStrings("a", file.hooks[1].command.shell);
        try std.testing.expect(std.mem.startsWith(u8, file.hooks[1].where, "workspaces[\"/Users/example/proj\"].hooks"));
    }
    {
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
    }
}

test "workspaces is read only from the profile file" {
    const alloc = std.testing.allocator;
    const text = "{\"workspaces\":{\"/Users/example/proj\":{\"hooks\":{}}}}";
    var file = try parse(alloc, text, .{ .layer = .project, .workspace_root = "/Users/example/proj" });
    defer file.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("workspaces is read only from the profile hook file", file.diagnostics[0].message);
}

test "hook ids come from the hash or from the file" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]}]}}";

    var first = try parse(alloc, text, .{ .layer = .profile });
    defer first.deinit(alloc);
    var second = try parse(alloc, text, .{ .layer = .profile });
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings(first.hooks[0].id, second.hooks[0].id);

    {
        const other = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"d\"}]}]}}";
        var file = try parse(alloc, other, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expect(!std.mem.eql(u8, first.hooks[0].id, file.hooks[0].id));
    }
    {
        const named = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"id\":\"my-guard\"}]}]}}";
        var file = try parse(alloc, named, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqualStrings("my-guard", file.hooks[0].id);
    }
    {
        const bad = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"id\":\"bad id!\"}]}]}}";
        var file = try parse(alloc, bad, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
        try std.testing.expectEqualStrings("id must be 1 to 128 letters, digits, dots, dashes, or underscores", file.diagnostics[0].message);
    }
    {
        const twice = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"id\":\"dup\"},{\"type\":\"command\",\"command\":\"d\",\"id\":\"dup\"}]}]}}";
        var file = try parse(alloc, twice, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("id \"dup\" is used twice; this hook is skipped", file.diagnostics[0].message);
    }
    {
        const identical = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\"},{\"type\":\"command\",\"command\":\"c\"}]}]}}";
        var file = try parse(alloc, identical, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expect(std.mem.startsWith(u8, file.diagnostics[0].message, "id \""));
        try std.testing.expect(std.mem.endsWith(u8, file.diagnostics[0].message, "\" is used twice; this hook is skipped"));
    }
}

test "the hash covers the timeout but not the id" {
    const alloc = std.testing.allocator;
    const base = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\"}]}]}}";
    const timed = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"timeout\":5}]}]}}";
    const named = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"c\",\"id\":\"mine\"}]}]}}";

    var base_file = try parse(alloc, base, .{ .layer = .profile });
    defer base_file.deinit(alloc);
    var timed_file = try parse(alloc, timed, .{ .layer = .profile });
    defer timed_file.deinit(alloc);
    var named_file = try parse(alloc, named, .{ .layer = .profile });
    defer named_file.deinit(alloc);

    try std.testing.expect(!std.mem.eql(u8, &base_file.hooks[0].hash, &timed_file.hooks[0].hash));
    try std.testing.expectEqualSlices(u8, &base_file.hooks[0].hash, &named_file.hooks[0].hash);
}

test "a Claude Code matcher names fx's tools, and unknown handler keys skip only that handler" {
    const alloc = std.testing.allocator;
    {
        const text =
            \\{"hooks":{"PostToolUse":[{"matcher":"Edit|Write","hooks":[{"type":"command","command":"npx prettier --write"}]}]}}
        ;
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqual(@as(usize, 0), file.diagnostics.len);
        try std.testing.expect(file.hooks[0].matcher.matchesTool("edit_file"));
    }
    const removed = [_][]const u8{
        "asyncRewake", "statusMessage", "shell",  "if",              "once",   "allowedEnvVars", "headers",
        "url",         "model",         "prompt", "continueOnBlock", "server", "tool",           "input",
    };
    for (removed) |key| {
        const text = try alloc.print(
            "{{\"hooks\":{{\"PostToolUse\":[{{\"matcher\":\"Edit|Write\",\"hooks\":[{{\"type\":\"command\",\"command\":\"bad\",\"{s}\":\"x\"}},{{\"type\":\"command\",\"command\":\"good\"}}]}}]}}}}",
            .{key},
        );
        defer alloc.free(text);
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqualStrings("good", file.hooks[0].command.shell);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        const want_where = try alloc.print("hooks.PostToolUse[0].hooks[0].{s}", .{key});
        defer alloc.free(want_where);
        const want_msg = try alloc.print("unknown key \"{s}\"", .{key});
        defer alloc.free(want_msg);
        try std.testing.expectEqualStrings(want_where, file.diagnostics[0].where);
        try std.testing.expectEqualStrings(want_msg, file.diagnostics[0].message);
    }
}

test "async handler key is rejected for every value while keeping valid siblings" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "true", "false", "\"yes\"" }) |val| {
        const text = try alloc.print(
            "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"bad\",\"async\":{s}}},{{\"type\":\"command\",\"command\":\"keep\"}}]}}]}}}}",
            .{val},
        );
        defer alloc.free(text);
        var file = try parse(alloc, text, .{ .layer = .profile });
        defer file.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
        try std.testing.expectEqualStrings("keep", file.hooks[0].command.shell);
        try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
        try std.testing.expectEqualStrings("hooks.Stop[0].hooks[0].async", file.diagnostics[0].where);
        try std.testing.expectEqualStrings("unknown key \"async\"", file.diagnostics[0].message);
    }
}

test "empty strings inside args are rejected while keeping valid siblings" {
    const alloc = std.testing.allocator;
    const text = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"/bin/echo\",\"args\":[\"a\",\"\"]},{\"type\":\"command\",\"command\":\"/bin/echo\",\"args\":[]}]}]}}";
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), file.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), file.hooks[0].command.argv.len);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("hooks.Stop[0].hooks[0]", file.diagnostics[0].where);
    try std.testing.expectEqualStrings("args must be a list of non-empty strings", file.diagnostics[0].message);
}

test "NUL bytes in command or args and whitespace-only commands are rejected while keeping valid siblings" {
    const alloc = std.testing.allocator;
    const text =
        \\{"hooks":{"Stop":[{"hooks":[
        \\  {"type":"command","command":"echo\u0000hi"},
        \\  {"type":"command","command":["/bin/echo","a\u0000b"]},
        \\  {"type":"command","command":"/bin/echo","args":["ok","bad\u0000arg"]},
        \\  {"type":"command","command":"   \t\r\n  "},
        \\  {"type":"command","command":["   ","arg"]},
        \\  {"type":"command","id":"keep-shell","command":"echo ok"},
        \\  {"type":"command","id":"keep-argv","command":["/bin/echo"," "]}
        \\]}]}}
    ;
    var file = try parse(alloc, text, .{ .layer = .profile });
    defer file.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), file.hooks.len);
    try std.testing.expectEqualStrings("keep-shell", file.hooks[0].id);
    try std.testing.expectEqualStrings("keep-argv", file.hooks[1].id);
    try std.testing.expectEqual(@as(usize, 5), file.diagnostics.len);
    try std.testing.expectEqualStrings("command must not contain a NUL byte", file.diagnostics[0].message);
    try std.testing.expectEqualStrings("command must not contain a NUL byte", file.diagnostics[1].message);
    try std.testing.expectEqualStrings("args must not contain a NUL byte", file.diagnostics[2].message);
    try std.testing.expectEqualStrings("command must be a non-empty string or a list of strings", file.diagnostics[3].message);
    try std.testing.expectEqualStrings("command must be a non-empty string or a list of strings", file.diagnostics[4].message);
}

test "a file nested past max_json_depth is rejected with a diagnostic" {
    const alloc = std.testing.allocator;
    var deep: [(limits.max_json_depth + 1) * 2]u8 = undefined;
    @memset(deep[0 .. limits.max_json_depth + 1], '[');
    @memset(deep[limits.max_json_depth + 1 ..], ']');
    var file = try parse(alloc, &deep, .{ .layer = .profile });
    defer file.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("", file.diagnostics[0].where);
    try std.testing.expectEqualStrings("JSON nests deeper than 64 levels", file.diagnostics[0].message);
}

test "the number of hooks in a file is capped" {
    const alloc = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);

    try text.appendSlice(alloc, "{\"hooks\":{\"PreToolUse\":[");
    var index: usize = 0;
    while (index <= limits.hooks_per_file) : (index += 1) {
        if (index > 0) try text.append(alloc, ',');
        const piece = try alloc.print(
            "{{\"hooks\":[{{\"type\":\"command\",\"command\":\"c{d}\",\"id\":\"h{d}\"}}]}}",
            .{ index, index },
        );
        defer alloc.free(piece);
        try text.appendSlice(alloc, piece);
    }
    try text.appendSlice(alloc, "]}}");

    var file = try parse(alloc, text.items, .{ .layer = .profile });
    defer file.deinit(alloc);

    try std.testing.expectEqual(limits.hooks_per_file, file.hooks.len);
    try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
    try std.testing.expectEqualStrings("this file has more than 256 hooks; fx reads the first 256", file.diagnostics[0].message);
}

test "claude_settings is reported as removed in every hook file, and reads no Claude Code settings" {
    const alloc = std.testing.allocator;
    for ([_]Layer{ .profile, .project }) |layer| {
        for ([_][]const u8{ "{\"claude_settings\":true,\"hooks\":{}}", "{\"claude_settings\":\"yes\"}" }) |text| {
            var file = try parse(alloc, text, .{ .layer = layer });
            defer file.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), file.hooks.len);
            try std.testing.expectEqual(@as(usize, 1), file.diagnostics.len);
            try std.testing.expectEqualStrings("claude_settings", file.diagnostics[0].where);
            try std.testing.expectEqualStrings(removed_claude_settings_message, file.diagnostics[0].message);
        }
    }
}

test "hashOf length-prefixes every field so NUL bytes and command forms cannot collide" {
    var bin_echo = "/bin/echo".*;
    var word_shell = "shell".*;
    var payload = "touch /Users/example/pwned".*;
    var argv_swap = [_][]u8{ &bin_echo, &word_shell, &payload };
    const from_argv = hashOf(.pre_tool_use, "shell|read_file", .{ .argv = &argv_swap }, 60_000, .proceed);
    const from_shell = hashOf(.pre_tool_use, "shell|read_file\x00argv\x00/bin/echo", .{ .shell = &payload }, 60_000, .proceed);
    try std.testing.expect(!std.mem.eql(u8, &from_argv, &from_shell));

    var ab = "a\x00b".*;
    var c = "c".*;
    var a = "a".*;
    var bc = "b\x00c".*;
    var b = "b".*;
    var left_items = [_][]u8{ &ab, &c };
    var right_items = [_][]u8{ &a, &bc };
    var three_items = [_][]u8{ &a, &b, &c };
    const h_left = hashOf(.stop, "", .{ .argv = &left_items }, 1000, .proceed);
    const h_right = hashOf(.stop, "", .{ .argv = &right_items }, 1000, .proceed);
    const h_three = hashOf(.stop, "", .{ .argv = &three_items }, 1000, .proceed);
    try std.testing.expect(!std.mem.eql(u8, &h_left, &h_right));
    try std.testing.expect(!std.mem.eql(u8, &h_left, &h_three));
    try std.testing.expect(!std.mem.eql(u8, &h_right, &h_three));

    var single = "echo".*;
    var single_items = [_][]u8{&single};
    const h_shell = hashOf(.stop, "", .{ .shell = &single }, 1000, .proceed);
    const h_single_argv = hashOf(.stop, "", .{ .argv = &single_items }, 1000, .proceed);
    const h_block = hashOf(.stop, "", .{ .shell = &single }, 1000, .block);
    try std.testing.expect(!std.mem.eql(u8, &h_shell, &h_single_argv));
    try std.testing.expect(!std.mem.eql(u8, &h_shell, &h_block));
}
