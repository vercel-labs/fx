//! The rule for secrets in the environment of the commands that fx's agent
//! runs: the `remove_env_secrets` experiment and the `env_allow` setting.
//! Startup installs the allowed names process-wide (`setAllowed`), as it
//! installs the skill symlink authorities, because the commands start from
//! every surface. `removeFrom` applies the rule to one command's environment;
//! `child_env` decides each name.

const std = @import("std");
const child_env = @import("../child_env/child_env.zig");
const experiment_build = @import("experiment_build.zig");
const experiments = @import("experiments.zig");
const io_mod = @import("../shared/io.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

/// The `env_allow` names of this process, owned by `std.heap.c_allocator`.
/// The mutex guards them because a workspace switch can replace them while a
/// command starts on another thread.
var allowed_mutex: std.Io.Mutex = .init;
var allowed: [][]u8 = &.{};

/// Replaces the allowed names with copies of `names`.
pub fn setAllowed(names: []const []const u8) error{OutOfMemory}!void {
    if (comptime !experiment_build.included) return;
    const alloc = std.heap.c_allocator;
    const owned: [][]u8 = if (names.len == 0) &.{} else try alloc.alloc([]u8, names.len);
    var filled: usize = 0;
    errdefer {
        for (owned[0..filled]) |name| alloc.free(name);
        if (owned.len > 0) alloc.free(owned);
    }
    for (names) |name| {
        owned[filled] = try alloc.dupe(u8, name);
        filled += 1;
    }

    const zio = io_mod.getIo();
    allowed_mutex.lockUncancelable(zio);
    const previous = allowed;
    allowed = owned;
    allowed_mutex.unlock(zio);

    for (previous) |name| alloc.free(name);
    if (previous.len > 0) alloc.free(previous);
}

/// Removes from a command's `environment` what the rule removes. With the
/// experiment off it touches nothing.
pub fn removeFrom(environment: *std.process.Environ.Map) child_env.Removed {
    if (comptime !experiment_build.included) return .{};
    if (!experiments.on(.remove_env_secrets)) return .{};
    const zio = io_mod.getIo();
    allowed_mutex.lockUncancelable(zio);
    defer allowed_mutex.unlock(zio);
    return child_env.removeSecrets(environment, .{ .remove = true, .keep = allowed });
}

/// What the rule does to one environment, for `fx doctor`. Only names,
/// sorted; never a value. Slices live in the arena `report` took.
pub const Report = struct {
    /// Whether the experiment is on.
    on: bool,
    /// The names the agent's commands lose.
    removed: []const []const u8 = &.{},
    /// The names of `env_allow` that the environment holds and the rule
    /// would otherwise remove.
    kept_by_you: []const []const u8 = &.{},
};

/// The report of the rule over `environment`, with the experiment `on` and
/// `keep` as its allowed names. Pure.
pub fn report(arena: Allocator, on: bool, keep: []const []const u8, environment: *const std.process.Environ.Map) Allocator.Error!Report {
    if (!on) return .{ .on = false };
    var removed: std.ArrayList([]const u8) = .empty;
    var kept_by_you: std.ArrayList([]const u8) = .empty;
    const secrets: child_env.Secrets = .{ .remove = true, .keep = keep };
    for (environment.keys()) |name| {
        switch (child_env.secretVerdict(secrets, name)) {
            .pass, .kept_by_fx => {},
            .kept_by_you => if (child_env.isSecretName(name)) try kept_by_you.append(arena, name),
            .removed => try removed.append(arena, name),
        }
    }
    sort_utils.sort([]const u8, removed.items, {}, sort_utils.lessThanBytes);
    sort_utils.sort([]const u8, kept_by_you.items, {}, sort_utils.lessThanBytes);
    return .{ .on = true, .removed = removed.items, .kept_by_you = kept_by_you.items };
}

test "the report names what the agent's commands lose and keep, sorted, and nothing when off" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environment = std.process.Environ.Map.init(arena);
    for ([_][]const u8{ "PATH", "NPM_TOKEN", "OPENAI_API_KEY", "GH_TOKEN", "GIT_CONFIG_KEY_0", "PLAIN", "AWS_SECRET_ACCESS_KEY" }) |name| try environment.put(name, "value");

    const on = try report(arena, true, &.{ "GH_TOKEN", "PLAIN", "MISSING_TOKEN" }, &environment);
    try std.testing.expect(on.on);
    try std.testing.expectEqual(@as(usize, 3), on.removed.len);
    try std.testing.expectEqualStrings("AWS_SECRET_ACCESS_KEY", on.removed[0]);
    try std.testing.expectEqualStrings("NPM_TOKEN", on.removed[1]);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", on.removed[2]);
    try std.testing.expectEqual(@as(usize, 1), on.kept_by_you.len);
    try std.testing.expectEqualStrings("GH_TOKEN", on.kept_by_you[0]);

    const off = try report(arena, false, &.{}, &environment);
    try std.testing.expect(!off.on);
    try std.testing.expectEqual(@as(usize, 0), off.removed.len);
}

const concurrent_rounds = 2_000;
var reader_failures: std.atomic.Value(usize) = .init(0);

fn removeOften() void {
    var environment = std.process.Environ.Map.init(std.heap.c_allocator);
    defer environment.deinit();
    for (0..concurrent_rounds) |_| {
        environment.put("NPM_TOKEN", "value") catch {
            _ = reader_failures.fetchAdd(1, .monotonic);
            return;
        };
        _ = removeFrom(&environment);
        if (environment.get("NPM_TOKEN") != null) _ = reader_failures.fetchAdd(1, .monotonic);
    }
}

// Commands start on any thread while a workspace switch may replace the
// allowed names; `allowed_mutex` keeps each read whole. Run it with
// `-Dsanitize-thread=true` to check for a race.
test "commands remove secrets whole while another thread replaces the allowed names" {
    experiments.forceForTest(.remove_env_secrets, true);
    // An empty list allocates nothing, so it cannot fail.
    defer setAllowed(&.{}) catch unreachable;
    reader_failures.store(0, .monotonic);
    const io = std.testing.io;
    var readers: std.Io.Group = .init;
    defer readers.cancel(io);
    for (0..4) |_| try readers.concurrent(io, removeOften, .{});
    for (0..concurrent_rounds) |index| try setAllowed(if (index % 2 == 0) &.{"ALLOWED_TOKEN"} else &.{});
    try readers.await(io);
    try std.testing.expectEqual(@as(usize, 0), reader_failures.load(.monotonic));
}

test "removeFrom keeps the allowed names, removes the other secrets, and does nothing with the experiment off" {
    // An empty list allocates nothing, so it cannot fail.
    defer setAllowed(&.{}) catch unreachable;
    try setAllowed(&.{"ALLOWED_TOKEN"});
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    for ([_][]const u8{ "PATH", "NPM_TOKEN", "ALLOWED_TOKEN" }) |name| try environment.put(name, "value");

    // Unit tests run with every experiment on; a failed check must not leave this one off.
    defer experiments.forceForTest(.remove_env_secrets, true);
    experiments.forceForTest(.remove_env_secrets, false);
    try std.testing.expectEqual(child_env.Removed{}, removeFrom(&environment));
    try std.testing.expectEqual(@as(usize, 3), environment.count());

    experiments.forceForTest(.remove_env_secrets, true);
    try std.testing.expectEqual(child_env.Removed{ .removed = 1, .kept_by_you = 1 }, removeFrom(&environment));
    try std.testing.expect(environment.get("NPM_TOKEN") == null);
    try std.testing.expectEqualStrings("value", environment.get("ALLOWED_TOKEN").?);
    try std.testing.expectEqualStrings("value", environment.get("PATH").?);
}
