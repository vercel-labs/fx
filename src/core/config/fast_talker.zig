//! The Fast Talker's model and effort for live steering v2: the personal
//! profile's `fast_talker` map, with one optional `{model, effort}` entry for
//! each provider or custom connection, and the route one steer uses.
//!
//! Only the top level of `~/.fx/settings.json` sets the map; a project's
//! `.fx.json` and a workspace entry never do. fx reads it at launch, so an
//! edit takes effect at the next one (`tests/tla/fast_talker/FastTalkerSettings.tla`).
//! A steer reads only the active provider's entry.
//!
//! `resolve` picks the model first, the entry's or the main model, and then
//! the effort from that model's own levels: by default the lowest one by rank
//! on the effort ladder, `none` included, and no effort when the model lists
//! no ranked level. The main effort is never an input, so the Talker never
//! inherits it, and nothing here waits for the model catalog
//! (`tests/tla/fast_talker/FastTalkerRoute.tla`). No I/O, clock, or global state.

const std = @import("std");
const types = @import("../shared/types.zig");
const durable_model = @import("../shared/durable_model.zig");
const model_provider = @import("model_provider.zig");
const model_capabilities = @import("model_capabilities.zig");

const Allocator = std.mem.Allocator;

/// The setting's name in `settings.json`.
pub const key = "fast_talker";

/// The most entries the map holds: one for each provider fx can name, as the
/// `models` map allows (`model_preferences.max_preferences`).
pub const max_entries = 35;

/// The most problems kept for `fx doctor`; the rest are counted.
pub const max_problems = 8;

/// What an entry's `model` asks for.
pub const ModelChoice = union(enum) {
    /// No model: the main model.
    main,
    /// A model id on the entry's provider, owned by the settings.
    id: []u8,
    /// A value that is no model id. The steer falls back to the main agent.
    invalid,
};

/// What an entry's `effort` asks for.
pub const EffortChoice = union(enum) {
    /// No effort: the lowest level the Talker model lists.
    lowest,
    /// A level by name, or `.auto` to send no effort and let the provider choose.
    named: types.ReasoningEffort,
    /// A value that is no effort name: the default, with a warning.
    invalid,
};

pub const Entry = struct {
    model: ModelChoice = .main,
    effort: EffortChoice = .lowest,
};

pub const Problem = struct {
    /// The setting at fault, such as `fast_talker.codex.effort`, owned.
    path: []u8,
    what: What,

    pub const What = enum {
        not_an_object,
        not_a_model_id,
        not_an_effort_name,
        not_a_provider_name,
        unknown_field,
        too_many_entries,

        /// What is wrong, for a person: "not a model id".
        pub fn phrase(what: What) []const u8 {
            return switch (what) {
                .not_an_object => "not an object",
                .not_a_model_id => "not a model id",
                .not_an_effort_name => "not an effort name",
                .not_a_provider_name => "not a provider or connection name",
                .unknown_field => "not model or effort",
                .too_many_entries => std.fmt.comptimePrint("more than {d} entries", .{max_entries}),
            };
        }
    };
};

/// The parsed map. Owns every model id and problem path; free with `deinit`.
pub const Settings = struct {
    entries: std.ArrayList(Item) = .empty,
    problems: std.ArrayList(Problem) = .empty,
    /// Problems past `max_problems`, counted but not kept.
    more_problems: usize = 0,

    pub const Item = struct { provider: model_provider.NameKey, entry: Entry };

    /// The entry for `provider`, or the default one when the map has none.
    pub fn entryFor(self: *const Settings, provider: model_provider.ProviderId) Entry {
        for (self.entries.items) |*item| {
            if (item.provider.eqlProvider(provider)) return item.entry;
        }
        return .{};
    }

    fn find(self: *Settings, provider: model_provider.ProviderId) ?*Item {
        for (self.entries.items) |*item| {
            if (item.provider.eqlProvider(provider)) return item;
        }
        return null;
    }

    pub fn deinit(self: *Settings, alloc: Allocator) void {
        for (self.entries.items) |item| freeEntry(alloc, item.entry);
        self.entries.deinit(alloc);
        for (self.problems.items) |problem| alloc.free(problem.path);
        self.problems.deinit(alloc);
        self.* = .{};
    }

    fn addProblem(self: *Settings, alloc: Allocator, what: Problem.What, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        if (self.problems.items.len == max_problems) {
            self.more_problems += 1;
            return;
        }
        try self.problems.ensureUnusedCapacity(alloc, 1);
        const path = try alloc.print(fmt, args);
        self.problems.appendAssumeCapacity(.{ .path = path, .what = what });
    }
};

/// Parses the profile's `fast_talker` value. A bad value never fails the
/// settings file: it is kept as a problem, an entry that is not an object or
/// whose model is no model id falls back, and an effort that is no name uses
/// the default. JSON `null` reads as unset. Caller owns the result.
pub fn parse(alloc: Allocator, value: std.json.Value) Allocator.Error!Settings {
    var settings: Settings = .{};
    errdefer settings.deinit(alloc);
    if (value == .null) return settings;
    if (value != .object) {
        try settings.addProblem(alloc, .not_an_object, key, .{});
        return settings;
    }
    var iterator = value.object.iterator();
    while (iterator.next()) |member| {
        const name = member.key_ptr.*;
        const provider = model_provider.parse(name) orelse {
            try settings.addProblem(alloc, .not_a_provider_name, key ++ ".{f}", .{std.json.fmt(name, .{})});
            continue;
        };
        if (member.value_ptr.* == .null) continue;
        const earlier = settings.find(provider);
        if (earlier == null and settings.entries.items.len == max_entries) {
            try settings.addProblem(alloc, .too_many_entries, key, .{});
            break;
        }
        try settings.entries.ensureUnusedCapacity(alloc, 1);
        const entry = try parseEntry(alloc, &settings, provider.label(), member.value_ptr.*);
        // A name written twice, such as `Codex` and `codex`: the later wins,
        // as in the `models` map.
        if (earlier) |item| {
            freeEntry(alloc, item.entry);
            item.entry = entry;
        } else settings.entries.appendAssumeCapacity(.{ .provider = .fromProvider(provider), .entry = entry });
    }
    return settings;
}

fn freeEntry(alloc: Allocator, entry: Entry) void {
    switch (entry.model) {
        .id => |id| alloc.free(id),
        .main, .invalid => {},
    }
}

fn parseEntry(alloc: Allocator, settings: *Settings, provider: []const u8, value: std.json.Value) Allocator.Error!Entry {
    if (value != .object) {
        try settings.addProblem(alloc, .not_an_object, key ++ ".{s}", .{provider});
        return .{ .model = .invalid };
    }
    var entry: Entry = .{};
    errdefer if (entry.model == .id) alloc.free(entry.model.id);
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        const name = field.key_ptr.*;
        const field_value = field.value_ptr.*;
        if (std.mem.eql(u8, name, "model")) {
            if (field_value == .null) continue;
            entry.model = try parseModel(alloc, field_value);
            if (entry.model == .invalid) try settings.addProblem(alloc, .not_a_model_id, key ++ ".{s}.model", .{provider});
        } else if (std.mem.eql(u8, name, "effort")) {
            if (field_value == .null) continue;
            entry.effort = parseEffort(field_value);
            if (entry.effort == .invalid) try settings.addProblem(alloc, .not_an_effort_name, key ++ ".{s}.effort", .{provider});
        } else {
            try settings.addProblem(alloc, .unknown_field, key ++ ".{s}.{f}", .{ provider, std.json.fmt(name, .{}) });
        }
    }
    return entry;
}

fn parseModel(alloc: Allocator, value: std.json.Value) Allocator.Error!ModelChoice {
    if (value != .string) return .invalid;
    durable_model.validate(value.string) catch return .invalid;
    return .{ .id = try alloc.dupe(u8, value.string) };
}

fn parseEffort(value: std.json.Value) EffortChoice {
    if (value != .string) return .invalid;
    return .{ .named = types.ReasoningEffort.parse(value.string) orelse return .invalid };
}

/// What fx knows of one model's effort levels.
pub const Levels = union(enum) {
    /// The model catalog has not said yet.
    unread,
    /// The levels the model lists, in the provider's order.
    listed: []const types.ReasoningEffort,
};

pub const Warning = enum {
    none,
    /// The entry names a level the Talker model does not list.
    unsupported_effort,
    /// The entry's effort is no effort name.
    invalid_effort,
};

pub const Route = union(enum) {
    /// Send the Talker request with this model and effort.
    ready: Ready,
    /// The entry names no usable model: show a notice and post the original
    /// message to the main agent. Never another model or provider.
    fallback,
};

pub const Ready = struct {
    /// The Talker model, borrowed from the entry or the caller's main model.
    model: []const u8,
    /// The effort to send, or null to send none.
    effort: ?types.ReasoningEffort,
    warning: Warning = .none,
};

/// The route one steer on the active provider uses. `levels_of` returns what
/// fx knows now of a model's levels, and must not wait for a catalog fetch:
/// `fn levels(self, model: []const u8) Levels`. The result borrows `entry`
/// and `main_model`.
pub fn resolve(entry: Entry, main_model: []const u8, levels_of: anytype) Route {
    const model = switch (entry.model) {
        .main => main_model,
        .id => |id| id,
        .invalid => return .fallback,
    };
    const pick = effortFor(entry.effort, levels_of.levels(model));
    return .{ .ready = .{ .model = model, .effort = pick.effort, .warning = pick.warning } };
}

const EffortPick = struct { effort: ?types.ReasoningEffort, warning: Warning = .none };

/// The effort for `choice` on a model with `levels`, the Talker model's own.
fn effortFor(choice: EffortChoice, levels: Levels) EffortPick {
    const named = switch (choice) {
        .lowest => return .{ .effort = lowestEffort(levels) },
        .invalid => return .{ .effort = lowestEffort(levels), .warning = .invalid_effort },
        .named => |named| named,
    };
    if (named.isDefault()) return .{ .effort = null };
    const listed = switch (levels) {
        // The levels are unknown, so the name stands, as a main effort does
        // (`model_capabilities.effortVerdict` catalog_unread).
        .unread => return .{ .effort = named },
        .listed => |listed| listed,
    };
    if (model_capabilities.listsEffort(listed, named)) return .{ .effort = named };
    return .{ .effort = lowestEffort(levels), .warning = .unsupported_effort };
}

/// The lowest level by rank, `none` included, or null when no level is
/// known or none is on the ladder. `effectiveEffortIn` places a wish of
/// `none` at the lowest listed rank and never ranks a custom name by its order.
fn lowestEffort(levels: Levels) ?types.ReasoningEffort {
    const listed = switch (levels) {
        .unread => return null,
        .listed => |listed| listed,
    };
    const lowest = model_capabilities.effectiveEffortIn(listed, .literal("none"));
    return if (lowest.isDefault()) null else lowest;
}

const testing = std.testing;
const effort = types.ReasoningEffort.literal;

/// Levels by model for the tests: `main` and `mini`, or unread.
const TestLevels = struct {
    main: Levels = .unread,
    mini: Levels = .unread,

    pub fn levels(self: TestLevels, model: []const u8) Levels {
        if (std.mem.eql(u8, model, "main/model")) return self.main;
        if (std.mem.eql(u8, model, "mini")) return self.mini;
        return .unread;
    }
};

const descending = [_]types.ReasoningEffort{ effort("high"), effort("low"), effort("minimal") };
const with_none = [_]types.ReasoningEffort{ effort("high"), effort("minimal"), effort("none") };
const unranked = [_]types.ReasoningEffort{ effort("fast"), effort("deep") };

fn parseText(text: []const u8) !Settings {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    return parse(testing.allocator, parsed.value);
}

fn expectReady(route: Route, model: []const u8, sent: ?[]const u8, warning: Warning) !void {
    try testing.expect(route == .ready);
    try testing.expectEqualStrings(model, route.ready.model);
    if (sent) |name| {
        try testing.expect(route.ready.effort != null);
        try testing.expectEqualStrings(name, route.ready.effort.?.label());
    } else try testing.expectEqual(@as(?types.ReasoningEffort, null), route.ready.effort);
    try testing.expectEqual(warning, route.ready.warning);
}

test "with no entry the Talker uses the main model at its lowest level by rank" {
    const levels: TestLevels = .{ .main = .{ .listed = &descending } };
    try expectReady(resolve(.{}, "main/model", levels), "main/model", "minimal", .none);
    const with_none_levels: TestLevels = .{ .main = .{ .listed = &with_none } };
    try expectReady(resolve(.{}, "main/model", with_none_levels), "main/model", "none", .none);
}

test "a model override picks the model before the effort" {
    var mini_id = "mini".*;
    const entry: Entry = .{ .model = .{ .id = &mini_id } };
    const levels: TestLevels = .{
        .main = .{ .listed = &with_none },
        .mini = .{ .listed = &descending },
    };
    // The main model would run at none; the Talker model lists no none.
    try expectReady(resolve(entry, "main/model", levels), "mini", "minimal", .none);
}

test "an effort override applies to the main model, and auto sends no effort" {
    const levels: TestLevels = .{ .main = .{ .listed = &descending } };
    try expectReady(resolve(.{ .effort = .{ .named = effort("low") } }, "main/model", levels), "main/model", "low", .none);
    try expectReady(resolve(.{ .effort = .{ .named = .auto } }, "main/model", levels), "main/model", null, .none);
}

test "a level the model does not list warns and uses the lowest one" {
    const levels: TestLevels = .{ .main = .{ .listed = &descending } };
    try expectReady(resolve(.{ .effort = .{ .named = effort("xhigh") } }, "main/model", levels), "main/model", "minimal", .unsupported_effort);
    try expectReady(resolve(.{ .effort = .{ .named = effort("none") } }, "main/model", levels), "main/model", "minimal", .unsupported_effort);
    try expectReady(resolve(.{ .effort = .invalid }, "main/model", levels), "main/model", "minimal", .invalid_effort);
}

test "unranked levels are never guessed from their order, but an explicit one is sent" {
    const levels: TestLevels = .{ .main = .{ .listed = &unranked } };
    try expectReady(resolve(.{}, "main/model", levels), "main/model", null, .none);
    try expectReady(resolve(.{ .effort = .{ .named = effort("fast") } }, "main/model", levels), "main/model", "fast", .none);
    try expectReady(resolve(.{ .effort = .invalid }, "main/model", levels), "main/model", null, .invalid_effort);
    const empty: TestLevels = .{ .main = .{ .listed = &.{} } };
    try expectReady(resolve(.{}, "main/model", empty), "main/model", null, .none);
    try expectReady(resolve(.{ .effort = .{ .named = effort("low") } }, "main/model", empty), "main/model", null, .unsupported_effort);
}

test "before the catalog arrives the default sends no effort and an explicit name stands" {
    const levels: TestLevels = .{};
    try expectReady(resolve(.{}, "main/model", levels), "main/model", null, .none);
    try expectReady(resolve(.{ .effort = .{ .named = effort("low") } }, "main/model", levels), "main/model", "low", .none);
}

test "an entry model that is no model id falls back" {
    try testing.expect(resolve(.{ .model = .invalid }, "main/model", TestLevels{}) == .fallback);
    try testing.expect(resolve(.{ .model = .invalid, .effort = .{ .named = effort("low") } }, "main/model", TestLevels{}) == .fallback);
}

test "each provider reads only its own entry" {
    var settings = try parseText(
        \\{"codex":{"model":"gpt-5.4-mini","effort":"low"},"google":{"effort":"low"},"local":{"model":"small/chat"}}
    );
    defer settings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), settings.problems.items.len);

    const codex = settings.entryFor(.codex);
    try testing.expectEqualStrings("gpt-5.4-mini", codex.model.id);
    try testing.expectEqualStrings("low", codex.effort.named.label());

    const google = settings.entryFor(.google);
    try testing.expect(google.model == .main);
    try testing.expectEqualStrings("low", google.effort.named.label());

    const local = settings.entryFor(model_provider.parse("local").?);
    try testing.expectEqualStrings("small/chat", local.model.id);
    try testing.expect(local.effort == .lowest);

    // Switching to a provider with no entry gives the defaults, never
    // another provider's entry.
    const gateway = settings.entryFor(.gateway);
    try testing.expect(gateway.model == .main and gateway.effort == .lowest);
    try testing.expect(settings.entryFor(.grok).model == .main);
}

test "bad values become problems and never fail the map" {
    var settings = try parseText(
        \\{"codex":"gpt-5.4","grok":{"model":7,"effort":"lo w","modle":"x"},
        \\ "google":{"model":"","effort":3},"gateway":null,"local":{"model":null,"effort":null},
        \\ "bad name!":{}}
    );
    defer settings.deinit(testing.allocator);
    try testing.expect(settings.entryFor(.codex).model == .invalid);
    const grok = settings.entryFor(.grok);
    try testing.expect(grok.model == .invalid and grok.effort == .invalid);
    const google = settings.entryFor(.google);
    try testing.expect(google.model == .invalid and google.effort == .invalid);
    try testing.expect(settings.entryFor(.gateway).model == .main);
    const local = settings.entryFor(model_provider.parse("local").?);
    try testing.expect(local.model == .main and local.effort == .lowest);

    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(testing.allocator);
    for (settings.problems.items) |problem| {
        try paths.print(testing.allocator, "{s}:{t} ", .{ problem.path, problem.what });
    }
    try testing.expectEqualStrings(
        "fast_talker.codex:not_an_object fast_talker.grok.model:not_a_model_id " ++
            "fast_talker.grok.effort:not_an_effort_name fast_talker.grok.\"modle\":unknown_field " ++
            "fast_talker.google.model:not_a_model_id fast_talker.google.effort:not_an_effort_name " ++
            "fast_talker.\"bad name!\":not_a_provider_name ",
        paths.items,
    );

    var not_object = try parseText("[1]");
    defer not_object.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), not_object.entries.items.len);
    try testing.expectEqual(Problem.What.not_an_object, not_object.problems.items[0].what);
}

test "the map and its problems are bounded" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.append(testing.allocator, '{');
    for (0..max_entries + 3) |index| {
        if (index > 0) try text.append(testing.allocator, ',');
        try text.print(testing.allocator, "\"p{d}\":{{\"bogus\":1}}", .{index});
    }
    try text.append(testing.allocator, '}');
    var settings = try parseText(text.items);
    defer settings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, max_entries), settings.entries.items.len);
    try testing.expectEqual(@as(usize, max_problems), settings.problems.items.len);
    try testing.expectEqual(@as(usize, max_entries + 1 - max_problems), settings.more_problems);
}

test "parse frees everything when an allocation fails" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"codex":{"model":"gpt-5.4-mini","effort":"low"},"grok":{"model":7,"x":1},"local":{"model":"small/chat"}}
    , .{});
    defer parsed.deinit();
    try testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn run(alloc: Allocator, value: std.json.Value) !void {
            var settings = try parse(alloc, value);
            settings.deinit(alloc);
        }
    }.run, .{parsed.value});
}

test "a provider named twice keeps the later entry" {
    var settings = try parseText(
        \\{"Codex":{"model":"first"},"codex":{"model":"second","effort":"low"}}
    );
    defer settings.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), settings.entries.items.len);
    try testing.expectEqualStrings("second", settings.entryFor(.codex).model.id);
}
