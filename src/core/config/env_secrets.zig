//! The person's rule for secrets in the environment of the programs fx
//! starts: the profile's `env_secrets` group, `env_secrets.remove` and
//! `env_secrets.keep`, and its `FX_ENV_SECRETS_REMOVE` and
//! `FX_ENV_SECRETS_KEEP` overrides. `resolve` decides the rule from those
//! texts and is pure; `current` gives the rule of this process to every
//! place that starts a program, which hands it to `child_env`.
//!
//! The rule is one per process: it lives at the top of the profile, never in
//! a workspace entry or a project `.fx.json`, so an ACP server with sessions
//! in several folders gives each the same rule, and a repository cannot turn
//! it off. A group or override that is present and bad fails closed: fx
//! removes secrets and keeps no names of the person's until it is fixed, and
//! startup and `fx doctor` name the problem. A settings file the config
//! cannot use, such as one too big, leaves the rule at its default, as it
//! leaves every other setting, and startup names the file.

const std = @import("std");
const builtin = @import("builtin");
const child_env = @import("../child_env/child_env.zig");
const io_mod = @import("../shared/io.zig");
const config_runtime = @import("config_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const key = "env_secrets";
pub const remove_key = "env_secrets.remove";
pub const keep_key = "env_secrets.keep";
pub const remove_variable = "FX_ENV_SECRETS_REMOVE";
pub const keep_variable = "FX_ENV_SECRETS_KEEP";

/// `FX_ENV_SECRETS_REMOVE`, trimmed, or null when unset or blank. Every
/// reader of the variable goes through it.
pub fn removeOverrideText() ?[]const u8 {
    return io_mod.envOverrideText("FX_ENV_SECRETS_REMOVE");
}

/// `FX_ENV_SECRETS_KEEP`, trimmed, or null when unset or blank. Every reader
/// of the variable goes through it.
pub fn keepOverrideText() ?[]const u8 {
    return io_mod.envOverrideText("FX_ENV_SECRETS_KEEP");
}

/// What a failed command helper adds when the rule took variables from it.
pub const helper_hint = "env_secrets.remove is on, so a variable the helper needs may be missing; add its name to env_secrets.keep";

/// The most names `env_secrets.keep` or `FX_ENV_SECRETS_KEEP` may hold.
pub const max_keep = 64;
/// The longest variable name a keep entry may be.
pub const max_name_bytes = 128;

/// What `FX_ENV_SECRETS_KEEP` takes, for the message that refuses it.
pub const keep_list_rule = std.fmt.comptimePrint(
    "variable names joined by commas (letters, digits, and _, not starting with a digit), at most {d}",
    .{max_keep},
);

/// The profile's `env_secrets` group as the file sets it. Names borrow from
/// the parsed JSON.
pub const Setting = struct {
    remove: ?bool = null,
    keep: ?[]const []const u8 = null,
};

pub const SettingError = error{
    /// `env_secrets` is not an object.
    InvalidEnvSecretsType,
    /// `env_secrets.remove` is not true or false.
    InvalidEnvSecretsRemoveType,
    /// `env_secrets.keep` is not a list of variable names, or is too long.
    InvalidEnvSecretsKeepValue,
    /// `env_secrets` holds a key other than `remove` and `keep`.
    UnknownEnvSecretsKey,
};

/// Whether `name` is a variable name a keep entry may hold: 1 to
/// `max_name_bytes` ASCII letters, digits, and `_`, not starting with a digit.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (std.ascii.isDigit(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

/// Reads the `env_secrets` value of a settings file. Pure; `arena` holds the
/// list of names, which borrow from `value`.
pub fn parseSetting(arena: Allocator, value: std.json.Value) (SettingError || Allocator.Error)!Setting {
    if (value != .object) return error.InvalidEnvSecretsType;
    var setting: Setting = .{};
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const child = entry.value_ptr.*;
        if (std.mem.eql(u8, name, "remove")) {
            if (child != .bool) return error.InvalidEnvSecretsRemoveType;
            setting.remove = child.bool;
        } else if (std.mem.eql(u8, name, "keep")) {
            if (child != .array or child.array.items.len > max_keep) return error.InvalidEnvSecretsKeepValue;
            const names = try arena.alloc([]const u8, child.array.items.len);
            for (child.array.items, names) |item, *slot| {
                if (item != .string or !validName(item.string)) return error.InvalidEnvSecretsKeepValue;
                slot.* = item.string;
            }
            setting.keep = names;
        } else return error.UnknownEnvSecretsKey;
    }
    return setting;
}

/// `FX_ENV_SECRETS_KEEP`'s names: split at commas, each trimmed, empty ones
/// skipped. Null when one is not a variable name or there are too many.
/// Pure; the names borrow from `text`.
pub fn parseKeepList(arena: Allocator, text: []const u8) Allocator.Error!?[]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " \t\r\n");
        if (name.len == 0) continue;
        if (!validName(name) or names.items.len == max_keep) return null;
        try names.append(arena, name);
    }
    return try names.toOwnedSlice(arena);
}

/// Where a part of the rule came from, as `fx status` names it.
pub const Origin = enum {
    default,
    settings,
    env,

    /// The origin as `fx status` shows it, for the part `variable` overrides.
    pub fn label(self: Origin, comptime variable: []const u8) []const u8 {
        return switch (self) {
            .default => "default",
            .settings => "settings",
            .env => "env:" ++ variable,
        };
    }
};

/// A value fx could not read, which makes the rule fail closed.
pub const Problem = enum {
    /// The settings file's `env_secrets` is not what fx takes.
    invalid_setting,
    /// `FX_ENV_SECRETS_REMOVE` is not a boolean word.
    invalid_remove_override,
    /// `FX_ENV_SECRETS_KEEP` is not a list of variable names.
    invalid_keep_override,
};

/// The rule of a process, and where each part came from. Names borrow from
/// the texts `resolve` read.
pub const Resolved = struct {
    remove: bool = false,
    keep: []const []const u8 = &.{},
    remove_origin: Origin = .default,
    keep_origin: Origin = .default,
    problem: ?Problem = null,

    pub fn secrets(self: Resolved) child_env.Secrets {
        return .{ .remove = self.remove, .keep = self.keep, .looks_secret = text_utils.hasSecretValue };
    }
};

/// The settings file's group, read or not: absent, a value fx takes, or one
/// it refuses.
pub const SettingInput = union(enum) {
    absent,
    value: Setting,
    invalid,
};

/// The rule from the settings file's group and the two variables' trimmed
/// texts (null when unset or blank). A variable beats the file. A value fx
/// cannot read turns removal on and keeps none of the person's names. Pure.
pub fn resolve(arena: Allocator, setting: SettingInput, remove_text: ?[]const u8, keep_text: ?[]const u8) Allocator.Error!Resolved {
    var resolved: Resolved = .{};
    switch (setting) {
        .absent => {},
        .value => |value| {
            if (value.remove) |remove| {
                resolved.remove = remove;
                resolved.remove_origin = .settings;
            }
            if (value.keep) |keep| {
                resolved.keep = keep;
                resolved.keep_origin = .settings;
            }
        },
        .invalid => {
            resolved.remove = true;
            resolved.remove_origin = .settings;
            resolved.keep_origin = .settings;
            resolved.problem = .invalid_setting;
        },
    }
    if (remove_text) |text| {
        resolved.remove_origin = .env;
        if (types.parseEnvBool(text)) |remove| {
            resolved.remove = remove;
        } else {
            resolved.remove = true;
            resolved.problem = .invalid_remove_override;
        }
    }
    if (keep_text) |text| {
        resolved.keep_origin = .env;
        if (try parseKeepList(arena, text)) |names| {
            resolved.keep = names;
        } else {
            resolved.keep = &.{};
            resolved.problem = resolved.problem orelse .invalid_keep_override;
        }
    }
    return resolved;
}

/// The settings group of a parsed settings file. Pure.
pub fn settingOf(arena: Allocator, root: std.json.Value) Allocator.Error!SettingInput {
    if (root != .object) return .absent;
    const value = root.object.get(key) orelse return .absent;
    const setting = parseSetting(arena, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .invalid,
    };
    return .{ .value = setting };
}

/// What the rule does to one environment, for `fx status`, `/status`, and
/// `fx doctor`. Only names, sorted; never a value. Slices live in the arena
/// `report` took.
pub const Report = struct {
    resolved: Resolved,
    /// The names the rule removes from every program now.
    removed: []const []const u8 = &.{},
    /// The names fx always passes on that the environment holds.
    kept_by_fx: []const []const u8 = &.{},
    /// The names of `keep` that the environment holds and the rule would
    /// otherwise remove.
    kept_by_you: []const []const u8 = &.{},
    /// With the rule off, the names it would remove: they pass on today.
    would_remove: []const []const u8 = &.{},
    /// The names of `keep` the rule would not remove anyway.
    keep_unneeded: []const []const u8 = &.{},
};

/// The report of `resolved` over `environment`. Pure.
pub fn report(arena: Allocator, resolved: Resolved, environment: *const std.process.Environ.Map) Allocator.Error!Report {
    var removed: std.ArrayList([]const u8) = .empty;
    var kept_by_fx: std.ArrayList([]const u8) = .empty;
    var kept_by_you: std.ArrayList([]const u8) = .empty;
    var would_remove: std.ArrayList([]const u8) = .empty;
    var on = resolved.secrets();
    on.remove = true;
    var bare = on;
    bare.keep = &.{};
    for (environment.keys(), environment.values()) |name, value| {
        const looks = text_utils.hasSecretValue(value);
        switch (child_env.secretVerdict(on, name, looks)) {
            .pass => {},
            .kept_by_fx => try kept_by_fx.append(arena, name),
            .kept_by_you => if (child_env.secretVerdict(bare, name, looks).removes()) try kept_by_you.append(arena, name),
            .removed_by_name, .removed_by_value => try (if (resolved.remove) &removed else &would_remove).append(arena, name),
        }
    }
    var keep_unneeded: std.ArrayList([]const u8) = .empty;
    for (resolved.keep) |name| {
        const value = environment.get(name);
        const would = child_env.secretVerdict(bare, name, if (value) |text| text_utils.hasSecretValue(text) else false);
        if (value == null or !would.removes()) try keep_unneeded.append(arena, name);
    }
    const lists = [_]*std.ArrayList([]const u8){ &removed, &kept_by_fx, &kept_by_you, &would_remove, &keep_unneeded };
    for (lists) |list| sort_utils.sort([]const u8, list.items, {}, lessThan);
    return .{
        .resolved = resolved,
        .removed = removed.items,
        .kept_by_fx = kept_by_fx.items,
        .kept_by_you = kept_by_you.items,
        .would_remove = would_remove.items,
        .keep_unneeded = keep_unneeded.items,
    };
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// `report` of this process's rule over fx's own environment.
pub fn currentReport(arena: Allocator) !Report {
    var environment = try io_mod.cloneEnvironMap(arena);
    return report(arena, currentResolved(), &environment);
}

/// The rule this process gives every program it starts: `resolve` of the
/// profile's `settings.json` and the two variables, read on first use and
/// kept for the life of the process, as `self_exe.programPath` keeps fx's
/// path. A test build reads neither and gets the rule `setForTest` gave,
/// off by default.
pub fn current() child_env.Secrets {
    return currentResolved().secrets();
}

/// `current` with where each part came from, for `fx status` and `fx doctor`.
pub fn currentResolved() Resolved {
    const io = io_mod.getIo();
    holder.mutex.lockUncancelable(io);
    defer holder.mutex.unlock(io);
    if (builtin.is_test) return holder.test_rule;
    if (!holder.resolved) {
        holder.resolved = true;
        var fixed = std.heap.FixedBufferAllocator.init(&holder.buffer);
        holder.rule = readProcessRule(fixed.allocator()) catch |err| blk: {
            debug_trace.logf("env_secrets", "rule unreadable reason={s}; removing secrets", .{@errorName(err)});
            break :blk .{ .remove = true, .remove_origin = .settings, .problem = .invalid_setting };
        };
        debug_trace.logf("env_secrets", "rule remove={} keep={d} remove_origin={t} keep_origin={t} problem={s}", .{
            holder.rule.remove,
            holder.rule.keep.len,
            holder.rule.remove_origin,
            holder.rule.keep_origin,
            if (holder.rule.problem) |problem| @tagName(problem) else "none",
        });
    }
    return holder.rule;
}

/// Writes one trace line for a program that `path` started, such as
/// `command` or `hook`, when the rule removed or kept anything. Names and
/// values never reach the trace.
pub fn traceRemoved(comptime path: []const u8, counts: child_env.Removed) void {
    if (counts.removed == 0 and counts.kept_by_fx == 0 and counts.kept_by_you == 0) return;
    debug_trace.logf("env_secrets", "path=" ++ path ++ " removed={d} kept_by_fx={d} kept_by_you={d}", .{ counts.removed, counts.kept_by_fx, counts.kept_by_you });
}

/// Gives tests a rule; only test builds read it.
pub fn setForTest(rule: Resolved) void {
    if (!builtin.is_test) @compileError("setForTest is for tests");
    const io = io_mod.getIo();
    holder.mutex.lockUncancelable(io);
    defer holder.mutex.unlock(io);
    holder.test_rule = rule;
}

/// The rule, with every name copied into `out`, which outlives the process.
fn readProcessRule(out: Allocator) !Resolved {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const setting = try readProfileSetting(arena);
    const resolved = try resolve(arena, setting, removeOverrideText(), keepOverrideText());
    var copy = resolved;
    const names = try out.alloc([]const u8, resolved.keep.len);
    for (resolved.keep, names) |name, *slot| slot.* = try out.dupe(u8, name);
    copy.keep = names;
    return copy;
}

/// The profile file's group, read by the config's own settings reader
/// (`config_runtime.loadProfileEnvSecrets`); absent when fx has no home.
fn readProfileSetting(arena: Allocator) Allocator.Error!SettingInput {
    const home = io_mod.homeDir() orelse return .absent;
    return config_runtime.loadProfileEnvSecrets(arena, home);
}

/// `current`'s rule, resolved once and then only read. The buffer holds the
/// kept names: at most `max_keep` of at most `max_name_bytes` each, and their slices.
var holder: struct {
    mutex: std.Io.Mutex = .init,
    resolved: bool = false,
    rule: Resolved = .{},
    test_rule: Resolved = .{},
    buffer: [max_keep * (max_name_bytes + @sizeOf([]const u8)) + 64]u8 = undefined,
} = .{};

const testing = std.testing;

fn parseJsonForTest(arena: Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "the settings group takes remove and keep and refuses anything else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const both = try parseSetting(arena, try parseJsonForTest(arena, "{\"remove\":true,\"keep\":[\"STRIPE_SECRET_KEY\",\"_X1\"]}"));
    try testing.expect(both.remove.?);
    try testing.expectEqual(@as(usize, 2), both.keep.?.len);
    try testing.expectEqualStrings("_X1", both.keep.?[1]);
    const empty = try parseSetting(arena, try parseJsonForTest(arena, "{}"));
    try testing.expect(empty.remove == null and empty.keep == null);

    const Bad = struct { json: []const u8, err: SettingError };
    const bad = [_]Bad{
        .{ .json = "true", .err = error.InvalidEnvSecretsType },
        .{ .json = "[]", .err = error.InvalidEnvSecretsType },
        .{ .json = "{\"remove\":\"true\"}", .err = error.InvalidEnvSecretsRemoveType },
        .{ .json = "{\"remove\":1}", .err = error.InvalidEnvSecretsRemoveType },
        .{ .json = "{\"keep\":\"A\"}", .err = error.InvalidEnvSecretsKeepValue },
        .{ .json = "{\"keep\":[1]}", .err = error.InvalidEnvSecretsKeepValue },
        .{ .json = "{\"keep\":[\"A B\"]}", .err = error.InvalidEnvSecretsKeepValue },
        .{ .json = "{\"keep\":[\"1A\"]}", .err = error.InvalidEnvSecretsKeepValue },
        .{ .json = "{\"keep\":[\"\"]}", .err = error.InvalidEnvSecretsKeepValue },
        .{ .json = "{\"remov\":true}", .err = error.UnknownEnvSecretsKey },
    };
    for (bad) |case| {
        errdefer std.debug.print("json {s}\n", .{case.json});
        try testing.expectError(case.err, parseSetting(arena, try parseJsonForTest(arena, case.json)));
    }
    var too_many: std.ArrayList(u8) = .empty;
    try too_many.appendSlice(arena, "{\"keep\":[");
    for (0..max_keep + 1) |index| try too_many.print(arena, "{s}\"N{d}\"", .{ if (index == 0) "" else ",", index });
    try too_many.appendSlice(arena, "]}");
    try testing.expectError(error.InvalidEnvSecretsKeepValue, parseSetting(arena, try parseJsonForTest(arena, too_many.items)));
}

test "a variable name is letters, digits, and _, not starting with a digit" {
    for ([_][]const u8{ "A", "_", "OPENAI_API_KEY", "lower_case", "X9" }) |name| try testing.expect(validName(name));
    for ([_][]const u8{ "", "9X", "A-B", "A B", "A=B", "caf\u{e9}", "A\n" }) |name| try testing.expect(!validName(name));
    try testing.expect(validName(text_utils.repeat("A", max_name_bytes)));
    try testing.expect(!validName(text_utils.repeat("A", max_name_bytes + 1)));
}

test "FX_ENV_SECRETS_KEEP splits at commas, trims, skips empty entries, and refuses a bad name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = (try parseKeepList(arena, " A ,, B_2 ,")).?;
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("A", names[0]);
    try testing.expectEqualStrings("B_2", names[1]);
    try testing.expectEqual(@as(usize, 0), (try parseKeepList(arena, ",")).?.len);
    try testing.expect(try parseKeepList(arena, "A,B C") == null);
    try testing.expect(try parseKeepList(arena, "A;B") == null);
}

const env_secrets_keep_buffer_bytes = 4096;

fn fuzzKeepList(_: void, smith: *testing.Smith) !void {
    var buffer: [env_secrets_keep_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const text = buffer[0..len];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Refused exactly when a trimmed entry is not a name or there are too many.
    var entries: usize = 0;
    var all_names = true;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        const name = std.mem.trim(u8, part, " \t\r\n");
        if (name.len == 0) continue;
        entries += 1;
        all_names = all_names and validName(name);
    }
    const parsed = try parseKeepList(arena, text);
    try testing.expectEqual(all_names and entries <= max_keep, parsed != null);

    const resolved = try resolve(arena, .absent, null, text);
    try testing.expectEqual(Origin.env, resolved.keep_origin);
    const names = parsed orelse {
        try testing.expectEqual(Problem.invalid_keep_override, resolved.problem.?);
        try testing.expectEqual(@as(usize, 0), resolved.keep.len);
        return;
    };
    try testing.expect(resolved.problem == null);
    try testing.expectEqual(entries, names.len);
    for (names) |name| {
        try testing.expect(validName(name));
        // Each name borrows from the text it came from.
        const start = @intFromPtr(name.ptr) - @intFromPtr(text.ptr);
        try testing.expect(start + name.len <= text.len);
    }

    // What parses writes back the same.
    var joined: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, index| {
        if (index > 0) try joined.append(arena, ',');
        try joined.appendSlice(arena, name);
    }
    const again = (try parseKeepList(arena, joined.items)).?;
    try testing.expectEqual(names.len, again.len);
    for (names, again) |want, got| try testing.expectEqualStrings(want, got);
}

test "FX_ENV_SECRETS_KEEP parses or is refused on fuzzed bytes, and what parses writes back the same" {
    try testing.fuzz({}, fuzzKeepList, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            ",",
            " NPM_TOKEN, ,STRIPE_SECRET_KEY",
            "A,B C",
            "A;B",
            "9X",
            "caf\u{e9}",
            "\tA\r\n,\nB_2 ",
            text_utils.repeat("A,", max_keep),
            text_utils.repeat("A,", max_keep + 1),
            text_utils.repeat("N", max_name_bytes + 1),
        }) ++ @import("fuzz_corpus").env_secrets_keep.*),
    });
}

test "every saved input of the env_secrets_keep fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").env_secrets_keep, env_secrets_keep_buffer_bytes);
}

test "the message that refuses FX_ENV_SECRETS_KEEP names the limit parseKeepList keeps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: std.ArrayList(u8) = .empty;
    for (0..max_keep) |index| try list.print(arena, "{s}N{d}", .{ if (index == 0) "" else ",", index });
    try testing.expectEqual(@as(usize, max_keep), (try parseKeepList(arena, list.items)).?.len);
    try list.appendSlice(arena, ",ONE_MORE");
    try testing.expect(try parseKeepList(arena, list.items) == null);
    const limit = std.fmt.comptimePrint("at most {d}", .{max_keep});
    try testing.expect(std.mem.endsWith(u8, types.RefusedEnvOverride.env_secrets_keep.rule(), limit));
}

test "the rule is off by default, the file sets it, and a variable beats the file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const default = try resolve(arena, .absent, null, null);
    try testing.expect(!default.remove and default.keep.len == 0 and default.problem == null);
    try testing.expectEqual(Origin.default, default.remove_origin);
    try testing.expect(!default.secrets().remove);

    const kept = [_][]const u8{"STRIPE_SECRET_KEY"};
    const file = try resolve(arena, .{ .value = .{ .remove = true, .keep = &kept } }, null, null);
    try testing.expect(file.remove and file.keep.len == 1);
    try testing.expectEqual(Origin.settings, file.remove_origin);
    try testing.expectEqual(Origin.settings, file.keep_origin);

    const env_off = try resolve(arena, .{ .value = .{ .remove = true, .keep = &kept } }, "0", "NPM_TOKEN");
    try testing.expect(!env_off.remove);
    try testing.expectEqual(Origin.env, env_off.remove_origin);
    try testing.expectEqualStrings("NPM_TOKEN", env_off.keep[0]);
    try testing.expectEqual(@as(usize, 1), env_off.keep.len);

    for ([_][]const u8{ "1", "true", "ON", "yes" }) |word| try testing.expect((try resolve(arena, .absent, word, null)).remove);
    for ([_][]const u8{ "0", "false", "Off", "no" }) |word| try testing.expect(!(try resolve(arena, .absent, word, null)).remove);
}

test "a value fx cannot read removes secrets and keeps none of the person's names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad_file = try resolve(arena, .invalid, null, null);
    try testing.expect(bad_file.remove);
    try testing.expectEqual(@as(usize, 0), bad_file.keep.len);
    try testing.expectEqual(Problem.invalid_setting, bad_file.problem.?);

    const bad_remove = try resolve(arena, .absent, "enable", null);
    try testing.expect(bad_remove.remove);
    try testing.expectEqual(Problem.invalid_remove_override, bad_remove.problem.?);

    const kept = [_][]const u8{"STRIPE_SECRET_KEY"};
    const bad_keep = try resolve(arena, .{ .value = .{ .remove = true, .keep = &kept } }, null, "A B");
    try testing.expect(bad_keep.remove);
    try testing.expectEqual(@as(usize, 0), bad_keep.keep.len);
    try testing.expectEqual(Problem.invalid_keep_override, bad_keep.problem.?);

    // A variable that reads well still overrides a file fx refuses.
    const env_over_bad_file = try resolve(arena, .invalid, "0", "A");
    try testing.expect(!env_over_bad_file.remove);
    try testing.expectEqualStrings("A", env_over_bad_file.keep[0]);
}

test "a settings file's group is absent, read, or refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(try settingOf(arena, try parseJsonForTest(arena, "{\"theme\":\"fx\"}")) == .absent);
    try testing.expect(try settingOf(arena, try parseJsonForTest(arena, "[]")) == .absent);
    try testing.expect(try settingOf(arena, try parseJsonForTest(arena, "{\"env_secrets\":3}")) == .invalid);
    const read = try settingOf(arena, try parseJsonForTest(arena, "{\"env_secrets\":{\"remove\":true}}"));
    try testing.expect(read.value.remove.?);
}

test "the process rule's names fit the holder's buffer" {
    var buffer: @TypeOf(holder.buffer) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const out = fixed.allocator();
    const names = try out.alloc([]const u8, max_keep);
    for (names) |*slot| slot.* = try out.dupe(u8, text_utils.repeat("A", max_name_bytes));
}

test "a test build's process rule is the one the test gave" {
    defer setForTest(.{});
    try testing.expect(!current().remove);
    setForTest(.{ .remove = true });
    try testing.expect(current().remove);
    try testing.expect(current().looks_secret("sk-abcdefghijklmnopqrstuvwxyz"));
}

const concurrent_rule_reads = 2000;

fn readRuleOften() void {
    for (0..concurrent_rule_reads) |_| _ = current();
}

// Every place that starts a program reads the rule, from any thread, while a
// test build may set it; `holder.mutex` keeps each read whole. The nightly
// ThreadSanitizer build (`.github/workflows/tsan.yml`) runs this test.
test "the process rule reads whole while another thread sets it" {
    defer setForTest(.{});
    const io = testing.io;
    var readers: std.Io.Group = .init;
    defer readers.cancel(io);
    for (0..4) |_| try readers.concurrent(io, readRuleOften, .{});
    for (0..concurrent_rule_reads) |index| setForTest(.{ .remove = index % 2 == 0, .remove_origin = .env });
    try readers.await(io);
}

test "a report names what the rule removes and keeps, sorted, and never a value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environment = std.process.Environ.Map.init(arena);
    for ([_][2][]const u8{
        .{ "PATH", "/usr/bin" },
        .{ "OPENAI_API_KEY", "x" },
        .{ "DATABASE_URL", "postgres://u:p@h/db" },
        .{ "GH_TOKEN", "ghp_x" },
        .{ "STRIPE_SECRET_KEY", "x" },
        .{ "AWS_ACCESS_KEY_ID", "AKIAIOSFODNN7EXAMPLE" },
    }) |pair| try environment.put(pair[0], pair[1]);
    const keep = [_][]const u8{ "STRIPE_SECRET_KEY", "PATH", "NOT_SET" };

    const on = try report(arena, .{ .remove = true, .keep = &keep, .remove_origin = .settings, .keep_origin = .settings }, &environment);
    try expectNames(&.{ "AWS_ACCESS_KEY_ID", "DATABASE_URL", "OPENAI_API_KEY" }, on.removed);
    try expectNames(&.{"GH_TOKEN"}, on.kept_by_fx);
    try expectNames(&.{"STRIPE_SECRET_KEY"}, on.kept_by_you);
    try expectNames(&.{}, on.would_remove);
    try expectNames(&.{ "NOT_SET", "PATH" }, on.keep_unneeded);

    const off = try report(arena, .{ .keep = &keep }, &environment);
    try expectNames(&.{}, off.removed);
    try expectNames(&.{ "AWS_ACCESS_KEY_ID", "DATABASE_URL", "OPENAI_API_KEY" }, off.would_remove);
}

fn expectNames(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |a, b| try testing.expectEqualStrings(a, b);
}
