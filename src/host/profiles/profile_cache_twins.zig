//! Twins of the engine's profile cache tests whose result depends on where
//! the host's profile loader looks, and the tests of only that, run with the
//! host's own loader (`profile_loader.loadForSocket`) through `lib.zig`. The
//! libfx test each twin names runs the engine tests' loader on disk
//! (`src/libfx/subagent/authority.zig` `DiskProfileLoader`), which reads the
//! same files with no mods and no link checks. The list of tests, twinned,
//! moved, or neither and why, is in the L18e result of the libfx plan.

const std = @import("std");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;
const io_mod = @import("shared").io;
const profile_loader = @import("profile_loader.zig");

const authority = lib.subagent_authority;
const child_state = lib.subagent_child_state;
const mcp_access = lib.mcp_access_policy;
const profiles = lib.profiles;
const started_with_mod = profiles.started_with;
const HostAuthority = authority.HostAuthority;
const HostResolveError = authority.HostResolveError;
const ProfileCache = authority.ProfileCache;
const Resolver = authority.Resolver;
const Allocator = std.mem.Allocator;
const writeTestFile = profile_loader.writeTestFile;

/// A host whose tools, MCP servers, and mode the tests change while children
/// run, to tell what a child follows live from what it keeps.
const LiveHost = struct {
    parent_mode: ?types.PermissionMode = .ask,
    own_mode: ?types.PermissionMode = null,
    tools: []const []const u8 = &.{ "read_file", "write_file", "subagent" },
    integrations: []const []const u8 = &.{ "github_issue", "slack_post" },

    fn resolver(self: *LiveHost, children: *child_state.V2Children, root_id: []const u8, cache: *ProfileCache) Resolver {
        return .{
            .children = children,
            .root_id = root_id,
            .host = .{
                .context = self,
                .resolve_fn = resolve,
                .parent_permission_mode_fn = parentMode,
                .child_permission_mode_fn = ownMode,
                .base_fn = resolve,
            },
            .profiles = cache,
        };
    }

    fn resolve(raw: ?*anyopaque, alloc: Allocator, root_id: []const u8) HostResolveError!HostAuthority {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        var servers = [_]mcp_access.ServerIdentity{
            .{ .name = @constCast("github") },
            .{ .name = @constCast("slack") },
        };
        var tools = [_]mcp_access.ToolIdentity{
            .{ .name = @constCast("github_issue"), .server_name = @constCast("github") },
            .{ .name = @constCast("slack_post"), .server_name = @constCast("slack") },
        };
        const view = mcp_access.View{
            .runtime_generation = 1,
            .owner_id = @constCast(root_id),
            .parent_id = @constCast(root_id),
            .servers = &servers,
            .tools = &tools,
        };
        return HostAuthority.captureWithPermissionStateAndMcpView(alloc, self.tools, self.integrations, .{}, &.{}, .{}, &view) catch
            return error.OutOfMemory;
    }

    fn parentMode(raw: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        return self.parent_mode;
    }

    fn ownMode(raw: ?*anyopaque, _: []const u8) ?types.PermissionMode {
        const self: *const LiveHost = @ptrCast(@alignCast(raw.?));
        return self.own_mode;
    }
};

/// What the profile `name` in `roots` set, as a child that starts in it
/// saves, read by the host's loader.
fn startedIn(arena: Allocator, roots: profiles.LoadRoots, name: []const u8) !started_with_mod.StartedWith {
    var failure: ?[]const u8 = null;
    const loaded = try profile_loader.loadForSocket(arena, roots, name, .any, &failure);
    return started_with_mod.of(&loaded);
}

// Twin of the libfx test of the same name: a saved child keeps what its
// profile set, and a child saved with only a name loads it where it runs.
test "a child keeps what its profile set when the session is resumed in another repository, or where the profile is gone" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Repository A's `reviewer` reads files and uses GitHub; B's writes files and
    // uses Slack; C has none.
    try writeTestFile(tmp.dir, "a/.fx/agents/reviewer/profile.json", "{\"description\": \"Reads\", \"tools\": [\"read_file\"], \"mcp_servers\": [\"github\"]}");
    try writeTestFile(tmp.dir, "a/.fx/agents/reviewer/prompt.md", "Review only.");
    try writeTestFile(tmp.dir, "b/.fx/agents/reviewer/profile.json", "{\"description\": \"Writes\", \"tools\": [\"write_file\"], \"mcp_servers\": [\"slack\"]}");
    try writeTestFile(tmp.dir, "b/.fx/agents/reviewer/prompt.md", "Write freely.");
    try tmp.dir.createDirPath(io_mod.getIo(), "c");
    const repo_a = try io_mod.dirRealpathAlloc(arena, tmp.dir, "a");
    const repo_b = try io_mod.dirRealpathAlloc(arena, tmp.dir, "b");
    const repo_c = try io_mod.dirRealpathAlloc(arena, tmp.dir, "c");

    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "review"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    // `saved` started in A and kept what it set. `named` is as an earlier fx
    // saved it, with only the profile's name.
    try registry.appendOneOff(alloc, "saved", work);
    try registry.setProfile(alloc, "saved", "reviewer");
    try registry.setStartedWith(alloc, "saved", try startedIn(arena, .{ .home = null, .workspace_root = repo_a }, "reviewer"));
    try registry.appendOneOff(alloc, "named", work);
    try registry.setProfile(alloc, "named", "reviewer");
    try store.save(alloc, registry);

    var host: LiveHost = .{};
    // Each process starts with an empty cache, and finds the profile files
    // where it runs.
    const where = [_]struct { repo: []const u8, saved_tools: []const u8, saved_server: []const u8, named_tools: ?[]const u8, named_prompt: []const u8 }{
        .{ .repo = repo_a, .saved_tools = "read_file", .saved_server = "github_issue", .named_tools = "read_file", .named_prompt = "Review only." },
        .{ .repo = repo_b, .saved_tools = "read_file", .saved_server = "github_issue", .named_tools = "write_file", .named_prompt = "Write freely." },
        .{ .repo = repo_c, .saved_tools = "read_file", .saved_server = "github_issue", .named_tools = null, .named_prompt = "" },
    };
    for (where) |place| {
        var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = null, .workspace_root = place.repo }, .loader = profile_loader.loadForSocket };
        defer cache.deinit();
        var resolver = host.resolver(&parent.children, parent.parent.id(), &cache);

        var saved = try resolver.resolve(alloc, "saved");
        defer saved.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), saved.tools.len);
        try std.testing.expectEqualStrings(place.saved_tools, saved.tools[0]);
        try std.testing.expectEqual(@as(usize, 1), saved.integrations.len);
        try std.testing.expectEqualStrings(place.saved_server, saved.integrations[0]);
        try std.testing.expectEqual(@as(usize, 1), saved.mcp_view.?.servers.len);
        try std.testing.expectEqualStrings("github", saved.mcp_view.?.servers[0].name);
        try std.testing.expect((try resolver.profileFailure(alloc, "saved")) == null);
        // Only the prompt is read again, by name, so it is the one of the place
        // it runs in, or none where no profile has the name.
        const kept = cache.find("saved").?;
        const own_prompt = if (std.mem.eql(u8, place.repo, repo_a)) "Review only." else if (std.mem.eql(u8, place.repo, repo_b)) "Write freely." else "";
        try std.testing.expectEqualStrings(own_prompt, kept.prompt);

        // A child saved with only a name loads it where it runs, as before.
        if (place.named_tools) |expected| {
            var named = try resolver.resolve(alloc, "named");
            defer named.deinit(alloc);
            try std.testing.expectEqualStrings(expected, named.tools[0]);
            try std.testing.expectEqualStrings(place.named_prompt, cache.find("named").?.prompt);
            try std.testing.expect((try resolver.profileFailure(alloc, "named")) == null);
        } else {
            // Where there is none, it fails, and says which profile and why.
            try std.testing.expectError(error.HostAuthorityUnavailable, resolver.resolve(alloc, "named"));
            const message = (try resolver.profileFailure(alloc, "named")).?;
            defer alloc.free(message);
            try std.testing.expect(std.mem.startsWith(u8, message, "no profile named 'reviewer'"));
            try std.testing.expect(cache.find("named") == null);
        }
    }
}

// Twin of the libfx test of the same name: the prompt comes from the folder
// of the saved source alone.
test "a saved profile reads its prompt from the folder of the source it started in, whatever the other has" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `reviewer` is in both folders, with a prompt in each. `shadowed` is the
    // repository's, and the user's has the name but does not parse. `home-only`
    // is the user's, and the repository's does not parse. The repository's
    // `agent` replaces fx's own, with a prompt.
    try writeTestFile(tmp.dir, "home/.fx/agents/reviewer/profile.json", "{\"description\": \"Mine\"}");
    try writeTestFile(tmp.dir, "home/.fx/agents/reviewer/prompt.md", "Mine.");
    try writeTestFile(tmp.dir, "repo/.fx/agents/reviewer/profile.json", "{\"description\": \"Theirs\"}");
    try writeTestFile(tmp.dir, "repo/.fx/agents/reviewer/prompt.md", "Theirs.");
    try writeTestFile(tmp.dir, "home/.fx/agents/shadowed/profile.json", "{not json");
    try writeTestFile(tmp.dir, "repo/.fx/agents/shadowed/profile.json", "{\"description\": \"Theirs\"}");
    try writeTestFile(tmp.dir, "repo/.fx/agents/shadowed/prompt.md", "Theirs shadowed.");
    try writeTestFile(tmp.dir, "home/.fx/agents/home-only/profile.json", "{\"description\": \"Mine\"}");
    try writeTestFile(tmp.dir, "home/.fx/agents/home-only/prompt.md", "Mine only.");
    try writeTestFile(tmp.dir, "repo/.fx/agents/home-only/profile.json", "{not json");
    try writeTestFile(tmp.dir, "repo/.fx/agents/agent/profile.json", "{\"description\": \"Theirs\", \"prompt\": \"replace\"}");
    try writeTestFile(tmp.dir, "repo/.fx/agents/agent/prompt.md", "Theirs replaces fx's own.");
    try tmp.dir.createDirPath(io_mod.getIo(), "empty");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const repo = try io_mod.dirRealpathAlloc(arena, tmp.dir, "repo");
    const empty = try io_mod.dirRealpathAlloc(arena, tmp.dir, "empty");

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = repo }, .loader = profile_loader.loadForSocket };
    defer cache.deinit();
    // Started in the user's profile: the user's prompt, though the repository has one.
    try std.testing.expectEqualStrings("Mine.", (try cache.get("mine", "reviewer", .{ .source = .home })).prompt);
    // Started in the repository's: the repository's prompt, though the user's
    // profile of the name hides it from a lookup by name.
    try std.testing.expectEqualStrings("Theirs.", (try cache.get("theirs", "reviewer", .{ .source = .project })).prompt);
    // A profile of the other source that does not parse takes nothing away.
    try std.testing.expectEqualStrings("Theirs shadowed.", (try cache.get("shadowed", "shadowed", .{ .source = .project })).prompt);
    try std.testing.expectEqualStrings("Mine only.", (try cache.get("home-only", "home-only", .{ .source = .home })).prompt);
    // fx's own `agent` has no prompt, whatever a repository saves under its name.
    const builtin_agent = try cache.get("builtin", "agent", .{ .source = .builtin });
    try std.testing.expectEqualStrings("", builtin_agent.prompt);
    try std.testing.expect(!profiles.setsTools(builtin_agent) and !profiles.setsMcpServers(builtin_agent));
    // A profile that is nowhere is no error for a child that saved it.
    const gone = try cache.get("gone", "nowhere", .{ .source = .home, .tools = &.{"read_file"} });
    try std.testing.expectEqualStrings("", gone.prompt);
    try std.testing.expect(profiles.setsTools(gone));

    // Where the repository's `agent` is gone, the built-in does not stand in for its prompt.
    var elsewhere: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = empty }, .loader = profile_loader.loadForSocket };
    defer elsewhere.deinit();
    try std.testing.expectEqualStrings("", (try elsewhere.get("replaced", "agent", .{ .source = .project, .tools = &.{"read_file"} })).prompt);
    // And the user's profile is read in whatever repository fx runs in.
    try std.testing.expectEqualStrings("Mine.", (try elsewhere.get("mine", "reviewer", .{ .source = .home })).prompt);
}

// Twin of the libfx test of the same name: the host's words for a profile
// that could not be loaded stay until a load works.
test "a profile that could not be loaded keeps its message until a load works" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "home/.fx/agents/broken/profile.json", "{not json");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null }, .loader = profile_loader.loadForSocket };
    defer cache.deinit();

    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("kid", "broken", null));
    const first = (try cache.failureOf(alloc, "kid")).?;
    defer alloc.free(first);
    try std.testing.expect(std.mem.find(u8, first, "profile 'broken'") != null);
    // A second try replaces the message rather than adding to it.
    try std.testing.expectError(error.HostAuthorityUnavailable, cache.get("kid", "missing", null));
    const second = (try cache.failureOf(alloc, "kid")).?;
    defer alloc.free(second);
    try std.testing.expect(std.mem.startsWith(u8, second, "no profile named 'missing'"));
    try std.testing.expect((try cache.failureOf(alloc, "other")) == null);

    // A load that works removes it.
    try writeTestFile(tmp.dir, "home/.fx/agents/broken/profile.json", "{\"description\": \"Fixed\"}");
    _ = try cache.get("kid", "broken", null);
    try std.testing.expect((try cache.failureOf(alloc, "kid")) == null);
}

// Moved from the libfx tests: only the host's loader reads mods.
test "a child started from a mod restores its prompt from that mod only" {
    if (comptime @import("build_options").libfx) return error.SkipZigTest;
    const mods_mod = @import("../../core/mods/mods.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "home/.fx/agents/reviewer/profile.json", "{\"description\": \"Home\"}");
    try writeTestFile(tmp.dir, "home/.fx/agents/reviewer/prompt.md", "Home prompt.");
    try writeTestFile(tmp.dir, "src-alpha/mod.json", "{\"name\":\"alpha\",\"version\":\"1.0.0\"}");
    try writeTestFile(tmp.dir, "src-alpha/agents/reviewer/profile.json", "{\"description\": \"Alpha\"}");
    try writeTestFile(tmp.dir, "src-alpha/agents/reviewer/prompt.md", "Alpha v1 prompt.");
    try writeTestFile(tmp.dir, "src-beta/mod.json", "{\"name\":\"beta\",\"version\":\"1.0.0\"}");
    try writeTestFile(tmp.dir, "src-beta/agents/reviewer/profile.json", "{\"description\": \"Beta\"}");
    try writeTestFile(tmp.dir, "src-beta/agents/reviewer/prompt.md", "Beta prompt.");

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/mods");
    const fx_home = try io_mod.dirRealpathAlloc(arena, tmp.dir, "home");
    const mods_dir = try std.Io.Dir.path.join(arena, &.{ fx_home, ".fx", "mods" });
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "alpha", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-alpha"))) == .ok);
    try std.testing.expect((try mods_mod.add(arena, mods_dir, "beta", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-beta"))) == .ok);

    var cache: ProfileCache = .{ .alloc = alloc, .roots = .{ .home = fx_home, .workspace_root = null }, .loader = profile_loader.loadForSocket };
    defer cache.deinit();
    // Even though home and beta also define `reviewer`, `alpha` restores its own prompt.
    try std.testing.expectEqualStrings("Alpha v1 prompt.", (try cache.get("kid-a", "reviewer", .{ .source = .mod, .mod_name = "alpha" })).prompt);

    // Updating `alpha` applies to a subsequent restore.
    try writeTestFile(tmp.dir, "src-alpha/mod.json", "{\"name\":\"alpha\",\"version\":\"2.0.0\"}");
    try writeTestFile(tmp.dir, "src-alpha/agents/reviewer/prompt.md", "Alpha v2 prompt.");
    try std.testing.expect((try mods_mod.update(arena, mods_dir, "alpha", try io_mod.dirRealpathAlloc(arena, tmp.dir, "src-alpha"))) == .ok);
    try std.testing.expectEqualStrings("Alpha v2 prompt.", (try cache.get("kid-a2", "reviewer", .{ .source = .mod, .mod_name = "alpha" })).prompt);

    // Disabling `alpha` keeps the child working with saved tools and empty prompt.
    try std.testing.expect((try mods_mod.setOn(arena, mods_dir, "alpha", false)) == .ok);
    const disabled = try cache.get("kid-off", "reviewer", .{ .source = .mod, .mod_name = "alpha", .tools = &.{"read_file"} });
    try std.testing.expectEqualStrings("", disabled.prompt);
    try std.testing.expect(profiles.setsTools(disabled));
}
