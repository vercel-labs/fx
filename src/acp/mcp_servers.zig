const std = @import("std");
const acp_types = @import("types.zig");
const builtin_tools = @import("../builtins/tools.zig");
const mcp_contract = @import("../core/mcp/mcp_contract.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const io_mod = @import("../core/shared/io.zig");
const build_options = @import("build_options");
const http_config = @import("../core/mcp/http_config.zig");
const elicitation = @import("../core/mcp/elicitation.zig");
const tool_mcp_runtime = @import("../core/tooling/tool_mcp_runtime.zig");
const profile_paths = @import("../core/shared/profile_paths.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../core/mods/mods.zig");

const Allocator = std.mem.Allocator;

pub const ParseError = Allocator.Error || error{
    MissingParams,
    InvalidParams,
    InvalidMcpServers,
    InvalidMcpServer,
    MissingServerName,
    InvalidServerName,
    MissingCommand,
    InvalidCommand,
    CommandNotAbsolute,
    MissingArgs,
    InvalidArgs,
    MissingEnv,
    InvalidEnv,
    MissingUrl,
    InvalidUrl,
    MissingHeaders,
    InvalidHeaders,
    InvalidTransport,
    MissingServerId,
    InvalidServerId,
};

const max_server_id_bytes: usize = 256;

pub const OwnedServerConfigs = struct {
    items: std.ArrayList(mcp_contract.McpServerConfig) = .empty,
    /// What fx skipped from the profile and the project, as a host holds it: the notes `/mcp list` shows. Owned, in
    /// `alloc`; `prepare` and `reloadHost` give a host its own copy.
    notes: []const []const u8 = &.{},
    mod_pins: if (build_options.libfx) struct {} else ?mods_mod.ModPins = if (build_options.libfx) .{} else null,
    mods_root: if (build_options.libfx) struct {} else ?[]u8 = if (build_options.libfx) .{} else null,

    pub fn deinit(self: *OwnedServerConfigs, alloc: Allocator) void {
        for (self.items.items) |*config| config.deinit(alloc);
        self.items.deinit(alloc);
        for (self.notes) |note| alloc.free(note);
        alloc.free(self.notes);
        if (comptime !build_options.libfx) {
            if (self.mod_pins) |*pins| pins.deinit(alloc);
            if (self.mods_root) |root| alloc.free(root);
        }
        self.* = undefined;
    }

    /// Keeps `notes`, which the caller made in `alloc`, replacing any earlier ones.
    pub fn setNotes(self: *OwnedServerConfigs, alloc: Allocator, notes: []const []const u8) void {
        for (self.notes) |note| alloc.free(note);
        alloc.free(self.notes);
        self.notes = notes;
    }
};

fn copyNotes(alloc: Allocator, notes: []const []const u8) Allocator.Error![]const []const u8 {
    const copy = try alloc.alloc([]const u8, notes.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |note| alloc.free(note);
        alloc.free(copy);
    }
    for (notes, copy) |note, *out| {
        out.* = try alloc.dupe(u8, note);
        made += 1;
    }
    return copy;
}

pub const Preparation = union(enum) {
    /// The session supplied no servers.
    none,
    host: *mcp_host.Host,
    failed: []u8,

    pub fn deinit(self: *Preparation, alloc: Allocator) void {
        switch (self.*) {
            .none => {},
            .host => |h| h.destroy(),
            .failed => |message| alloc.free(message),
        }
        self.* = undefined;
    }

    pub fn takeHost(self: *Preparation) ?*mcp_host.Host {
        return switch (self.*) {
            .host => |h| blk: {
                self.* = .none;
                break :blk h;
            },
            .none => null,
            .failed => unreachable,
        };
    }
};

/// Parses the authoritative ACP `mcpServers` list into owned core configs.
/// An omitted list is authoritative empty. The returned configs must be
/// deinitialized or moved into `prepare`.
pub fn parse(alloc: Allocator, params_raw: ?[]const u8) ParseError!OwnedServerConfigs {
    const params = params_raw orelse return error.MissingParams;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidParams;

    const servers_value = parsed.value.object.get("mcpServers") orelse return .{};
    if (servers_value != .array) return error.InvalidMcpServers;

    var configs: OwnedServerConfigs = .{};
    errdefer configs.deinit(alloc);
    try configs.items.ensureTotalCapacity(alloc, servers_value.array.items.len);
    for (servers_value.array.items) |server_value| {
        var config: mcp_contract.McpServerConfig = undefined;
        try parseServerInto(&config, alloc, server_value);
        configs.items.appendAssumeCapacity(config);
    }
    return configs;
}

/// Parses the authoritative ACP `session/resume` MCP server list.
pub fn parseResume(alloc: Allocator, params_raw: ?[]const u8) ParseError!OwnedServerConfigs {
    return parse(alloc, params_raw);
}

/// The invalid-params message when two of the session's servers share a
/// name, whose tools would share one exposed name; null when every name is
/// unique. Caller owns the message.
pub fn duplicateNameMessage(alloc: Allocator, configs: *const OwnedServerConfigs) Allocator.Error!?[]u8 {
    const items = configs.items.items;
    for (items, 0..) |config, i| {
        for (items[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, config.name))
                return try alloc.print("MCP server names must be unique: {s} appears more than once", .{config.name});
        }
    }
    return null;
}

/// Starts a host for the session's servers; each server starts when the
/// model first needs it. A failed result owns its rendered diagnostic.
pub fn prepare(
    alloc: Allocator,
    configs: *const OwnedServerConfigs,
    /// The session's workspace, whose `.mcp.json` servers keep their own logins.
    workspace_root: []const u8,
    questions: elicitation.Capabilities,
    url_completions: ?tool_mcp_runtime.LegacyUrlCompletionSink,
) Allocator.Error!Preparation {
    // A host with no servers still carries the notes saying why, as the terminal app's does.
    if (configs.items.items.len == 0 and configs.notes.len == 0) return .none;
    const home = io_mod.homeDir() orelse return .{ .failed = try alloc.dupe(u8, "MCP servers: " ++ io_mod.no_home_dir_reason ++ ".") };
    // Read only while the host starts.
    var inherited = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try alloc.print("MCP servers could not read the environment: {s}", .{@errorName(err)}) },
    };
    defer inherited.deinit();
    // Servers shared with other fx sessions live under the profile's folder;
    // when it can't be named, each server stays in this process.
    const fx_home: ?[]u8 = profile_paths.rootDir(alloc, home) catch |err| blk: {
        debug_trace.logf("mcp", "MCP servers run in this session reason=no fx home err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        break :blk null;
    };
    defer if (fx_home) |path| alloc.free(path);
    var cloned_pins = cloneModPins(alloc, configs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("mcp", "ACP mod MCP pins not cloned err={s}", .{@errorName(err)});
            return .{ .failed = try alloc.print("MCP servers from mods could not be pinned: {s}", .{@errorName(err)}) };
        },
    };
    defer if (comptime !build_options.libfx) if (cloned_pins) |*p| p.deinit(alloc);
    const h = mcp_host.Host.create(alloc, io_mod.getIo(), configs.items.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = workspace_root,
        .questions = questions,
        .url_completions = url_completions,
        .idle_ms = mcp_host.idleMs(),
        .share = if (fx_home) |path| .{ .fx_home = path } else null,
        .mod_pins = if (build_options.libfx) .{} else if (cloned_pins != null) &cloned_pins.? else null,
        .mods_root = if (build_options.libfx) .{} else configs.mods_root,
    }, builtin_tools.registry) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = try alloc.print("MCP servers could not start: {s}", .{@errorName(err)}) },
    };
    h.notes = copyNotes(alloc, configs.notes) catch |err| {
        h.destroy();
        return err;
    };
    for (h.notes) |note| debug_trace.logf("mcp", "MCP config note: {s}", .{note});
    return .{ .host = h };
}

fn cloneModPins(
    alloc: Allocator,
    configs: *const OwnedServerConfigs,
) !if (build_options.libfx) struct {} else ?mods_mod.ModPins {
    if (comptime build_options.libfx) return .{};
    if (configs.mod_pins) |*p| return try p.clone(alloc, mods_mod.realModPinsOps());
    return null;
}

/// Applies `configs` to a running host where it stands, as the terminal app's
/// reload does (`Host.reload`). A server whose config is the same keeps
/// running with its connection and calls. A removed or changed one stops, and
/// its calls end cancelled. An added one starts when the model first needs it.
/// Threads that use the host meanwhile are safe.
pub fn reloadHost(alloc: Allocator, host: *mcp_host.Host, configs: *const OwnedServerConfigs) !void {
    // Read only while the host reloads.
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    var cloned_pins = cloneModPins(host.gpa, configs) catch |err| {
        debug_trace.logf("mcp", "ACP mod MCP pins not cloned for reload err={s}", .{@errorName(err)});
        return err;
    };
    defer if (comptime !build_options.libfx) if (cloned_pins) |*p| p.deinit(host.gpa);
    // The host owns these from here, also when the reload fails.
    try host.reloadWithPins(
        configs.items.items,
        &inherited,
        try copyNotes(alloc, configs.notes),
        if (build_options.libfx) .{} else if (cloned_pins != null) &cloned_pins.? else null,
        if (build_options.libfx) .{} else configs.mods_root,
    );
}

pub fn parseErrorMessage(err: ParseError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "Out of memory",
        error.MissingParams => "Missing params",
        error.InvalidParams => "Invalid params",
        error.InvalidMcpServers => "mcpServers must be an array",
        error.InvalidMcpServer => "Each mcpServers entry must be an object",
        error.MissingServerName => "Each MCP server requires name",
        error.InvalidServerName => "MCP server name must be a non-empty string",
        error.MissingCommand => "Each stdio MCP server requires command",
        error.InvalidCommand => "MCP server command must be a non-empty string",
        error.CommandNotAbsolute => "MCP server command must be an absolute executable path",
        error.MissingArgs => "Each stdio MCP server requires args",
        error.InvalidArgs => "MCP server args must be an array of strings",
        error.MissingEnv => "Each stdio MCP server requires env",
        error.InvalidEnv => "MCP server env must be an array of name/value string entries",
        error.MissingUrl => "Each HTTP MCP server requires url",
        error.InvalidUrl => "MCP server url must be a valid HTTPS or explicit loopback HTTP endpoint",
        error.MissingHeaders => "Each HTTP MCP server requires headers",
        error.InvalidHeaders => "MCP server headers must be valid unique name/value string entries",
        error.InvalidTransport => "Unsupported MCP server transport",
        error.MissingServerId => "Each ACP MCP server requires serverId",
        error.InvalidServerId => "MCP server serverId must be a non-empty string of at most 256 bytes",
    };
}

// Keep fallible config construction behind caller-owned storage so error
// returns do not materialize the complete config payload.
noinline fn parseServerInto(
    out: *mcp_contract.McpServerConfig,
    alloc: Allocator,
    server_value: std.json.Value,
) ParseError!void {
    if (server_value != .object) return error.InvalidMcpServer;
    const object = server_value.object;

    const name_value = object.get("name") orelse return error.MissingServerName;
    if (name_value != .string or name_value.string.len == 0) {
        return error.InvalidServerName;
    }

    if (object.get("type")) |transport_value| {
        if (transport_value != .string) return error.InvalidTransport;
        if (std.mem.eql(u8, transport_value.string, "acp")) {
            return parseAcpServerInto(out, alloc, object, name_value.string);
        }
        const transport: mcp_contract.McpTransport =
            if (std.mem.eql(u8, transport_value.string, "http"))
                .http
            else if (std.mem.eql(u8, transport_value.string, "sse"))
                .sse
            else
                return error.InvalidTransport;
        return parseRemoteServerInto(
            out,
            alloc,
            object,
            name_value.string,
            transport,
        );
    }

    const command_value = object.get("command") orelse return error.MissingCommand;
    if (command_value != .string or command_value.string.len == 0) {
        return error.InvalidCommand;
    }
    if (!std.Io.Dir.path.isAbsolute(command_value.string)) {
        return error.CommandNotAbsolute;
    }
    const args_value = object.get("args") orelse return error.MissingArgs;
    const env_value = object.get("env") orelse return error.MissingEnv;

    const owned_name = try alloc.dupe(u8, name_value.string);
    errdefer alloc.free(owned_name);
    const owned_command = try alloc.dupe(u8, command_value.string);
    errdefer alloc.free(owned_command);
    const owned_args = try parseArgs(alloc, args_value);
    errdefer mcp_contract.freeOwnedStrings(alloc, owned_args);
    const owned_env = try parseEnv(alloc, env_value);
    errdefer mcp_contract.freeEnvVars(alloc, owned_env);

    out.* = .{
        .name = owned_name,
        .source = .acp,
        .scope = .acp_session,
        .required = true,
        .always_loaded = alwaysLoadedPreference(object),
        .shared = sharedPreference(object),
        .command = owned_command,
        .args = owned_args,
        .env = owned_env,
    };
}

/// A server the client supplies for a session is relevant to that session, so
/// its tools stay advertised on every turn unless the client sets
/// `_meta.fx.alwaysLoaded` to false.
fn alwaysLoadedPreference(object: std.json.ObjectMap) bool {
    return acp_types.fxMetaBool(object, "alwaysLoaded") orelse true;
}

/// The client's server is shared with other sessions whose launch config
/// matches, unless it sets `_meta.fx.shared` to false because it keeps state
/// per client.
fn sharedPreference(object: std.json.ObjectMap) bool {
    return acp_types.fxMetaBool(object, "shared") orelse true;
}

/// MCP over ACP, a draft ACP proposal fx doesn't speak: the server is kept,
/// so the model's server catalog says why it is unavailable.
fn parseAcpServerInto(
    out: *mcp_contract.McpServerConfig,
    alloc: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
) ParseError!void {
    const server_id_value = object.get("serverId") orelse return error.MissingServerId;
    if (server_id_value != .string or server_id_value.string.len == 0 or
        server_id_value.string.len > max_server_id_bytes)
    {
        return error.InvalidServerId;
    }
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const owned_server_id = try alloc.dupe(u8, server_id_value.string);
    errdefer alloc.free(owned_server_id);
    const owned_url = try alloc.print("acp:{s}", .{server_id_value.string});

    out.* = .{
        .name = owned_name,
        .source = .acp,
        .scope = .acp_session,
        .required = false,
        .always_loaded = alwaysLoadedPreference(object),
        .shared = sharedPreference(object),
        .acp_server_id = owned_server_id,
        .transport = .http,
        .url = owned_url,
    };
}

fn parseRemoteServerInto(
    out: *mcp_contract.McpServerConfig,
    alloc: Allocator,
    object: std.json.ObjectMap,
    name: []const u8,
    transport: mcp_contract.McpTransport,
) ParseError!void {
    const url_value = object.get("url") orelse return error.MissingUrl;
    if (url_value != .string or url_value.string.len == 0) return error.InvalidUrl;
    http_config.validateEndpoint(url_value.string) catch return error.InvalidUrl;

    const headers_value = object.get("headers") orelse return error.MissingHeaders;
    const headers = try parseHttpHeaders(alloc, headers_value);
    errdefer mcp_contract.freeHttpHeaders(alloc, headers);

    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const owned_url = try alloc.dupe(u8, url_value.string);

    out.* = .{
        .name = owned_name,
        .source = .acp,
        .scope = .acp_session,
        .required = true,
        .always_loaded = alwaysLoadedPreference(object),
        .shared = sharedPreference(object),
        .transport = transport,
        .url = owned_url,
        .headers = headers,
    };
}

fn parseHttpHeaders(
    alloc: Allocator,
    headers_value: std.json.Value,
) ParseError![]mcp_contract.McpHttpHeader {
    if (headers_value != .array) return error.InvalidHeaders;
    if (headers_value.array.items.len == 0) return &.{};

    const headers = try alloc.alloc(
        mcp_contract.McpHttpHeader,
        headers_value.array.items.len,
    );
    var owned_count: usize = 0;
    errdefer {
        for (headers[0..owned_count]) |header| {
            alloc.free(header.name);
            alloc.free(header.value);
        }
        alloc.free(headers);
    }

    for (headers_value.array.items, 0..) |header_value, index| {
        if (header_value != .object) return error.InvalidHeaders;
        const name_value = header_value.object.get("name") orelse return error.InvalidHeaders;
        const value_value = header_value.object.get("value") orelse return error.InvalidHeaders;
        if (name_value != .string or value_value != .string) return error.InvalidHeaders;

        const owned_name = try alloc.dupe(u8, name_value.string);
        errdefer alloc.free(owned_name);
        const owned_value = try alloc.dupe(u8, value_value.string);
        headers[index] = .{ .name = owned_name, .value = owned_value };
        owned_count += 1;
    }

    http_config.validateStaticHeaders(headers) catch return error.InvalidHeaders;
    return headers;
}

fn parseArgs(alloc: Allocator, args_value: std.json.Value) ParseError![]const []const u8 {
    if (args_value != .array) return error.InvalidArgs;
    if (args_value.array.items.len == 0) return &.{};

    const args = try alloc.alloc([]const u8, args_value.array.items.len);
    var owned_count: usize = 0;
    errdefer {
        for (args[0..owned_count]) |arg| alloc.free(arg);
        alloc.free(args);
    }
    for (args_value.array.items, 0..) |arg_value, index| {
        if (arg_value != .string) return error.InvalidArgs;
        args[index] = try alloc.dupe(u8, arg_value.string);
        owned_count += 1;
    }
    return args;
}

fn parseEnv(alloc: Allocator, env_value: std.json.Value) ParseError![]mcp_contract.McpEnvVar {
    if (env_value != .array) return error.InvalidEnv;
    if (env_value.array.items.len == 0) return &.{};

    const env = try alloc.alloc(mcp_contract.McpEnvVar, env_value.array.items.len);
    var owned_count: usize = 0;
    errdefer {
        for (env[0..owned_count]) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        alloc.free(env);
    }
    for (env_value.array.items, 0..) |entry_value, index| {
        if (entry_value != .object) return error.InvalidEnv;
        const name_value = entry_value.object.get("name") orelse return error.InvalidEnv;
        const value_value = entry_value.object.get("value") orelse return error.InvalidEnv;
        if (name_value != .string or name_value.string.len == 0 or value_value != .string) {
            return error.InvalidEnv;
        }
        const key = try alloc.dupe(u8, name_value.string);
        errdefer alloc.free(key);
        const value = try alloc.dupe(u8, value_value.string);
        env[index] = .{ .key = key, .value = value };
        owned_count += 1;
    }
    return env;
}

test "ACP MCP parser owns official stdio request fields" {
    const alloc = std.testing.allocator;
    var configs = try parse(alloc,
        \\{"cwd":"/tmp","mcpServers":[{"name":"fixture","command":"/usr/bin/node","args":["server.mjs","--flag"],"env":[{"name":"TOKEN","value":"secret"}]}]}
    );
    defer configs.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), configs.items.items.len);
    const config = configs.items.items[0];
    try std.testing.expectEqualStrings("fixture", config.name);
    try std.testing.expectEqualStrings("/usr/bin/node", try config.stdioCommand());
    try std.testing.expectEqual(@as(usize, 2), config.args.len);
    try std.testing.expectEqualStrings("server.mjs", config.args[0]);
    try std.testing.expectEqualStrings("--flag", config.args[1]);
    try std.testing.expectEqualStrings("TOKEN", config.env[0].key);
    try std.testing.expectEqualStrings("secret", config.env[0].value);
}

test "ACP MCP parser keeps supplied servers loaded unless meta opts out" {
    const alloc = std.testing.allocator;
    var configs = try parse(alloc,
        \\{"mcpServers":[
        \\{"name":"default","command":"/bin/a","args":[],"env":[]},
        \\{"name":"lazy","command":"/bin/b","args":[],"env":[],"_meta":{"fx":{"alwaysLoaded":false}}},
        \\{"type":"http","name":"remote","url":"https://example.com/mcp","headers":[],"_meta":{"fx":{"alwaysLoaded":"no"}}},
        \\{"type":"http","name":"remote_lazy","url":"https://example.com/mcp","headers":[],"_meta":{"fx":{"alwaysLoaded":false}}}
        \\]}
    );
    defer configs.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 4), configs.items.items.len);
    try std.testing.expect(configs.items.items[0].always_loaded);
    try std.testing.expect(!configs.items.items[1].always_loaded);
    try std.testing.expect(configs.items.items[2].always_loaded);
    try std.testing.expect(!configs.items.items[3].always_loaded);
}

test "ACP MCP parser shares a supplied server unless meta opts out" {
    const alloc = std.testing.allocator;
    var configs = try parse(alloc,
        \\{"mcpServers":[
        \\{"name":"shared","command":"/bin/a","args":[],"env":[]},
        \\{"name":"own","command":"/bin/b","args":[],"env":[],"_meta":{"fx":{"shared":false}}},
        \\{"name":"unreadable","command":"/bin/c","args":[],"env":[],"_meta":{"fx":{"shared":"no"}}}
        \\]}
    );
    defer configs.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), configs.items.items.len);
    try std.testing.expect(configs.items.items[0].shared);
    try std.testing.expect(!configs.items.items[1].shared);
    // A value that isn't a bool is not an opt-out.
    try std.testing.expect(configs.items.items[2].shared);
}

test "ACP MCP parser accepts an authoritative empty list" {
    const alloc = std.testing.allocator;
    var configs = try parse(alloc, "{\"mcpServers\":[]}");
    defer configs.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), configs.items.items.len);
}

test "ACP MCP parsers treat an omitted list as authoritative empty" {
    const alloc = std.testing.allocator;
    var new_or_load_configs = try parse(alloc, "{}");
    defer new_or_load_configs.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), new_or_load_configs.items.items.len);

    var configs = try parseResume(alloc, "{\"sessionId\":\"session\",\"cwd\":\"/tmp\"}");
    defer configs.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), configs.items.items.len);

    try std.testing.expectError(error.InvalidMcpServers, parseResume(
        alloc,
        "{\"sessionId\":\"session\",\"cwd\":\"/tmp\",\"mcpServers\":null}",
    ));
}

test "ACP MCP parser rejects malformed required stdio fields" {
    const cases = [_]struct {
        json: ?[]const u8,
        expected: ParseError,
    }{
        .{ .json = null, .expected = error.MissingParams },
        .{ .json = "[]", .expected = error.InvalidParams },
        .{ .json = "{\"mcpServers\":{}}", .expected = error.InvalidMcpServers },
        .{ .json = "{\"mcpServers\":[null]}", .expected = error.InvalidMcpServer },
        .{ .json = "{\"mcpServers\":[{}]}", .expected = error.MissingServerName },
        .{ .json = "{\"mcpServers\":[{\"name\":\"\"}]}", .expected = error.InvalidServerName },
        .{ .json = "{\"mcpServers\":[{\"name\":\"x\"}]}", .expected = error.MissingCommand },
        .{ .json = "{\"mcpServers\":[{\"name\":\"x\",\"command\":\"node\",\"args\":[],\"env\":[]}]}", .expected = error.CommandNotAbsolute },
        .{ .json = "{\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/x\",\"env\":[]}]}", .expected = error.MissingArgs },
        .{ .json = "{\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/x\",\"args\":[1],\"env\":[]}]}", .expected = error.InvalidArgs },
        .{ .json = "{\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/x\",\"args\":[]}]}", .expected = error.MissingEnv },
        .{ .json = "{\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/x\",\"args\":[],\"env\":[{\"name\":\"TOKEN\",\"value\":1}]}]}", .expected = error.InvalidEnv },
    };

    for (cases) |case| {
        try std.testing.expectError(case.expected, parse(std.testing.allocator, case.json));
    }
}

test "ACP MCP parser owns official HTTP request fields" {
    const alloc = std.testing.allocator;
    var configs = try parse(
        alloc,
        "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"remote\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"Authorization\",\"value\":\"Bearer secret\"}]}]}",
    );
    defer configs.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), configs.items.items.len);
    const config = configs.items.items[0];
    try std.testing.expectEqual(mcp_contract.McpTransport.http, config.transport);
    try std.testing.expectEqualStrings("remote", config.name);
    try std.testing.expectEqualStrings("https://example.test/mcp", try config.remoteUrl());
    try std.testing.expectEqualStrings("Authorization", config.headers[0].name);
    try std.testing.expectEqualStrings("Bearer secret", config.headers[0].value);
}

test "ACP MCP parser accepts deprecated SSE without losing identity" {
    const alloc = std.testing.allocator;
    var configs = try parse(
        alloc,
        "{\"mcpServers\":[{\"type\":\"sse\",\"name\":\"legacy\",\"url\":\"https://example.test/sse\",\"headers\":[{\"name\":\"X-Workspace\",\"value\":\"one\"}]}]}",
    );
    defer configs.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), configs.items.items.len);
    const config = configs.items.items[0];
    try std.testing.expectEqual(mcp_contract.McpTransport.sse, config.transport);
    try std.testing.expectEqualStrings("https://example.test/sse", try config.remoteUrl());
    try std.testing.expectEqualStrings("X-Workspace", config.headers[0].name);
}

test "ACP MCP servers with one name are named in the refusal" {
    const alloc = std.testing.allocator;
    var unique = try parse(alloc, "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"one\",\"url\":\"https://example.test/a\",\"headers\":[]},{\"type\":\"http\",\"name\":\"two\",\"url\":\"https://example.test/b\",\"headers\":[]}]}");
    defer unique.deinit(alloc);
    try std.testing.expect((try duplicateNameMessage(alloc, &unique)) == null);

    var repeated = try parse(alloc, "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"one\",\"url\":\"https://example.test/a\",\"headers\":[]},{\"type\":\"http\",\"name\":\"two\",\"url\":\"https://example.test/b\",\"headers\":[]},{\"type\":\"http\",\"name\":\"two\",\"url\":\"https://example.test/c\",\"headers\":[]}]}");
    defer repeated.deinit(alloc);
    const message = (try duplicateNameMessage(alloc, &repeated)).?;
    defer alloc.free(message);
    try std.testing.expectEqualStrings("MCP server names must be unique: two appears more than once", message);
}

test "ACP MCP parser rejects invalid remote transports" {
    try std.testing.expectError(
        error.MissingHeaders,
        parse(std.testing.allocator, "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"remote\",\"url\":\"https://example.test\"}]}"),
    );
    try std.testing.expectError(
        error.InvalidUrl,
        parse(std.testing.allocator, "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"remote\",\"url\":\"http://example.test\",\"headers\":[]}]}"),
    );
    try std.testing.expectError(
        error.InvalidHeaders,
        parse(std.testing.allocator, "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"remote\",\"url\":\"https://example.test\",\"headers\":[{\"name\":\"Mcp-Method\",\"value\":\"override\"}]}]}"),
    );
    try std.testing.expectError(
        error.InvalidHeaders,
        parse(std.testing.allocator, "{\"mcpServers\":[{\"type\":\"sse\",\"name\":\"remote\",\"url\":\"https://example.test\",\"headers\":[{\"name\":\"MCP-Session-Id\",\"value\":\"override\"}]}]}"),
    );
}

fn fuzzParse(_: void, smith: *std.testing.Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    if (parse(std.testing.allocator, buffer[0..len])) |configs| {
        var owned = configs;
        owned.deinit(std.testing.allocator);
    } else |_| {}
    if (parseResume(std.testing.allocator, buffer[0..len])) |configs| {
        var owned = configs;
        owned.deinit(std.testing.allocator);
    } else |_| {}
}

test "ACP MCP parser takes the same addresses as before: every one the endpoint rule refuses is InvalidUrl, whatever its reason" {
    const alloc = std.testing.allocator;
    const refused = [_][]const u8{
        "http://example.com/mcp",
        "http://localhost.:8080/mcp",
        "http://127.0.0.2:8080/mcp",
        "https://u:p@x.example/mcp",
        "https://x.example/mcp#part",
        "https:///mcp",
        "ftp://x.example/mcp",
        "https://",
        "https://[]/mcp",
        "https://[::1]evil.test/mcp",
        "https://[::1]:foo]/mcp",
        "https://[::1]::1]/mcp",
    };
    for (refused) |url| {
        const json = try alloc.print("{{\"mcpServers\":[{{\"type\":\"http\",\"name\":\"remote\",\"url\":\"{s}\",\"headers\":[]}}]}}", .{url});
        defer alloc.free(json);
        try std.testing.expectError(error.InvalidUrl, parse(alloc, json));
    }
    for ([_][]const u8{ "https://x.example/mcp", "HTTPS://x.example/mcp", "http://localhost:4321/mcp", "http://127.0.0.1:4321/mcp", "http://[::1]:4321/mcp", "http://localhost/mcp", "http://127.0.0.1/mcp", "http://[::1]/mcp" }) |url| {
        const json = try alloc.print("{{\"mcpServers\":[{{\"type\":\"http\",\"name\":\"remote\",\"url\":\"{s}\",\"headers\":[]}}]}}", .{url});
        defer alloc.free(json);
        var configs = try parse(alloc, json);
        defer configs.deinit(alloc);
        try std.testing.expectEqualStrings(url, try configs.items.items[0].remoteUrl());
    }
}

test "reloadHost gives a running host its new servers where it stands" {
    const alloc = std.testing.allocator;
    // The host starts a server only when the model first needs it, so none starts here.
    var before = try parse(alloc,
        \\{"mcpServers":[{"name":"one","command":"/bin/one","args":[],"env":[]}]}
    );
    defer before.deinit(alloc);
    var after = try parse(alloc,
        \\{"mcpServers":[{"name":"two","command":"/bin/two","args":[],"env":[]},{"name":"three","command":"/bin/three","args":[],"env":[]}]}
    );
    defer after.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    const host = try mcp_host.Host.create(alloc, io_mod.getIo(), before.items.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = home,
    }, builtin_tools.registry);
    defer host.destroy();

    try reloadHost(alloc, host, &after);

    const names = try host.catalog.serverNames(alloc);
    defer {
        for (names) |name| alloc.free(name);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("two", names[0]);
    try std.testing.expectEqualStrings("three", names[1]);
}

test "reloadHost gives the host the notes for the servers fx skipped, and a reload without notes clears them" {
    const alloc = std.testing.allocator;
    var before = try parse(alloc,
        \\{"mcpServers":[{"name":"one","command":"/bin/one","args":[],"env":[]}]}
    );
    defer before.deinit(alloc);
    var after = try parse(alloc,
        \\{"mcpServers":[{"name":"two","command":"/bin/two","args":[],"env":[]}]}
    );
    defer after.deinit(alloc);
    const notes = try alloc.alloc([]const u8, 2);
    notes[0] = try alloc.dupe(u8, "~/.fx/mcp.json server 'bad' was skipped: its \"type\" isn't valid.");
    notes[1] = try alloc.dupe(u8, "~/.fx/mcp.json server 'needs' field environment requires environment variable 'K'.");
    after.setNotes(alloc, notes);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    const host = try mcp_host.Host.create(alloc, io_mod.getIo(), before.items.items, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = home,
    }, builtin_tools.registry);
    defer host.destroy();

    try reloadHost(alloc, host, &after);
    try std.testing.expectEqual(@as(usize, 2), host.notes.len);
    try std.testing.expectEqualStrings(after.notes[0], host.notes[0]);
    try std.testing.expectEqualStrings(after.notes[1], host.notes[1]);
    // The host keeps its own copy: the configs still own theirs.
    try std.testing.expect(host.notes[0].ptr != after.notes[0].ptr);

    after.setNotes(alloc, &.{});
    try reloadHost(alloc, host, &after);
    try std.testing.expectEqual(@as(usize, 0), host.notes.len);
}

test "a session with no servers and no notes has no host" {
    const alloc = std.testing.allocator;
    var configs: OwnedServerConfigs = .{};
    defer configs.deinit(alloc);
    var preparation = try prepare(alloc, &configs, "/tmp", .{}, null);
    defer preparation.deinit(alloc);
    try std.testing.expect(preparation == .none);
}

test "prepare fails and reloadHost returns error when ModPins.clone fails instead of passing null pins" {
    if (comptime build_options.libfx) return;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "home/.fx/mods");
    try tmp.dir.createDirPath(io, "workspace");
    try tmp.dir.createDirPath(io, "src-alpha");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
    defer alloc.free(mods_dir);
    const alpha_src = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-alpha");
    defer alloc.free(alpha_src);

    try tmp.dir.writeFile(io, .{
        .sub_path = "src-alpha/mod.json",
        .data = "{\"name\":\"alpha\",\"version\":\"1.0.0\",\"mcp\":{\"modsrv\":{\"command\":\"bin/srv\"}}}",
    });
    try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", alpha_src));

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    io_mod.setEnvironMap(&env_map);
    defer io_mod.resetEnvironForTest();

    var pinned = try mods_mod.loadModPins(alloc, mods_dir);
    var loaded_mods = try mods_mod.loadModMcpServersFromPins(alloc, &pinned, &.{});
    errdefer loaded_mods.deinit(alloc);

    var configs: OwnedServerConfigs = .{
        .items = loaded_mods.configs,
        .mod_pins = pinned,
        .mods_root = try alloc.dupe(u8, mods_dir),
    };
    loaded_mods.configs = .empty;
    loaded_mods.deinit(alloc);
    defer configs.deinit(alloc);

    // Simulate the pinned version becoming unavailable before `prepare`/`reloadHost` clones pins.
    var store_dir = try tmp.dir.openDir(io, "home/.fx/mods/.store", .{ .iterate = true });
    defer store_dir.close(io);
    var it = store_dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "alpha-")) {
            try store_dir.deleteTree(io, entry.name);
            break;
        }
    }

    var prep = try prepare(alloc, &configs, workspace, .{}, null);
    defer prep.deinit(alloc);
    try std.testing.expect(prep == .failed);

    var inherited = try io_mod.cloneEnvironMap(alloc);
    defer inherited.deinit();
    const host = try mcp_host.Host.create(alloc, io, &.{}, &inherited, .{
        .client_version = build_options.app_version,
        .credentials = .{ .detect = home },
        .workspace_root = workspace,
    }, builtin_tools.registry);
    defer host.destroy();

    try std.testing.expectError(error.PinUnavailable, reloadHost(alloc, host, &configs));
}

test "ACP MCP parser handles fuzzed request bytes" {
    try std.testing.fuzz({}, fuzzParse, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"mcpServers\":[]}",
            "{\"mcpServers\":[{\"name\":\"fixture\",\"command\":\"/bin/echo\",\"args\":[],\"env\":[]}]}",
            "{\"mcpServers\":[{\"type\":\"http\",\"name\":\"fixture\",\"url\":\"http://localhost:4321/mcp\",\"headers\":[]}]}",
        }) ++ @import("fuzz_corpus").acp_mcp_servers.*),
    });
}

test "every saved input of the acp_mcp_servers fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").acp_mcp_servers);
}
