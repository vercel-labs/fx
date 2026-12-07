//! Agent profiles: named, saved settings for what an agent may do. Main runs
//! in one profile, `main` unless `fx --profile` names another, and each
//! subagent starts in the profile main names for it, `main` by default.
//!
//! This is the engine's half: a profile's type, its rules, and the parse of
//! its `profile.json` and `prompt.md`, with no file read. A repository's or a
//! mod's profile never sets the permission mode, so it cannot grant itself
//! access. The host reads the files (`src/host/profiles/profile_loader.zig`)
//! and the engine gets a loaded profile through the socket's profile loader.

const std = @import("std");
const toolbox = @import("../tools/tools.zig").toolbox;
const types = @import("shared").types;

const Allocator = std.mem.Allocator;

/// What a subagent's profile set when it started (`started_with.zig`).
pub const started_with = @import("started_with.zig");

pub const max_name_bytes = 64;
pub const max_settings_bytes = 64 * 1024;
pub const max_prompt_bytes = 256 * 1024;
pub const max_list_entry_bytes = 256;

pub const settings_file_name = "profile.json";
pub const prompt_file_name = "prompt.md";
pub const main_name = "main";
pub const agent_name = "agent";

const subagent_tool = "subagent";
const wildcard = "*";

pub const Source = enum { home, mod, project, builtin };
/// Whether an agent is main or a subagent.
pub const Role = enum { main, subagent };
pub const PromptMode = enum { append, replace };

pub const IgnoredReason = enum {
    unknown_key,
    project_cannot_set_permissions,
    mod_cannot_set_permissions,
};

/// A key a profile set that fx did not apply.
pub const Ignored = struct {
    key: []const u8,
    reason: IgnoredReason,
};

/// A loaded profile. Its slices belong to the arena it was parsed with.
pub const Profile = struct {
    name: []const u8,
    description: []const u8,
    source: Source,
    /// Set when `source == .mod`: the name of the mod that defines it.
    mod_name: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    /// Null means the agent runs under its parent's mode.
    permission_mode: ?types.PermissionMode = null,
    /// Tool names. `*` means every tool fx has and `!name` removes one.
    /// Set, it decides the agent's tools, even ones its parent lacks;
    /// null, the agent has its parent's.
    tools: ?[]const []const u8 = null,
    /// MCP server names, matched and inherited the same way as `tools`.
    mcp_servers: ?[]const []const u8 = null,
    prompt: []const u8 = "",
    prompt_mode: PromptMode = .append,
    ignored: []const Ignored = &.{},
};

/// A profile's name, description, and where it resolved from, for the list
/// main picks from.
pub const Entry = struct {
    name: []const u8,
    description: []const u8,
    source: Source,
    /// Set when `source == .mod`: the name of the mod that defines it.
    mod_name: ?[]const u8 = null,
    /// The profile's own model, effort, and tools; null keeps the ones fx
    /// runs with.
    model: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    tools: ?[]const []const u8 = null,
};

pub const ParseError = error{ OutOfMemory, InvalidProfile };
pub const LoadError = error{ OutOfMemory, InvalidProfile, ProfileNotFound, ReadFailed };

/// The profile an agent runs in, with the memory it was loaded into. Starts as
/// fx's `main`.
pub const Held = struct {
    arena: ?std.heap.ArenaAllocator = null,
    profile: Profile = builtin(main_name).?,
    /// The system prompt with the profile's prompt applied, or null to use
    /// fx's own.
    system_prompt: ?[]const u8 = null,

    /// Takes `profile`, loaded into `next`, as the current profile, applying
    /// its prompt to `base_prompt`. On failure the current profile stays, and
    /// the caller still owns `next`.
    pub fn adopt(self: *Held, next: *std.heap.ArenaAllocator, profile: Profile, base_prompt: []const u8) Allocator.Error!void {
        const prompt = try systemPrompt(next.allocator(), &profile, base_prompt);
        self.deinit();
        self.* = .{
            .arena = next.*,
            .profile = profile,
            .system_prompt = if (prompt.ptr == base_prompt.ptr) null else prompt,
        };
    }

    pub fn deinit(self: *Held) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

/// fx's own profiles: `main` and `agent`. Neither sets tools, MCP servers,
/// or a mode, so an agent in either is a copy of the one that started it,
/// and an instance in `main` has every tool fx has.
pub fn builtin(name: []const u8) ?Profile {
    if (std.mem.eql(u8, name, main_name)) return .{
        .name = main_name,
        .description = "fx itself, with every tool",
        .source = .builtin,
    };
    if (std.mem.eql(u8, name, agent_name)) return .{
        .name = agent_name,
        .description = "A copy of the agent that starts it",
        .source = .builtin,
    };
    return null;
}

/// Where the socket's profile loader may look for a profile: every source in
/// order, as `fx --profile` does, or one saved source alone, so a profile of
/// the same name elsewhere can neither take a saved child's prompt away nor
/// supply its own.
pub const LoadFrom = union(enum) {
    any,
    home,
    project,
    /// The enabled mod of this name.
    mod: []const u8,
};

/// The folders a profile loads from: the fx home and the session's
/// workspace root. Both borrowed.
pub const LoadRoots = struct { home: ?[]const u8, workspace_root: ?[]const u8 };

/// The host's profile loader (`Socket.load_profile`): loads `name` from
/// `roots` as `from` allows. On failure, `failure` may hold a message. Every
/// slice of the result, and the message, belong to `arena`.
pub const Loader = *const fn (arena: Allocator, roots: LoadRoots, name: []const u8, from: LoadFrom, failure: *?[]const u8) LoadError!Profile;

/// The answer for `name` when the host gives no profile loader: what the
/// host's loader answers with no profile folders to read, so fx's own
/// `main` and `agent` load and any other name is unknown, with the same
/// words (`src/host/profiles/profile_loader.zig` pins that the two agree).
pub fn loadWithoutFiles(arena: Allocator, name: []const u8, from: LoadFrom, failure: *?[]const u8) LoadError!Profile {
    if (!validName(name)) return fail(arena, failure, "profile name '{s}' must use lowercase letters, digits, '-', or '_'", .{name});
    switch (from) {
        .mod => {
            if (std.mem.eql(u8, name, main_name)) return builtin(main_name).?;
            return error.ProfileNotFound;
        },
        .any, .home, .project => {
            if (builtin(name)) |profile| return profile;
            failure.* = try arena.print("no profile named '{s}'. Profiles: {s}, {s}", .{ name, agent_name, main_name });
            return error.ProfileNotFound;
        },
    }
}

/// Parses a profile's `profile.json` and `prompt.md` text. On failure,
/// `failure` holds a message naming the profile and the problem. Every slice
/// of the result, and the message, belong to `arena`.
pub fn parse(
    arena: Allocator,
    name: []const u8,
    source: Source,
    settings_json: []const u8,
    prompt: []const u8,
    failure: *?[]const u8,
) ParseError!Profile {
    if (!validName(name)) return fail(arena, failure, "profile name '{s}' must use lowercase letters, digits, '-', or '_'", .{name});
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, settings_json, .{}) catch
        return fail(arena, failure, "profile '{s}': {s} is not valid JSON", .{ name, settings_file_name });
    if (root != .object) return fail(arena, failure, "profile '{s}': {s} must be a JSON object", .{ name, settings_file_name });

    var profile: Profile = .{ .name = name, .description = "", .source = source, .prompt = prompt };
    var ignored: std.ArrayList(Ignored) = .empty;
    var it = root.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "description")) {
            profile.description = try stringField(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "model")) {
            profile.model = try stringField(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "effort")) {
            const raw = try stringField(arena, failure, name, key, value);
            profile.effort = types.ReasoningEffort.parse(raw) orelse
                return fail(arena, failure, "profile '{s}': unknown effort '{s}'", .{ name, raw });
        } else if (std.mem.eql(u8, key, "permission_mode")) {
            if (source == .project) {
                try ignored.append(arena, .{ .key = key, .reason = .project_cannot_set_permissions });
                continue;
            }
            if (source == .mod) {
                try ignored.append(arena, .{ .key = key, .reason = .mod_cannot_set_permissions });
                continue;
            }
            const raw = try stringField(arena, failure, name, key, value);
            profile.permission_mode = types.PermissionMode.parse(raw) orelse
                return fail(arena, failure, "profile '{s}': unknown permission_mode '{s}'", .{ name, raw });
        } else if (std.mem.eql(u8, key, "tools")) {
            profile.tools = try nameList(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "mcp_servers")) {
            profile.mcp_servers = try nameList(arena, failure, name, key, value);
        } else if (std.mem.eql(u8, key, "prompt")) {
            const raw = try stringField(arena, failure, name, key, value);
            profile.prompt_mode = std.meta.stringToEnum(PromptMode, raw) orelse
                return fail(arena, failure, "profile '{s}': prompt must be 'append' or 'replace'", .{name});
        } else {
            try ignored.append(arena, .{ .key = key, .reason = .unknown_key });
        }
    }
    if (profile.description.len == 0) return fail(arena, failure, "profile '{s}' needs a description", .{name});
    profile.ignored = ignored.items;
    return profile;
}

/// Whether `profile` lets an agent use `tool`. `*` covers every tool,
/// `subagent` included, for main and subagents alike. A profile that sets
/// no tools allows every one, leaving its parent's in place. `behind` names
/// the built-in tools the agent's run offers through toolbox.
pub fn allowsTool(profile: *const Profile, tool: []const u8, behind: []const []const u8) bool {
    const tools = profile.tools orelse return true;
    if (listAllows(tools, tool, false)) return true;
    // A profile written for the tools toolbox replaces keeps what they gave:
    // toolbox reaches its skills and MCP tools now. One that lists a tool
    // the run keeps behind toolbox reaches it there. What toolbox runs is
    // still decided against the profile, call by call.
    if (std.mem.eql(u8, tool, toolbox.tool_name)) {
        // Leaving toolbox out by name leaves it out, whatever else is kept.
        if (listDenies(tools, toolbox.tool_name)) return false;
        for (toolbox.replaced) |name| if (listAllows(tools, name, false)) return true;
        for (behind) |name| if (listAllows(tools, name, false)) return true;
    }
    // Opening a skill, opening an MCP tool, and searching are each named for
    // the tool they replaced; a profile that lists toolbox itself allows all
    // three, apart from one it leaves out by name.
    if (toolbox.isReplaced(tool)) return !listDenies(tools, tool) and listAllows(tools, toolbox.tool_name, false);
    return false;
}

/// Whether `entries` leaves `name` out with a `!name` entry.
fn listDenies(entries: []const []const u8, name: []const u8) bool {
    for (entries) |entry| {
        if (entry.len > 1 and entry[0] == '!' and std.mem.eql(u8, entry[1..], name)) return true;
    }
    return false;
}

pub fn allowsMcpServer(profile: *const Profile, server: []const u8) bool {
    const servers = profile.mcp_servers orelse return true;
    return listAllows(servers, server, false);
}

/// Whether `profile` decides its agent's tools rather than inheriting its
/// parent's.
pub fn setsTools(profile: *const Profile) bool {
    return profile.tools != null;
}

/// Whether `profile` decides its agent's MCP servers rather than inheriting
/// its parent's.
pub fn setsMcpServers(profile: *const Profile) bool {
    return profile.mcp_servers != null;
}

/// The mode an agent in `profile` runs under: the profile's own, or its
/// parent's when it sets none. Main's parent is the user's own setting.
pub fn permissionMode(profile: *const Profile, parent: types.PermissionMode) types.PermissionMode {
    return profile.permission_mode orelse parent;
}

/// The system prompt for an agent in `profile`: `base` with the profile's
/// prompt added, or the profile's prompt alone when it says `replace`. A
/// profile without a prompt keeps `base`. The result may borrow `base` or the
/// profile, or belong to `arena`.
pub fn systemPrompt(arena: Allocator, profile: *const Profile, base: []const u8) ![]const u8 {
    const own = std.mem.trim(u8, profile.prompt, " \t\r\n");
    if (own.len == 0) return base;
    return switch (profile.prompt_mode) {
        .replace => own,
        .append => try arena.print("{s}\n\n{s}", .{ base, own }),
    };
}

/// A copy of `names` that `alloc` owns, each name and the list itself.
pub fn cloneNames(alloc: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try alloc.alloc([]const u8, names.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |text| alloc.free(text);
        alloc.free(out);
    }
    for (names, out) |text, *slot| {
        slot.* = try alloc.dupe(u8, text);
        done += 1;
    }
    return out;
}

test "profile parsing stays bounded on fuzzed settings and prompts" {
    try std.testing.fuzz({}, fuzzProfileParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{}",
            "{\"tools\": [\"read_file\"], \"prompt\": \"replace\"}",
            "{\"mcp_servers\": [\"*\"], \"model\": \"openai/gpt-5\", \"effort\": \"low\"}",
            "{\"tools\": 3, \"unknown\": null}",
            "\xff\x00{",
        }) ++ @import("fuzz_corpus").profile_parse.*),
    });
}

fn fuzzProfileParse(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var settings_buffer: [4096]u8 = undefined;
    const settings = settings_buffer[0..@intCast(smith.slice(&settings_buffer))];
    var prompt_buffer: [512]u8 = undefined;
    const prompt = prompt_buffer[0..@intCast(smith.slice(&prompt_buffer))];
    var failure: ?[]const u8 = null;
    const profile = parse(arena.allocator(), "fuzz", .project, settings, prompt, &failure) catch |err| switch (err) {
        // A refused profile always says why.
        error.InvalidProfile => return std.testing.expect(failure != null),
        error.OutOfMemory => return err,
    };
    try std.testing.expectEqualStrings("fuzz", profile.name);
}

fn listAllows(entries: []const []const u8, name: []const u8, wildcard_skips: bool) bool {
    var allowed = false;
    for (entries) |entry| {
        if (entry.len > 1 and entry[0] == '!') {
            if (std.mem.eql(u8, entry[1..], name)) return false;
        } else if (std.mem.eql(u8, entry, wildcard)) {
            if (!wildcard_skips) allowed = true;
        } else if (std.mem.eql(u8, entry, name)) {
            allowed = true;
        }
    }
    return allowed;
}

fn stringField(arena: Allocator, failure: *?[]const u8, name: []const u8, key: []const u8, value: std.json.Value) ParseError![]const u8 {
    if (value != .string or value.string.len == 0)
        return fail(arena, failure, "profile '{s}': {s} must be a non-empty string", .{ name, key });
    return value.string;
}

/// The text of one entry of a `tools` or `mcp_servers` list: a non-empty string
/// of at most `max_list_entry_bytes`, or null for anything else. A profile
/// file and a saved copy of its lists (`started_with.zig`) both take entries
/// by this rule.
pub fn listEntry(value: std.json.Value) ?[]const u8 {
    if (value != .string or value.string.len == 0 or value.string.len > max_list_entry_bytes) return null;
    return value.string;
}

fn nameList(arena: Allocator, failure: *?[]const u8, name: []const u8, key: []const u8, value: std.json.Value) ParseError![]const []const u8 {
    if (value != .array) return fail(arena, failure, "profile '{s}': {s} must be a list of names", .{ name, key });
    const out = try arena.alloc([]const u8, value.array.items.len);
    for (value.array.items, out) |item, *slot| {
        slot.* = listEntry(item) orelse
            return fail(arena, failure, "profile '{s}': {s} must be a list of names", .{ name, key });
    }
    return out;
}

fn fail(arena: Allocator, failure: *?[]const u8, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, InvalidProfile } {
    failure.* = try arena.print(fmt, args);
    return error.InvalidProfile;
}

const testing = std.testing;

fn testParse(arena: Allocator, source: Source, json: []const u8, prompt: []const u8) !Profile {
    var failure: ?[]const u8 = null;
    return parse(arena, "reviewer", source, json, prompt, &failure);
}

test "a profile's settings, tools, and prompt parse from profile.json and prompt.md" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const profile = try testParse(arena_state.allocator(), .home,
        \\{"description": "Reviews pull requests", "model": "test/model", "effort": "high",
        \\ "permission_mode": "ask", "tools": ["read_file", "grep_files"], "mcp_servers": ["github"],
        \\ "prompt": "replace"}
    , "Review only.");
    try testing.expectEqualStrings("Reviews pull requests", profile.description);
    try testing.expectEqualStrings("test/model", profile.model.?);
    try testing.expect(profile.effort.?.eql(types.ReasoningEffort.literal("high")));
    try testing.expectEqual(types.PermissionMode.ask, profile.permission_mode.?);
    try testing.expectEqual(PromptMode.replace, profile.prompt_mode);
    try testing.expect(allowsTool(&profile, "read_file", &toolbox.default_behind));
    try testing.expect(!allowsTool(&profile, "write_file", &toolbox.default_behind));
    try testing.expect(allowsMcpServer(&profile, "github"));
    try testing.expect(!allowsMcpServer(&profile, "slack"));
    try testing.expectEqual(@as(usize, 0), profile.ignored.len);
}

test "a repository's profile cannot set the permission mode, and unknown keys are reported" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const profile = try testParse(arena_state.allocator(), .project,
        \\{"description": "Repo agent", "permission_mode": "full-access", "colour": "blue"}
    , "");
    try testing.expect(profile.permission_mode == null);
    try testing.expectEqual(types.PermissionMode.ask, permissionMode(&profile, .ask));
    try testing.expectEqual(@as(usize, 2), profile.ignored.len);
    try testing.expectEqualStrings("permission_mode", profile.ignored[0].key);
    try testing.expectEqual(IgnoredReason.project_cannot_set_permissions, profile.ignored[0].reason);
    try testing.expectEqual(IgnoredReason.unknown_key, profile.ignored[1].reason);
}

test "the user's own profile sets the mode, and a profile without one inherits its parent's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const own = try testParse(arena_state.allocator(), .home,
        \\{"description": "Fast", "permission_mode": "auto"}
    , "");
    try testing.expectEqual(types.PermissionMode.auto, permissionMode(&own, .ask));
    const plain = try testParse(arena_state.allocator(), .home,
        \\{"description": "Plain"}
    , "");
    try testing.expectEqual(types.PermissionMode.yolo, permissionMode(&plain, .yolo));
}

test "a profile without a description, with bad JSON, or with a bad value is refused with a message" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { json: []const u8, message: []const u8 }{
        .{ .json = "{}", .message = "needs a description" },
        .{ .json = "{not json", .message = "is not valid JSON" },
        .{ .json = "[]", .message = "must be a JSON object" },
        .{ .json = "{\"description\": \"x\", \"effort\": 3}", .message = "effort must be a non-empty string" },
        .{ .json = "{\"description\": \"x\", \"tools\": \"read_file\"}", .message = "must be a list of names" },
        .{ .json = "{\"description\": \"x\", \"prompt\": \"prepend\"}", .message = "'append' or 'replace'" },
    };
    for (cases) |case| {
        var failure: ?[]const u8 = null;
        try testing.expectError(error.InvalidProfile, parse(arena, "reviewer", .home, case.json, "", &failure));
        try testing.expect(std.mem.find(u8, failure.?, case.message) != null);
    }
    var failure: ?[]const u8 = null;
    try testing.expectError(error.InvalidProfile, parse(arena, "Bad Name", .home, "{\"description\": \"x\"}", "", &failure));
}

test "fx's main and agent profiles decide nothing, so an agent in either copies its parent" {
    const main = builtin(main_name).?;
    const agent = builtin(agent_name).?;
    try testing.expect(allowsTool(&main, "subagent", &toolbox.default_behind));
    try testing.expect(allowsTool(&main, "write_file", &toolbox.default_behind));
    try testing.expect(allowsTool(&agent, "subagent", &toolbox.default_behind));
    try testing.expect(allowsTool(&agent, "write_file", &toolbox.default_behind));
    try testing.expect(!setsTools(&main) and !setsTools(&agent));
    try testing.expect(!setsMcpServers(&main) and !setsMcpServers(&agent));
    try testing.expect(main.permission_mode == null and agent.permission_mode == null);
    try testing.expect(builtin("reviewer") == null);
}

test "a profile's * covers every tool, subagent included, and only !subagent leaves it out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const all = try testParse(arena_state.allocator(), .home,
        \\{"description": "All", "tools": ["*", "!shell"]}
    , "");
    try testing.expect(allowsTool(&all, "read_file", &toolbox.default_behind));
    try testing.expect(!allowsTool(&all, "shell", &toolbox.default_behind));
    try testing.expect(allowsTool(&all, "subagent", &toolbox.default_behind));
    const leaf = try testParse(arena_state.allocator(), .home,
        \\{"description": "Leaf", "tools": ["*", "!subagent"]}
    , "");
    try testing.expect(!allowsTool(&leaf, "subagent", &toolbox.default_behind));
    try testing.expect(allowsTool(&leaf, "read_file", &toolbox.default_behind));
    const none = try testParse(arena_state.allocator(), .home,
        \\{"description": "None", "tools": []}
    , "");
    try testing.expect(!allowsTool(&none, "read_file", &toolbox.default_behind));
    try testing.expect(setsTools(&none));
    const unset = try testParse(arena_state.allocator(), .home,
        \\{"description": "Unset"}
    , "");
    try testing.expect(!setsTools(&unset) and !setsMcpServers(&unset));
    try testing.expect(allowsTool(&unset, "shell", &toolbox.default_behind));
}

test "a profile that lists a tool the run keeps behind toolbox keeps toolbox to reach it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile = try testParse(arena, .home,
        \\{"description": "Finder", "tools": ["glob_files"]}
    , "");
    const moved = [_][]const u8{ "install_skill", "glob_files" };
    // With glob_files placed behind toolbox, toolbox is its only way in.
    try testing.expect(allowsTool(&profile, "toolbox", &moved));
    try testing.expect(!allowsTool(&profile, "toolbox", &toolbox.default_behind));
    try testing.expect(allowsTool(&profile, "glob_files", &moved));
    // What toolbox opens and searches is still the profile's to give.
    for (toolbox.replaced) |name| try testing.expect(!allowsTool(&profile, name, &moved));
    // Leaving toolbox out by name leaves it out, with every tool kept.
    const no_toolbox = try testParse(arena, .home,
        \\{"description": "No toolbox", "tools": ["*", "!toolbox"]}
    , "");
    try testing.expect(!allowsTool(&no_toolbox, "toolbox", &moved));
    try testing.expect(allowsTool(&no_toolbox, "glob_files", &moved));
}

test "a profile decides toolbox's open and search as the tools they replaced" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Written for the old tools: toolbox comes with what they gave, no more.
    const old = try testParse(arena, .home,
        \\{"description": "Old", "tools": ["read_file", "mcp_select_tool"]}
    , "");
    try testing.expect(allowsTool(&old, "toolbox", &toolbox.default_behind));
    try testing.expect(allowsTool(&old, "mcp_select_tool", &toolbox.default_behind));
    try testing.expect(!allowsTool(&old, "skill", &toolbox.default_behind));
    try testing.expect(!allowsTool(&old, "capability_search", &toolbox.default_behind));
    // Listing toolbox, or every tool, allows all three.
    for ([_][]const u8{
        \\{"description": "Box", "tools": ["toolbox"]}
        ,
        \\{"description": "All", "tools": ["*"]}
        ,
        \\{"description": "Unset"}
    }) |json| {
        const profile = try testParse(arena, .home, json, "");
        for (toolbox.replaced) |name| try testing.expect(allowsTool(&profile, name, &toolbox.default_behind));
    }
    // A name left out stays out, even with toolbox allowed.
    const no_skills = try testParse(arena, .home,
        \\{"description": "No skills", "tools": ["*", "!skill"]}
    , "");
    try testing.expect(allowsTool(&no_skills, "toolbox", &toolbox.default_behind));
    try testing.expect(!allowsTool(&no_skills, "skill", &toolbox.default_behind));
    try testing.expect(allowsTool(&no_skills, "capability_search", &toolbox.default_behind));
}

test "a profile's prompt adds to fx's prompt, or replaces it when the profile says so" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const append = try testParse(arena, .home, "{\"description\": \"x\"}", "  Review only.\n");
    try testing.expectEqualStrings("BASE\n\nReview only.", try systemPrompt(arena, &append, "BASE"));
    const replace = try testParse(arena, .home, "{\"description\": \"x\", \"prompt\": \"replace\"}", "Review only.");
    try testing.expectEqualStrings("Review only.", try systemPrompt(arena, &replace, "BASE"));
    const empty = try testParse(arena, .home, "{\"description\": \"x\", \"prompt\": \"replace\"}", "\n");
    try testing.expectEqualStrings("BASE", try systemPrompt(arena, &empty, "BASE"));
}

test "a mod profile ignores permission_mode with mod_cannot_set_permissions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const profile = try testParse(arena_state.allocator(), .mod,
        \\{"description": "Mod agent", "permission_mode": "yolo", "colour": "green"}
    , "");
    try testing.expect(profile.permission_mode == null);
    try testing.expectEqual(types.PermissionMode.ask, permissionMode(&profile, .ask));
    try testing.expectEqual(@as(usize, 2), profile.ignored.len);
    try testing.expectEqualStrings("permission_mode", profile.ignored[0].key);
    try testing.expectEqual(IgnoredReason.mod_cannot_set_permissions, profile.ignored[0].reason);
    try testing.expectEqual(IgnoredReason.unknown_key, profile.ignored[1].reason);
}
