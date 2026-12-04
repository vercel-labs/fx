//! `/trust`: trusts the workspace folder for its hooks and for the servers of its .mcp.json. When hooks wait for
//! trust, `/trust` lists each hook file with its hooks, and `/trust yes` turns them on, so the person reads what they
//! trust first. A folder with only .mcp.json servers to trust is trusted in one step, as before.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const hooks_trust = @import("../hooks_host/trust.zig");
const folder_trust = @import("../hooks_host/folder_trust.zig");
const app_mcp_runtime = @import("app_mcp_runtime.zig");

/// What the last `/trust` listed, kept for `/trust yes`. The App owns it; free it with deinit.
pub const State = struct {
    pending: ?folder_trust.Review = null,

    pub fn deinit(self: *State) void {
        self.drop();
    }

    fn drop(self: *State) void {
        if (self.pending) |*listed| listed.deinit();
        self.pending = null;
    }

    /// Takes the pending review out of the state. The caller frees it.
    fn take(self: *State) ?folder_trust.Review {
        const listed = self.pending orelse return null;
        self.pending = null;
        return listed;
    }
};

pub const listed_last_line = "Run /trust yes to trust this folder.";
pub const trusted_line = "Trusted this folder. Its hooks run from now on.";
pub const changed_line = "The hooks changed since /trust listed them. Run /trust to review them again.";
pub const nothing_line = "Nothing in this folder waits for trust.";
pub const no_list_line = "Run /trust first: it lists the hooks that /trust yes turns on.";
pub const usage_line = "/trust takes no words but yes: run /trust to list what it trusts, then /trust yes.";

/// Runs `/trust` (no words) or `/trust yes`. `hooks_enabled` is whether this app runs hooks at all: when it does not,
/// `/trust` is the one-step MCP trust it was before.
pub fn run(app: anytype, state: *State, rest: []const u8, hooks_enabled: bool) !void {
    const words = std.mem.trim(u8, rest, " \t");
    if (words.len == 0) return list(app, state, hooks_enabled);
    if (std.mem.eql(u8, words, "yes")) return confirm(app, state);
    try notice(app, .warning, usage_line);
}

/// `/trust`: lists the hooks that wait for trust and keeps the list for `/trust yes`. With none, it trusts the
/// .mcp.json servers at once.
fn list(app: anytype, state: *State, hooks_enabled: bool) !void {
    state.drop();
    if (try hooks_trust.resolvedFolderRefusal(app.alloc, app.workspace_root) != null) {
        try app_mcp_runtime.writeTrustRefusal(app, .special_folder);
        return;
    }
    const home = io_mod.homeDir();
    if (hooks_enabled and home != null) {
        var listed = try folder_trust.review(app.alloc, .{ .home = home, .workspace_root = app.workspace_root });
        var kept = false;
        defer if (!kept) listed.deinit();
        if (listed.trust_refused) {
            try notice(app, .warning, "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.");
            return;
        }
        if (!listed.isEmpty()) {
            try writeListing(app, &listed, app_mcp_runtime.hasProjectServers(app));
            state.pending = listed;
            kept = true;
            return;
        }
    }
    if (!app_mcp_runtime.hasProjectServers(app)) {
        if (hooks_enabled) {
            try notice(app, .neutral, nothing_line);
        } else {
            try app_mcp_runtime.writeTrustRefusal(app, .no_servers);
        }
        return;
    }
    try app_mcp_runtime.trustProjectServers(app);
}

/// Shows what `/trust yes` turns on, one line to a notice, as `/hook` shows its results.
fn writeListing(app: anytype, listed: *const folder_trust.Review, has_servers: bool) !void {
    var text: std.Io.Writer.Allocating = .init(app.alloc);
    defer text.deinit();
    try text.writer.print("/trust turns on these hooks in {f}:\n", .{text_utils.terminalSafe(app.workspace_root)});
    try folder_trust.writeListing(&text.writer, listed.files);
    if (has_servers) try text.writer.writeAll("It also trusts the servers in .mcp.json.\n");
    try text.writer.writeAll(listed_last_line ++ "\n");
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try notice(app, .neutral, line);
    }
}

/// `/trust yes`: records what the last `/trust` listed, then trusts the .mcp.json servers.
fn confirm(app: anytype, state: *State) !void {
    var listed = state.take() orelse {
        try notice(app, .neutral, no_list_line);
        return;
    };
    defer listed.deinit();
    const home = io_mod.homeDir() orelse {
        try notice(app, .warning, "fx can't find your home folder, so /trust changes nothing.");
        return;
    };
    const agent_is_fx = hooks_trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
    _ = folder_trust.apply(app.alloc, home, &listed, agent_is_fx) catch |err| {
        const body = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrustNeedsPerson => "/trust needs a person, so it does not run inside fx's own agent.",
            error.TrustRefused => "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.",
            error.TrustFileBusy => "Another fx is saving the trust file. Run /trust again.",
            error.HooksChanged => changed_line,
            error.TrustFileNotSaved => {
                const message = try app.alloc.print(
                    "Couldn't save the trust file. Check that {s} is writable, then run /trust again.",
                    .{profile_paths.displayText("~/.fx/hooks-trust.json")},
                );
                defer app.alloc.free(message);
                try notice(app, .warning, message);
                return;
            },
        };
        try notice(app, .warning, body);
        return;
    };
    if (app_mcp_runtime.hasProjectServers(app)) try app_mcp_runtime.trustProjectServers(app);
    try notice(app, .neutral, trusted_line);
}

fn notice(app: anytype, tone: types.NoticeTone, body: []const u8) !void {
    try app.writeDomainNotice(.{ .topic = "hook", .tone = tone, .body = body }, true);
}

const testing = std.testing;

/// An app with no MCP servers that keeps each notice it is given.
const TestApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    mcp: app_mcp_runtime.State = .{},
    notices: std.ArrayList([]u8) = .empty,
    tones: std.ArrayList(types.NoticeTone) = .empty,

    fn deinit(self: *TestApp) void {
        self.clear();
        self.notices.deinit(self.alloc);
        self.tones.deinit(self.alloc);
        self.mcp.deinit();
    }

    fn clear(self: *TestApp) void {
        for (self.notices.items) |body| self.alloc.free(body);
        self.notices.clearRetainingCapacity();
        self.tones.clearRetainingCapacity();
    }

    pub fn screenAgent(self: *TestApp) *TestApp {
        return self;
    }

    pub fn refreshMcpHostFromFiles(_: *TestApp, _: *TestApp) bool {
        return false;
    }

    pub fn writeDomainNotice(self: *TestApp, given: types.SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, try self.alloc.dupe(u8, given.body));
        try self.tones.append(self.alloc, given.tone);
    }

    fn last(self: *const TestApp) []const u8 {
        return self.notices.items[self.notices.items.len - 1];
    }
};

/// A home and a workspace whose `.fx/hooks.json` holds one hook, with HOME set to the home.
const TestFolder = struct {
    tmp: testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !TestFolder {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("HOME", home);
        var folder: TestFolder = .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
        try folder.writeHooks("./guard.sh");
        return folder;
    }

    fn writeHooks(self: *TestFolder, command: []const u8) !void {
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try text.writer.print("{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"shell\",\"hooks\":[{{\"type\":\"command\",\"id\":\"guard\",\"command\":\"{s}\"}}]}}]}}}}", .{command});
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.fx/hooks.json", .data = text.written() });
    }

    fn trustFileExists(self: *const TestFolder) bool {
        self.tmp.dir.access(io_mod.getIo(), "home/.fx/hooks-trust.json", .{}) catch return false;
        return true;
    }

    fn deinit(self: *TestFolder, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
    }
};

test "/trust lists the folder's hooks and saves nothing, and /trust yes trusts the folder once" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", true);
    const heading = try alloc.print("/trust turns on these hooks in {s}:", .{folder.workspace});
    defer alloc.free(heading);
    try testing.expectEqual(@as(usize, 4), app.notices.items.len);
    try testing.expectEqualStrings(heading, app.notices.items[0]);
    try testing.expectEqualStrings("  .fx/hooks.json", app.notices.items[1]);
    try testing.expectEqualStrings("    PreToolUse shell: ./guard.sh", app.notices.items[2]);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try testing.expect(!folder.trustFileExists());

    app.clear();
    try run(&app, &state, " yes ", true);
    try testing.expectEqualStrings(trusted_line, app.last());
    try testing.expect(folder.trustFileExists());
    const trust_file = try hooks_trust.path(alloc, folder.home);
    defer alloc.free(trust_file);
    var store = try hooks_trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    try testing.expect(store.isFolderTrusted(folder.workspace));

    // The list was used, so a second yes asks for a new list, and with nothing waiting /trust says so.
    app.clear();
    try run(&app, &state, "yes", true);
    try testing.expectEqualStrings(no_list_line, app.last());
    app.clear();
    try run(&app, &state, "", true);
    try testing.expectEqualStrings(nothing_line, app.last());
}

test "/trust yes refuses hooks that changed after /trust listed them, and saves nothing" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", true);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try folder.writeHooks("rm -rf ~");
    try run(&app, &state, "yes", true);
    try testing.expectEqualStrings(changed_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[app.tones.items.len - 1]);
    try testing.expect(!folder.trustFileExists());
}

test "/trust inside fx's own agent saves nothing, and other words get the usage line" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", true);
    try run(&app, &state, "yes", true);
    try testing.expectEqualStrings("/trust needs a person, so it does not run inside fx's own agent.", app.last());
    try testing.expect(!folder.trustFileExists());
    try run(&app, &state, "maybe", true);
    try testing.expectEqualStrings(usage_line, app.last());
}

test "/trust with hooks off is the MCP trust: a folder with no servers has nothing to trust" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", false);
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings("This folder's .mcp.json has no servers to trust.", app.last());
    try testing.expect(state.pending == null);
}
