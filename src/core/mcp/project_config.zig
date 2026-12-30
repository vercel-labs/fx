//! Pure project-scoped MCP parsing and policy.
//!
//! Callers own filesystem, settings, diagnostics presentation, and runtime
//! effects. Values returned here own their allocations until deinitialized or
//! moved into `McpRuntime`.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const mcp_contract = @import("mcp_contract.zig");
const http_config = @import("http_config.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_depth = @import("../shared/json_depth.zig");
const server_json_depth = @import("server_json_depth.zig");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;
const McpAuthConfig = mcp_contract.McpAuthConfig;
const McpEnvVar = mcp_contract.McpEnvVar;
const McpHttpHeader = mcp_contract.McpHttpHeader;
const McpHttpHeaderEnv = mcp_contract.McpHttpHeaderEnv;
const McpServerConfig = mcp_contract.McpServerConfig;
const McpTransport = mcp_contract.McpTransport;

pub const enabled_servers_key = "enabledMcpjsonServers";
pub const disabled_servers_key = "disabledMcpjsonServers";
pub const enable_all_key = "enableAllProjectMcpServers";

pub const ProjectMcpChoices = struct {
    enable_all: bool = false,
    approved: [][]u8 = &.{},
    rejected: [][]u8 = &.{},

    pub noinline fn deinit(self: *ProjectMcpChoices, alloc: Allocator) void {
        freeOwnedStrings(alloc, self.approved);
        freeOwnedStrings(alloc, self.rejected);
        self.* = undefined;
    }
};

pub const ProjectMcpAction = union(enum) {
    approve: []const u8,
    pin: []const []const u8,
    reject: []const u8,
    approve_all: []const []const u8,
    /// Takes back `approve_all` (`fx hook untrust`): clears all approved project servers so they wait for
    /// approval again, keeping only explicitly rejected ones.
    revoke_all,
    reset,
};

const ProjectMcpTransition = struct {
    choices: ProjectMcpChoices,
};

const ParsePolicy = struct {
    source: mcp_contract.ConfigSource,
    scope: mcp_contract.ConfigScope,
    force_optional: bool = false,
    allow_stored_credentials: bool = false,
    allow_authorization_header: bool = false,
    workspace_admission: ?mcp_contract.WorkspaceAdmission = null,
};

const ParsedTimeouts = struct {
    startup_ms: u32,
    operation_ms: u32,
};

const WorkspaceDiagnosticCause = enum {
    invalid_json,
    root_must_be_object,
    servers_must_be_object,
    invalid_entry,
    missing_environment_variable,
    environment_expansion_limit_exceeded,
    approved_rejected_overlap,
    server_changed,
    /// Under "mcpServers" in a profile that also has "mcp".
    ignored_alias,
    /// A key the server sets that fx doesn't act on.
    ignored_key,
    /// A profile key that looks like a misspelling of its servers key.
    misspelled_key,
};

/// The keys fx reads but doesn't act on.
const IgnoredKey = enum { required, restart_limit };

/// Why fx won't read a whole config file.
pub const FileProblem = enum {
    /// A directory, device, FIFO, socket, symbolic link, or hard link.
    not_regular_file,
    /// More than 1 MiB.
    too_large,
    /// Any other open or read error, such as no permission.
    unreadable,
};

const WorkspaceEnvironmentField = enum {
    command,
    argument,
    environment,
    http_header,
};

/// Why an entry fx can't read was skipped, for its note. The
/// field ones are named by their JSON key.
pub const EntryProblem = enum {
    not_object,
    url_without_type,
    command,
    type,
    url,
    /// Plain http to a host other than localhost, 127.0.0.1 and [::1].
    url_insecure,
    url_credentials,
    url_fragment,
    url_space_or_control,
    url_no_host,
    /// A scheme that is neither https nor http.
    url_scheme,
    headers,
    /// A token written into an `Authorization` header, which fx won't send.
    authorization,
    oauth,
    env,
    bearer_token_env,
    enabled,
    shared,
    required,
    startup_timeout_ms,
    operation_timeout_ms,
    restart_limit,
    /// A `${...}` that isn't a variable, or a header it made invalid.
    variable,
    /// A name with a control character, or another a terminal can't show as is.
    name,
    name_empty,
    name_leading_dash,
    too_deep,
    other,
};

/// Whether an MCP server name starts with `-`, so `fx mcp` would parse it as a flag.
pub fn serverNameReadsAsOption(name: []const u8) bool {
    return name.len > 0 and name[0] == '-';
}

/// Notes `name` as skipped because fx can't read it.
fn noteInvalidEntry(alloc: Allocator, notes: *std.ArrayList(WorkspaceDiagnostic), profile: bool, name: []const u8, err: anyerror, value: std.json.Value) Allocator.Error!void {
    const owned = try alloc.dupe(u8, name);
    errdefer alloc.free(owned);
    try notes.append(alloc, .{ .profile = profile, .server_name = owned, .cause = .invalid_entry, .problem = entryProblemOf(err, value) });
}

/// `entryProblem`, with the URL's own reason when the entry's URL is what failed.
/// The strict parse keeps its one error for a URL (`McpConfigInvalidUrl`), so the
/// reason is found again here from the entry's "url".
fn entryProblemOf(err: anyerror, value: std.json.Value) EntryProblem {
    if (err == error.McpConfigInvalidUrl) if (urlProblem(value)) |problem| return problem;
    return entryProblem(err);
}

fn urlProblem(value: std.json.Value) ?EntryProblem {
    if (value != .object) return null;
    const url = value.object.get("url") orelse return null;
    if (url != .string) return null;
    http_config.validateEndpoint(url.string) catch |err| return switch (err) {
        error.InsecureEndpoint => .url_insecure,
        error.EndpointHasCredentials => .url_credentials,
        error.EndpointHasFragment => .url_fragment,
        error.EndpointHasSpaceOrControl => .url_space_or_control,
        error.EndpointNoHost => .url_no_host,
        error.EndpointScheme => .url_scheme,
        error.InvalidEndpoint => null,
    };
    return null;
}

fn entryProblem(err: anyerror) EntryProblem {
    return switch (err) {
        error.McpConfigEmptyName => .name_empty,
        error.McpConfigLeadingDashName => .name_leading_dash,
        error.McpConfigServerMustBeObject => .not_object,
        error.McpConfigUrlWithoutType => .url_without_type,
        error.McpConfigInvalidCommand => .command,
        error.McpConfigInvalidType => .type,
        error.McpConfigMissingUrl, error.McpConfigInvalidUrl => .url,
        error.McpConfigInvalidHeaders => .headers,
        error.McpConfigAuthorizationHeader => .authorization,
        error.McpConfigInvalidOAuth => .oauth,
        error.McpConfigInvalidEnvironment => .env,
        error.McpConfigInvalidBearerEnvironment => .bearer_token_env,
        error.McpConfigInvalidEnabled => .enabled,
        error.McpConfigInvalidShared => .shared,
        error.McpConfigInvalidRequired => .required,
        error.McpConfigInvalidStartupTimeout => .startup_timeout_ms,
        error.McpConfigInvalidOperationTimeout => .operation_timeout_ms,
        error.McpConfigInvalidRestartLimit => .restart_limit,
        error.McpConfigTooDeep => .too_deep,
        else => .other,
    };
}

pub const WorkspaceDiagnostic = struct {
    /// About `~/.fx/mcp.json` rather than `.mcp.json`.
    profile: bool = false,
    server_name: ?[]u8 = null,
    environment_variable: ?[]u8 = null,
    environment_field: ?WorkspaceEnvironmentField = null,
    /// Why, for `.invalid_entry`.
    problem: ?EntryProblem = null,
    /// Which, for `.ignored_key`.
    ignored_key: ?IgnoredKey = null,
    /// The key, for `.misspelled_key`.
    misspelled: ?MisspelledKey = null,
    /// Why fx won't read the whole file, for `.invalid_entry` with no server.
    file_problem: ?FileProblem = null,
    cause: WorkspaceDiagnosticCause,

    pub fn deinit(self: *WorkspaceDiagnostic, alloc: Allocator) void {
        if (self.server_name) |name| alloc.free(name);
        if (self.environment_variable) |name| alloc.free(name);
        self.* = undefined;
    }
};

pub noinline fn formatChangedServer(alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafe(alloc, name, 160);
    defer encoded.deinit(alloc);
    return fmt_rt.allocPrint(alloc, "The MCP server \"{s}\" has changed since you approved it.", .{encoded.bytes});
}

pub fn renderWorkspaceDiagnostic(
    alloc: Allocator,
    diagnostic: WorkspaceDiagnostic,
) ![]u8 {
    if (diagnostic.cause == .server_changed) return formatChangedServer(alloc, diagnostic.server_name orelse "unknown");
    var encoded_server = try text_utils.encodeTerminalSafe(
        alloc,
        diagnostic.server_name orelse "unknown",
        160,
    );
    defer encoded_server.deinit(alloc);
    if (diagnostic.cause == .missing_environment_variable) {
        var encoded_variable = try text_utils.encodeTerminalSafe(
            alloc,
            diagnostic.environment_variable orelse "unknown",
            max_rendered_environment_name_bytes,
        );
        defer encoded_variable.deinit(alloc);
        const field = if (diagnostic.environment_field) |value|
            @tagName(value)
        else
            "value";
        return fmt_rt.allocPrint(
            alloc,
            "{s} server '{s}' field {s} requires environment variable '{s}'; set it or use ${{{s}:-default}}.",
            .{
                diagnosticFile(diagnostic),
                encoded_server.bytes,
                field,
                encoded_variable.bytes,
                encoded_variable.bytes,
            },
        );
    }
    if (diagnostic.cause == .ignored_key) return fmt_rt.allocPrint(
        alloc,
        "{s} server '{s}' sets \"{s}\", which fx ignores; remove it.",
        .{ diagnosticFile(diagnostic), encoded_server.bytes, @tagName(diagnostic.ignored_key orelse .required) },
    );
    if (diagnostic.cause == .misspelled_key) {
        const misspelled = diagnostic.misspelled orelse return alloc.dupe(u8, "the profile has a key that looks like a misspelling of its servers key.");
        const words = try misspelledWords(alloc, misspelled);
        defer alloc.free(words);
        return fmt_rt.allocPrint(alloc, "{s}: {s}.", .{ diagnosticFile(diagnostic), words });
    }
    if (diagnostic.server_name == null) if (wholeFileWords(diagnostic)) |why| return fmt_rt.allocPrint(
        alloc,
        "{s} was skipped: {s}, so fx loads none of its servers.",
        .{ diagnosticFile(diagnostic), why },
    );
    // Every reason is a constant, so this is the one `print` there is.
    const why: []const u8 = if (diagnostic.cause == .invalid_entry) entryProblemWords(diagnostic.problem orelse .other) else if (diagnostic.cause == .ignored_alias)
        "the file has both \"mcp\" and \"mcpServers\", and fx reads only \"mcp\"; merge them into one"
    else
        @tagName(diagnostic.cause);
    return fmt_rt.allocPrint(
        alloc,
        "{s} server '{s}' was skipped: {s}.",
        .{ diagnosticFile(diagnostic), encoded_server.bytes, why },
    );
}

/// Why fx skips a whole file, for a note that names no server.
fn wholeFileWords(diagnostic: WorkspaceDiagnostic) ?[]const u8 {
    return switch (diagnostic.cause) {
        .invalid_json => "it isn't valid JSON",
        .root_must_be_object => "it isn't a JSON object",
        .servers_must_be_object => if (diagnostic.profile) "its \"mcp\" isn't a JSON object" else "its \"mcpServers\" isn't a JSON object",
        .invalid_entry => switch (diagnostic.file_problem orelse .unreadable) {
            .not_regular_file => "it is a directory, device, FIFO, socket, or link, not a plain file",
            .too_large => "it is larger than 1 MiB",
            .unreadable => "fx can't read it",
        },
        else => null,
    };
}

/// Why fx skips an entry, in words that end a sentence such as "skipped: ..."
/// or "Couldn't add NAME to FILE: ...". The skip note and `fx mcp add` use these.
pub fn entryProblemWords(problem: EntryProblem) []const u8 {
    return switch (problem) {
        .not_object => "it isn't a JSON object",
        .url_without_type => "it has a \"url\" but no \"type\"; add \"type\": \"http\"",
        .command => "it needs a \"command\", with any \"args\" as strings",
        .variable => "a ${...} in it isn't valid",
        .name => "its name has a character fx won't print",
        .name_empty => "its name is empty",
        .name_leading_dash => "its name starts with \"-\"",
        .authorization => "fx won't send its Authorization header; put the token in \"bearer_token_env\", or sign in with login",
        .url_insecure => "fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https",
        .url_credentials => "its \"url\" has a user name or password in it; remove it",
        .url_fragment => "its \"url\" has a #fragment; remove it",
        .url_space_or_control => "its \"url\" has a space or control character in it; remove it, or write a space as %20",
        .url_no_host => "its \"url\" has no host name",
        .url_scheme => "its \"url\" must start with https:// (or http:// for localhost)",
        .too_deep => std.fmt.comptimePrint("it is nested more than {d} levels deep", .{json_depth.max_depth}),
        .other => "fx can't read it",
        inline else => |field| "its \"" ++ @tagName(field) ++ "\" isn't valid",
    };
}

/// A note for each key a server sets that fx doesn't act on: `required`, and
/// a `restart_limit` other than the default.
pub fn noteIgnoredKeys(
    alloc: Allocator,
    notes: *std.ArrayList(WorkspaceDiagnostic),
    configs: []const McpServerConfig,
) Allocator.Error!void {
    for (configs) |c| {
        const keys = [_]?IgnoredKey{
            if (c.required) .required else null,
            if (c.restart_limit != mcp_contract.default_restart_limit) .restart_limit else null,
        };
        for (keys) |maybe| if (maybe) |key| {
            const owned = try alloc.dupe(u8, c.name);
            errdefer alloc.free(owned);
            try notes.append(alloc, .{ .profile = c.source != .workspace, .server_name = owned, .cause = .ignored_key, .ignored_key = key });
        };
    }
}

fn diagnosticFile(diagnostic: WorkspaceDiagnostic) []const u8 {
    return if (diagnostic.profile) profile_paths.displayText("~/.fx/mcp.json") else ".mcp.json";
}

pub const WorkspaceParseResult = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    diagnostics: std.ArrayList(WorkspaceDiagnostic) = .empty,

    pub noinline fn deinit(self: *WorkspaceParseResult, alloc: Allocator) void {
        for (self.configs.items) |*config| config.deinit(alloc);
        self.configs.deinit(alloc);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }
};

const ProfileDiagnostic = mcp_contract.ProfileConfigWarning;

pub const ProfileParseResult = struct {
    configs: std.ArrayList(McpServerConfig) = .empty,
    diagnostic: ?ProfileDiagnostic = null,

    pub fn deinit(self: *ProfileParseResult, alloc: Allocator) void {
        deinitConfigs(alloc, &self.configs);
        self.* = undefined;
    }
};

const max_profile_root_scan_entries: usize = 64;
const max_profile_child_scan_entries: usize = 64;
const max_profile_key_bytes: usize = mcp_contract.max_profile_config_warning_key_bytes;

/// The most of a misspelled key's encoded text that a note or a refusal shows.
const max_misspelled_key_words_bytes: usize = 160;

/// A profile key that looks like a misspelling of the servers key, with the key
/// fx reads in that file. The key's text is bounded, and untrusted: print it
/// terminal-safe. A key longer than the bound is kept only up to the last whole
/// character that fits, and `cut` says so: the words name such a key by how it
/// starts (`misspelledWords`).
pub const MisspelledKey = struct {
    key_bytes: [max_profile_key_bytes]u8 = undefined,
    key_len: u8 = 0,
    /// The profile has "mcp", which fx reads; else the key it writes and reads is "mcpServers".
    real_is_mcp: bool = false,
    /// The file's key is longer than `key()`.
    cut: bool = false,

    fn init(key_text: []const u8, real_is_mcp: bool) MisspelledKey {
        var result: MisspelledKey = .{ .real_is_mcp = real_is_mcp };
        var len = @min(key_text.len, max_profile_key_bytes);
        // A cut inside a character would leave a key that is not in the file.
        if (len < key_text.len) {
            result.cut = true;
            while (len > 0 and (key_text[len] & 0xC0) == 0x80) len -= 1;
        }
        @memcpy(result.key_bytes[0..len], key_text[0..len]);
        result.key_len = @intCast(len);
        return result;
    }

    pub fn key(self: *const MisspelledKey) []const u8 {
        return self.key_bytes[0..self.key_len];
    }

    pub fn real(self: MisspelledKey) []const u8 {
        return if (self.real_is_mcp) "mcp" else "mcpServers";
    }
};

/// Names a misspelled key and says how to fix it, with no full stop at the end:
/// the one text of the skip note and of the refusal of `fx mcp add` and `remove`.
/// The key is the file's text, so it is made terminal-safe. A key that is not
/// shown whole, because it is longer than `MisspelledKey` keeps or its encoding
/// is cut, is named as "the key that starts with ...", and never as a key the
/// file does not hold.
pub fn misspelledWords(alloc: Allocator, misspelled: MisspelledKey) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafe(alloc, misspelled.key(), max_misspelled_key_words_bytes);
    defer encoded.deinit(alloc);
    const real = misspelled.real();
    if (misspelled.cut or encoded.truncated) return fmt_rt.allocPrint(
        alloc,
        "the key that starts with \"{s}\" looks like a misspelling of \"{s}\", so fx doesn't read it. Move its servers into \"{s}\", then delete that key",
        .{ encoded.bytes, real, real },
    );
    return fmt_rt.allocPrint(
        alloc,
        "the key \"{s}\" looks like a misspelling of \"{s}\", so fx doesn't read it. Move its servers into \"{s}\", then delete \"{s}\"",
        .{ encoded.bytes, real, real, encoded.bytes },
    );
}

const SuspiciousKeyScan = union(enum) {
    clear,
    found: struct {
        key: []const u8,
        additional_matches: usize,
    },
    indeterminate,
};

/// The profile's servers. With `skipped`, an entry fx can't read is left out
/// and noted there instead of failing the file.
pub fn parseProfileServers(alloc: Allocator, json_text: []const u8, skipped: ?*std.ArrayList(WorkspaceDiagnostic)) !std.ArrayList(McpServerConfig) {
    var result = try parseProfileDocument(alloc, json_text, skipped);
    defer result.deinit(alloc);
    const configs = result.configs;
    result.configs = .empty;
    return configs;
}

inline fn failProfileParse(err: anytype) @TypeOf(err)!ProfileParseResult {
    return @errorCast(failProfileParseDynamic(err));
}

noinline fn failProfileParseDynamic(err: anyerror) anyerror!ProfileParseResult {
    return err;
}

/// The profile's document. With `skipped`, an entry fx can't read is left out and noted there, with the notes about
/// a misspelled or ignored key, as the runtime reads it (`parseProfileServers`); `diagnostic` holds the warning either
/// way. Without it, the first entry fx can't read fails the file.
pub fn parseProfileDocument(alloc: Allocator, json_text: []const u8, skipped: ?*std.ArrayList(WorkspaceDiagnostic)) !ProfileParseResult {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return failProfileParse(error.OutOfMemory),
        else => return failProfileParse(error.McpConfigInvalidJson),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return failProfileParse(error.McpConfigRootMustBeObject);

    const object = parsed.value.object;
    const canonical = object.get("mcp");
    const alias = object.get("mcpServers");
    // A note at load names a misspelled key the bounded scan finds: the file's servers
    // keep working, and the ones under the misspelled key are not read.
    const real_is_mcp = canonical != null;
    if (canonical orelse alias) |servers| {
        var result = ProfileParseResult{ .configs = try parseProfileServerMap(alloc, servers, skipped) };
        errdefer result.deinit(alloc);
        switch (scanSuspiciousProfileKeys(object)) {
            .clear => if (canonical != null and alias != null and profileAliasIsNonEmpty(alias.?)) {
                result.diagnostic = ProfileDiagnostic.init(
                    .ignored_mcp_servers_alias,
                    "mcpServers",
                    0,
                );
                if (skipped) |notes| try noteIgnoredAlias(alloc, notes, canonical.?, alias.?);
            },
            .found => |found| {
                result.diagnostic = ProfileDiagnostic.init(
                    .suspicious_server_key,
                    found.key,
                    found.additional_matches,
                );
                if (skipped) |notes| try noteMisspelledKey(alloc, notes, found.key, real_is_mcp);
            },
            .indeterminate => {
                result.diagnostic = ProfileDiagnostic.init(
                    .suspicious_key_scan_indeterminate,
                    null,
                    0,
                );
            },
        }
        return result;
    }

    return switch (scanSuspiciousProfileKeys(object)) {
        .clear => .{},
        .found => |found| blk: {
            if (skipped) |notes| try noteMisspelledKey(alloc, notes, found.key, real_is_mcp);
            break :blk .{
                .diagnostic = ProfileDiagnostic.init(
                    .suspicious_server_key,
                    found.key,
                    found.additional_matches,
                ),
            };
        },
        .indeterminate => .{
            .diagnostic = ProfileDiagnostic.init(
                .suspicious_key_scan_indeterminate,
                null,
                0,
            ),
        },
    };
}

fn parseProfileServerMap(
    alloc: Allocator,
    servers: std.json.Value,
    skipped: ?*std.ArrayList(WorkspaceDiagnostic),
) !std.ArrayList(McpServerConfig) {
    if (servers != .object) return error.McpConfigServersMustBeObject;

    var configs: std.ArrayList(McpServerConfig) = .empty;
    errdefer deinitConfigs(alloc, &configs);
    var it = servers.object.iterator();
    while (it.next()) |entry| {
        const config = parseServerEntry(alloc, entry.key_ptr.*, entry.value_ptr.*, .{
            .source = .profile,
            .scope = .profile,
            .allow_stored_credentials = true,
        }) catch |err| {
            const notes = skipped orelse return err;
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try noteInvalidEntry(alloc, notes, true, entry.key_ptr.*, err, entry.value_ptr.*);
            continue;
        };
        configs.append(alloc, config) catch |err| {
            var mutable = config;
            mutable.deinit(alloc);
            return err;
        };
    }
    return configs;
}

fn noteMisspelledKey(
    alloc: Allocator,
    notes: *std.ArrayList(WorkspaceDiagnostic),
    key_text: []const u8,
    real_is_mcp: bool,
) Allocator.Error!void {
    try notes.append(alloc, .{ .profile = true, .cause = .misspelled_key, .misspelled = MisspelledKey.init(key_text, real_is_mcp) });
}

/// One note per server under "mcpServers" when "mcp" is also set, since fx
/// reads only "mcp"; a name under both loads from "mcp", so it gets none.
fn noteIgnoredAlias(
    alloc: Allocator,
    notes: *std.ArrayList(WorkspaceDiagnostic),
    canonical: std.json.Value,
    alias: std.json.Value,
) !void {
    if (alias != .object) return;
    for (alias.object.keys()) |name| {
        if (canonical == .object and canonical.object.contains(name)) continue;
        const owned = try alloc.dupe(u8, name);
        errdefer alloc.free(owned);
        try notes.append(alloc, .{ .profile = true, .server_name = owned, .cause = .ignored_alias });
    }
}

fn profileAliasIsNonEmpty(value: std.json.Value) bool {
    return switch (value) {
        .object => value.object.count() > 0,
        .array => value.array.items.len > 0,
        .string => value.string.len > 0,
        .null => false,
        else => true,
    };
}

fn scanSuspiciousProfileKeys(object: std.json.ObjectMap) SuspiciousKeyScan {
    if (object.count() > max_profile_root_scan_entries) return .indeterminate;

    var first: ?[]const u8 = null;
    var additional_matches: usize = 0;
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "mcp") or std.mem.eql(u8, key, "mcpServers")) continue;
        if (key.len > max_profile_key_bytes) {
            if (serverMapShape(value) != .clear) return .indeterminate;
            continue;
        }
        if (!isSuspiciousNormalizedKey(key)) continue;
        switch (serverMapShape(value)) {
            .clear => {},
            .match => {
                if (first == null) {
                    first = key;
                } else {
                    additional_matches += 1;
                }
            },
            .indeterminate => return .indeterminate,
        }
    }
    if (first) |key| return .{ .found = .{
        .key = key,
        .additional_matches = additional_matches,
    } };
    return .clear;
}

const ServerMapShape = enum { clear, match, indeterminate };

fn serverMapShape(value: std.json.Value) ServerMapShape {
    if (value != .object) return .clear;
    var inspected: usize = 0;
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (inspected == max_profile_child_scan_entries) return .indeterminate;
        inspected += 1;
        if (serverEntryShape(entry.value_ptr.*)) return .match;
    }
    return .clear;
}

fn serverEntryShape(value: std.json.Value) bool {
    if (value != .object) return false;
    if (value.object.get("command")) |command| {
        if (command == .string or command == .array) return true;
    }
    if (value.object.get("url")) |url| if (url == .string) return true;
    if (value.object.get("type")) |kind| {
        if (kind != .string) return false;
        return std.mem.eql(u8, kind.string, "local") or
            std.mem.eql(u8, kind.string, "stdio") or
            std.mem.eql(u8, kind.string, "http") or
            std.mem.eql(u8, kind.string, "streamable-http") or
            std.mem.eql(u8, kind.string, "sse");
    }
    return false;
}

/// Whether `raw`, of any length, is a servers key written differently: its letters
/// and digits, in lower case, are one of the names `isServersKeyName` knows. No
/// such name is longer than the buffer, so a key with more letters and digits is not one.
fn isSuspiciousNormalizedKey(raw: []const u8) bool {
    var normalized: [32]u8 = undefined;
    var len: usize = 0;
    for (raw) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) continue;
        if (len == normalized.len) return false;
        normalized[len] = std.ascii.toLower(byte);
        len += 1;
    }
    return isServersKeyName(normalized[0..len]);
}

fn isServersKeyName(key: []const u8) bool {
    return std.mem.eql(u8, key, "mcpserver") or
        std.mem.eql(u8, key, "mcpservers") or
        std.mem.eql(u8, key, "modelcontextprotocol") or
        std.mem.eql(u8, key, "modelcontextprotocolserver") or
        std.mem.eql(u8, key, "modelcontextprotocolservers") or
        std.mem.eql(u8, key, "servers");
}

/// Whether any entry of a server map has a server's shape, however many it has.
fn holdsServers(value: std.json.Value) bool {
    if (value != .object) return false;
    var it = value.object.iterator();
    while (it.next()) |entry| if (serverEntryShape(entry.value_ptr.*)) return true;
    return false;
}

/// Whether a server map has an entry named `name` with a server's shape.
fn holdsServerNamed(value: std.json.Value, name: []const u8) bool {
    if (value != .object) return false;
    const entry = value.object.get(name) orelse return false;
    return serverEntryShape(entry);
}

/// The first top-level key of the profile `text` that looks like a misspelling
/// of its servers key, or null. It reads every key and every entry, unlike the
/// scan fx runs as it loads the file (`scanSuspiciousProfileKeys`), which gives
/// up on a big file: an edit must not miss a key because the file is big.
/// Null for text that isn't a JSON object.
pub fn misspelledKey(alloc: Allocator, text: []const u8) Allocator.Error!?MisspelledKey {
    return misspelledKeyHolding(alloc, text, null);
}

/// `misspelledKey`, for the first such key that holds a server named `name` (a
/// server's shape, as the scan reads it), when there is a `name`. The scan, the key
/// limit and the cut are `misspelledKey`'s. `fx mcp remove` uses it to say where a
/// name it can't find is, and it writes nothing.
pub fn misspelledKeyHolding(alloc: Allocator, text: []const u8, name: ?[]const u8) Allocator.Error!?MisspelledKey {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const object = parsed.value.object;
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "mcp") or std.mem.eql(u8, key, "mcpServers")) continue;
        if (!isSuspiciousNormalizedKey(key) or !holdsServers(entry.value_ptr.*)) continue;
        if (name) |wanted| if (!holdsServerNamed(entry.value_ptr.*, wanted)) continue;
        return MisspelledKey.init(key, object.contains("mcp"));
    }
    return null;
}

/// Why the reader skips the server `name` in `text`, or null when it loads it.
/// `profile` says which file `text` is: ~/.fx/mcp.json, or a workspace's
/// .mcp.json, which has its own rules. The text goes through the entry points
/// the runtime loads each file with, so the reader's rules are never copied. A
/// server held back only for a ${VAR} that isn't set has no reason of its own:
/// `fx mcp add` saves it, and `show` names the variable.
pub fn entryProblemIn(alloc: Allocator, profile: bool, text: []const u8, name: []const u8) Allocator.Error!?EntryProblem {
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    if (profile) {
        var diagnostics: std.ArrayList(WorkspaceDiagnostic) = .empty;
        defer {
            for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
            diagnostics.deinit(alloc);
        }
        var configs = parseProfileServers(alloc, text, &diagnostics) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .other,
        };
        defer deinitConfigs(alloc, &configs);
        try expandProfileConfigs(alloc, &configs, &diagnostics, &environment);
        return problemOf(configs.items, diagnostics.items, name);
    }
    var approved = [_][]u8{@constCast(name)};
    var result = try parseWorkspaceJsonWithEnvironment(alloc, text, .workspace, .{ .approved = &approved }, &environment);
    defer result.deinit(alloc);
    return problemOf(result.configs.items, result.diagnostics.items, name);
}

fn problemOf(configs: []const McpServerConfig, diagnostics: []const WorkspaceDiagnostic, name: []const u8) ?EntryProblem {
    for (configs) |config| if (std.mem.eql(u8, config.name, name)) return null;
    for (diagnostics) |diagnostic| {
        const named = if (diagnostic.server_name) |n| std.mem.eql(u8, n, name) else false;
        if (!named) continue;
        switch (diagnostic.cause) {
            .invalid_entry => return diagnostic.problem orelse .other,
            .missing_environment_variable, .environment_expansion_limit_exceeded => return null,
            else => {},
        }
    }
    // Not loaded, and no reason given: the name isn't in the file as a server.
    return .other;
}

pub fn parseWorkspaceJson(
    alloc: Allocator,
    json_text: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: ProjectMcpChoices,
) Allocator.Error!WorkspaceParseResult {
    return parseWorkspaceJsonInternal(alloc, json_text, scope, choices);
}

fn parseWorkspaceJsonWithEnvironment(
    alloc: Allocator,
    json_text: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: ProjectMcpChoices,
    environment: *const std.process.Environ.Map,
) Allocator.Error!WorkspaceParseResult {
    var result = try parseWorkspaceJsonInternal(alloc, json_text, scope, choices);
    errdefer result.deinit(alloc);
    try expandApprovedWorkspaceConfigs(alloc, &result, environment);
    return result;
}

/// `std.json.parseFromSlice` is iterative; each `mcpServers` entry is bounded to `json_depth.max_depth` (64) via `server_json_depth.within` before fingerprinting so top-level keys stay readable per `ConfigEdit.tla`.
noinline fn parseWorkspaceJsonInternal(
    alloc: Allocator,
    json_text: []const u8,
    scope: mcp_contract.ConfigScope,
    choices: ProjectMcpChoices,
) Allocator.Error!WorkspaceParseResult {
    var result: WorkspaceParseResult = .{};
    errdefer result.deinit(alloc);

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json_text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try result.diagnostics.append(alloc, .{ .cause = .invalid_json });
            return result;
        },
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try result.diagnostics.append(alloc, .{ .cause = .root_must_be_object });
        return result;
    }
    const servers = parsed.value.object.get("mcpServers") orelse return result;
    if (servers != .object) {
        try result.diagnostics.append(alloc, .{ .cause = .servers_must_be_object });
        return result;
    }

    var it = servers.object.iterator();
    while (it.next()) |entry| {
        if (!server_json_depth.within(entry.value_ptr.*, json_depth.max_depth)) {
            try noteInvalidEntry(alloc, &result.diagnostics, false, entry.key_ptr.*, error.McpConfigTooDeep, entry.value_ptr.*);
            continue;
        }
        var config = parseServerEntry(alloc, entry.key_ptr.*, entry.value_ptr.*, .{
            .source = .workspace,
            .scope = scope,
            .force_optional = true,
            .allow_stored_credentials = false,
            .allow_authorization_header = true,
            .workspace_admission = .pending,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try noteInvalidEntry(alloc, &result.diagnostics, false, entry.key_ptr.*, err, entry.value_ptr.*);
                continue;
            },
        };
        errdefer config.deinit(alloc);
        config.fingerprint = try entryFingerprint(parsed.arena.allocator(), entry.value_ptr.*);
        switch (resolveAdmission(config.name, config.fingerprint, choices)) {
            .approved => config.workspace_admission = .approved,
            .legacy => {
                config.workspace_admission = .approved;
                config.needs_pin = true;
            },
            .changed => {
                config.approval_changed = true;
                try result.diagnostics.ensureUnusedCapacity(alloc, 1);
                result.diagnostics.appendAssumeCapacity(.{ .server_name = try alloc.dupe(u8, config.name), .cause = .server_changed });
            },
            .rejected => config.workspace_admission = .rejected,
            .pending => {},
        }
        try result.configs.append(alloc, config);
    }
    return result;
}

pub fn expandApprovedWorkspaceConfigs(
    alloc: Allocator,
    result: *WorkspaceParseResult,
    environment: *const std.process.Environ.Map,
) Allocator.Error!void {
    return expandConfigs(alloc, &result.configs, &result.diagnostics, environment, false);
}

/// Expands `${VAR}` in profile servers too, as the MCP host does; a
/// server that can't be expanded is dropped
/// with a diagnostic, as in `.mcp.json`.
pub fn expandProfileConfigs(
    alloc: Allocator,
    configs: *std.ArrayList(McpServerConfig),
    diagnostics: *std.ArrayList(WorkspaceDiagnostic),
    environment: *const std.process.Environ.Map,
) Allocator.Error!void {
    return expandConfigs(alloc, configs, diagnostics, environment, true);
}

fn expandConfigs(
    alloc: Allocator,
    configs: *std.ArrayList(McpServerConfig),
    diagnostics: *std.ArrayList(WorkspaceDiagnostic),
    environment: *const std.process.Environ.Map,
    profile: bool,
) Allocator.Error!void {
    var expansion_budget = WorkspaceExpansionBudget.init();
    var index: usize = 0;
    while (index < configs.items.len) {
        const config = &configs.items[index];
        const expands = if (profile) config.source == .profile else config.workspace_admission == .approved;
        if (!expands) {
            index += 1;
            continue;
        }
        const failure = try expandWorkspaceConfig(
            alloc,
            config,
            environment,
            &expansion_budget,
        ) orelse {
            index += 1;
            continue;
        };
        const server_name = try alloc.dupe(u8, config.name);
        errdefer mem_utils.free(alloc, server_name);
        switch (failure) {
            .missing => |missing| {
                errdefer mem_utils.free(alloc, missing.variable_name);
                try diagnostics.append(alloc, .{
                    .profile = profile,
                    .server_name = server_name,
                    .environment_variable = missing.variable_name,
                    .environment_field = missing.field,
                    .cause = .missing_environment_variable,
                });
            },
            .invalid => try diagnostics.append(alloc, .{
                .profile = profile,
                .server_name = server_name,
                .cause = .invalid_entry,
                .problem = .variable,
            }),
            .limit_exceeded => try diagnostics.append(alloc, .{
                .profile = profile,
                .server_name = server_name,
                .cause = .environment_expansion_limit_exceeded,
            }),
        }
        var removed = configs.orderedRemove(index);
        removed.deinit(alloc);
    }
}

const max_rendered_environment_name_bytes: usize = 128;
const max_expanded_workspace_value_bytes: usize = 1024 * 1024;
const max_expanded_workspace_total_bytes: usize = 1024 * 1024;

const WorkspaceExpansionBudget = struct {
    remaining: usize,

    fn init() WorkspaceExpansionBudget {
        return .{ .remaining = max_expanded_workspace_total_bytes };
    }

    fn consume(self: *WorkspaceExpansionBudget, byte_count: usize) bool {
        if (byte_count > self.remaining) {
            self.remaining = 0;
            return false;
        }
        self.remaining -= byte_count;
        return true;
    }
};

const WorkspaceTemplateExpansion = union(enum) {
    expanded: []u8,
    missing: []u8,
    invalid,
    limit_exceeded,

    pub fn deinit(self: *WorkspaceTemplateExpansion, alloc: Allocator) void {
        switch (self.*) {
            .expanded, .missing => |value| alloc.free(value),
            .invalid, .limit_exceeded => {},
        }
        self.* = undefined;
    }
};

fn expandWorkspaceTemplate(
    alloc: Allocator,
    input: []const u8,
    environment: *const std.process.Environ.Map,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!WorkspaceTemplateExpansion {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);

    var cursor: usize = 0;
    while (cursor < input.len) {
        const relative_start = std.mem.find(u8, input[cursor..], "${") orelse {
            if (!try appendExpandedBytes(alloc, &output, input[cursor..], budget)) return .limit_exceeded;
            return .{ .expanded = try output.toOwnedSlice(alloc) };
        };
        const start = cursor + relative_start;
        // `$${` is a literal `${`, so a server that expands its own
        // variables, such as mcp-remote, receives the placeholder unchanged.
        if (start > cursor and input[start - 1] == '$') {
            if (!try appendExpandedBytes(alloc, &output, input[cursor .. start - 1], budget)) return .limit_exceeded;
            if (!try appendExpandedBytes(alloc, &output, "${", budget)) return .limit_exceeded;
            cursor = start + 2;
            continue;
        }
        if (!try appendExpandedBytes(alloc, &output, input[cursor..start], budget)) return .limit_exceeded;
        const expression_start = start + 2;
        const relative_end = std.mem.findScalar(u8, input[expression_start..], '}') orelse
            return .invalid;
        const end = expression_start + relative_end;
        const expression = input[expression_start..end];
        const default_marker = std.mem.find(u8, expression, ":-");
        const variable_name = if (default_marker) |index| expression[0..index] else expression;
        const default_value = if (default_marker) |index| expression[index + 2 ..] else null;
        if (!isValidEnvName(variable_name)) {
            return .invalid;
        }
        const replacement = environment.get(variable_name) orelse default_value orelse {
            return .{ .missing = try alloc.dupe(u8, variable_name) };
        };
        if (!try appendExpandedBytes(alloc, &output, replacement, budget)) return .limit_exceeded;
        cursor = end + 1;
    }
    return .{ .expanded = try output.toOwnedSlice(alloc) };
}

fn appendExpandedBytes(
    alloc: Allocator,
    output: *std.ArrayList(u8),
    bytes: []const u8,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!bool {
    if (output.items.len > max_expanded_workspace_value_bytes or
        bytes.len > max_expanded_workspace_value_bytes - output.items.len)
    {
        return false;
    }
    if (!budget.consume(bytes.len)) return false;
    try output.appendSlice(alloc, bytes);
    return true;
}

const WorkspaceExpansionFailure = union(enum) {
    missing: struct {
        field: WorkspaceEnvironmentField,
        variable_name: []u8,
    },
    invalid,
    limit_exceeded,
};

fn expandWorkspaceConfig(
    alloc: Allocator,
    config: *McpServerConfig,
    environment: *const std.process.Environ.Map,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!?WorkspaceExpansionFailure {
    if (config.command) |*command| {
        if (try expandOwnedConstWorkspaceValue(alloc, command, environment, .command, budget)) |failure| {
            return failure;
        }
    }
    for (@constCast(config.args)) |*argument| {
        if (try expandOwnedConstWorkspaceValue(alloc, argument, environment, .argument, budget)) |failure| {
            return failure;
        }
    }
    for (config.env) |*entry| {
        if (try expandOwnedMutableWorkspaceValue(alloc, &entry.value, environment, .environment, budget)) |failure| {
            return failure;
        }
    }
    for (config.headers) |*header| {
        if (try expandOwnedMutableWorkspaceValue(alloc, &header.value, environment, .http_header, budget)) |failure| {
            return failure;
        }
    }
    http_config.validateStaticHeaders(config.headers) catch return .invalid;
    return null;
}

fn expandOwnedConstWorkspaceValue(
    alloc: Allocator,
    value: *[]const u8,
    environment: *const std.process.Environ.Map,
    field: WorkspaceEnvironmentField,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!?WorkspaceExpansionFailure {
    var expansion = try expandWorkspaceTemplate(alloc, value.*, environment, budget);
    switch (expansion) {
        .expanded => |expanded| {
            alloc.free(value.*);
            value.* = expanded;
            expansion = undefined;
            return null;
        },
        .missing => |variable_name| {
            expansion = undefined;
            return .{ .missing = .{
                .field = field,
                .variable_name = variable_name,
            } };
        },
        .invalid => return .invalid,
        .limit_exceeded => return .limit_exceeded,
    }
}

fn expandOwnedMutableWorkspaceValue(
    alloc: Allocator,
    value: *[]u8,
    environment: *const std.process.Environ.Map,
    field: WorkspaceEnvironmentField,
    budget: *WorkspaceExpansionBudget,
) Allocator.Error!?WorkspaceExpansionFailure {
    var borrowed: []const u8 = value.*;
    const failure = try expandOwnedConstWorkspaceValue(
        alloc,
        &borrowed,
        environment,
        field,
        budget,
    );
    value.* = @constCast(borrowed);
    return failure;
}

pub noinline fn parseChoices(
    alloc: Allocator,
    workspace_value: ?std.json.Value,
    diagnostics: *std.ArrayList(WorkspaceDiagnostic),
) !ProjectMcpChoices {
    const value = workspace_value orelse return .{};
    if (value != .object) return error.InvalidProjectMcpChoices;
    const object = value.object;
    const approved: [][]u8 = if (object.get(enabled_servers_key)) |field|
        try parseUniqueStringArray(alloc, field)
    else
        @constCast(&.{});
    var approved_owned = true;
    errdefer if (approved_owned) freeOwnedStrings(alloc, approved);
    const rejected: [][]u8 = if (object.get(disabled_servers_key)) |field|
        try parseUniqueStringArray(alloc, field)
    else
        @constCast(&.{});
    var rejected_owned = true;
    errdefer if (rejected_owned) freeOwnedStrings(alloc, rejected);
    const enable_all = if (object.get(enable_all_key)) |field| blk: {
        if (field != .bool) return error.InvalidProjectMcpChoices;
        break :blk field.bool;
    } else false;

    var normalized_approved: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &normalized_approved);
    try normalized_approved.ensureTotalCapacity(alloc, approved.len);
    for (approved) |name| {
        const server = splitEntry(name).name;
        if (containsName(rejected, server)) {
            const server_name = try alloc.dupe(u8, server);
            errdefer mem_utils.free(alloc, server_name);
            try diagnostics.append(alloc, .{
                .server_name = server_name,
                .cause = .approved_rejected_overlap,
            });
            continue;
        }
        normalized_approved.appendAssumeCapacity(try alloc.dupe(u8, name));
    }
    freeOwnedStrings(alloc, approved);
    approved_owned = false;
    const normalized = try normalized_approved.toOwnedSlice(alloc);
    errdefer freeOwnedStrings(alloc, normalized);
    rejected_owned = false;
    return .{
        .enable_all = enable_all,
        .approved = normalized,
        .rejected = rejected,
    };
}

pub noinline fn applyAction(
    alloc: Allocator,
    current: ProjectMcpChoices,
    action: ProjectMcpAction,
) !ProjectMcpTransition {
    var approved: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &approved);
    var rejected: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &rejected);

    switch (action) {
        .approve => |entry| {
            try appendNamesExcept(alloc, &approved, current.approved, null);
            try setApproved(alloc, &approved, entry);
            try appendNamesExcept(alloc, &rejected, current.rejected, .{ .value = splitEntry(entry).name, .strip_hash = false });
        },
        .reject => |name| {
            try appendNamesExcept(alloc, &approved, current.approved, .{ .value = name, .strip_hash = true });
            try appendNamesExcept(alloc, &rejected, current.rejected, null);
            if (!containsName(rejected.items, name)) try appendOwnedName(alloc, &rejected, name);
        },
        .approve_all, .pin => |entries| {
            try appendNamesExcept(alloc, &approved, current.approved, null);
            for (entries) |entry| {
                const name = splitEntry(entry).name;
                if (if (action == .approve_all) !containsName(current.rejected, name) else resolveAdmission(name, 2, current) == .legacy) {
                    try setApproved(alloc, &approved, entry);
                }
            }
            try appendNamesExcept(alloc, &rejected, current.rejected, null);
        },
        .revoke_all => try appendNamesExcept(alloc, &rejected, current.rejected, null),
        .reset => {},
    }

    const approved_slice = try approved.toOwnedSlice(alloc);
    errdefer freeOwnedStrings(alloc, approved_slice);
    const rejected_slice = try rejected.toOwnedSlice(alloc);
    return .{
        .choices = .{
            .enable_all = switch (action) {
                .approve_all, .pin, .revoke_all, .reset => false,
                else => current.enable_all,
            },
            .approved = approved_slice,
            .rejected = rejected_slice,
        },
    };
}

pub const Admission = enum { pending, approved, legacy, changed, rejected };

pub noinline fn splitEntry(entry: []const u8) struct { name: []const u8, hash: u64 } {
    return splitAt(entry, '\t');
}

noinline fn splitAt(entry: []const u8, sep: u8) @TypeOf(splitEntry("")) {
    const at = std.mem.findScalarLast(u8, entry, sep) orelse return .{ .name = entry, .hash = 0 };
    if (at == 0 or entry.len - at != 17) return .{ .name = entry, .hash = 0 };
    var h: u64 = 0;
    for (entry[at + 1 ..]) |b| {
        const d: u8 = if (b >= '0' and b <= '9') b - '0' else if (b >= 'a' and b <= 'f') b - 'a' + 10 else return .{ .name = entry, .hash = 0 };
        h = (h << 4) | d;
    }
    return .{ .name = entry[0..at], .hash = if (h == 0) 2 else h };
}

pub noinline fn formatEntry(alloc: Allocator, name: []const u8, hash: u64) Allocator.Error![]u8 {
    return fmt_rt.allocPrint(alloc, "{s}\t{x:0>16}", .{ name, hash });
}

pub noinline fn formatEntries(alloc: Allocator, configs: []const McpServerConfig, only_needs_pin: bool) Allocator.Error![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &out);
    for (configs) |*cfg| {
        if (only_needs_pin and !cfg.needs_pin) continue;
        try out.append(alloc, try formatEntry(alloc, cfg.name, cfg.fingerprint));
    }
    return out.toOwnedSlice(alloc);
}

pub noinline fn formatMetaNames(alloc: Allocator, c: *const McpServerConfig) Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var env = false;
    for (c.env) |e| try appendMeta(alloc, &out, "env: ", &env, e.key);
    for (c.header_env) |h| try appendMeta(alloc, &out, "env: ", &env, h.env);
    inline for (.{ c.bearer_token_env, if (c.auth) |a| a.client_secret_env else null }) |v| if (v) |s| try appendMeta(alloc, &out, "env: ", &env, s);
    var hdr = false;
    const hlabel: []const u8 = if (env) " · headers: " else "headers: ";
    for (c.headers) |h| try appendMeta(alloc, &out, hlabel, &hdr, h.name);
    for (c.header_env) |h| try appendMeta(alloc, &out, hlabel, &hdr, h.name);
    return if (out.items.len == 0) null else try out.toOwnedSlice(alloc);
}

noinline fn appendMeta(alloc: Allocator, out: *std.ArrayList(u8), label: []const u8, started: *bool, name: []const u8) Allocator.Error!void {
    try out.appendSlice(alloc, if (started.*) ", " else label);
    started.* = true;
    try out.appendSlice(alloc, name);
}

noinline fn entryFingerprint(arena: Allocator, value: std.json.Value) Allocator.Error!u64 {
    var buf: [256]u8 = undefined;
    var hashing: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&buf);
    hashing.hasher.update("fx-mcp-v1\x00");
    text_utils.writeSortedJson(arena, &hashing.writer, value) catch return error.OutOfMemory;
    hashing.writer.flush() catch return error.OutOfMemory;
    return std.mem.readInt(u64, hashing.hasher.finalResult()[0..8], .big) | 1;
}

pub noinline fn resolveAdmission(
    name: []const u8,
    fp: u64,
    choices: ProjectMcpChoices,
) Admission {
    if (containsName(choices.rejected, name)) return .rejected;
    var state: Admission = .pending;
    for (choices.approved) |entry| {
        const parts = splitEntry(entry);
        if (!std.mem.eql(u8, parts.name, name)) continue;
        if (parts.hash != 0) {
            if (parts.hash != fp) return .changed;
            state = .approved;
        } else if (state == .pending and splitAt(entry, '@').hash == 0 and text_utils.isTerminalSafe(entry)) {
            state = .legacy;
        }
    }
    if (state == .pending and choices.enable_all) return .legacy;
    return state;
}

pub fn mergeNative(
    alloc: Allocator,
    primary: *std.ArrayList(McpServerConfig),
    workspace: *std.ArrayList(McpServerConfig),
) !std.ArrayList(McpServerConfig) {
    var merged: std.ArrayList(McpServerConfig) = .empty;
    errdefer deinitConfigs(alloc, &merged);
    try merged.ensureTotalCapacity(alloc, primary.items.len + workspace.items.len);
    while (primary.items.len > 0) merged.appendAssumeCapacity(primary.orderedRemove(0));
    while (workspace.items.len > 0) {
        var candidate = workspace.orderedRemove(0);
        if (configNamePresent(merged.items, candidate.name)) {
            candidate.deinit(alloc);
            continue;
        }
        merged.appendAssumeCapacity(candidate);
    }
    return merged;
}

pub fn appendWorkspaceAfterAcpPrimary(
    alloc: Allocator,
    output: *std.ArrayList(McpServerConfig),
    workspace: *std.ArrayList(McpServerConfig),
) !void {
    const primary_len = output.items.len;
    try output.ensureUnusedCapacity(alloc, workspace.items.len);
    while (workspace.items.len > 0) {
        var candidate = workspace.orderedRemove(0);
        if (configNamePresent(output.items[0..primary_len], candidate.name)) {
            candidate.deinit(alloc);
            continue;
        }
        output.appendAssumeCapacity(candidate);
    }
}

inline fn failServerConfig(err: anytype) @TypeOf(err)!McpServerConfig {
    return @errorCast(failServerConfigDynamic(err));
}

noinline fn failServerConfigDynamic(err: anyerror) anyerror!McpServerConfig {
    return err;
}

test "the skip note for an entry whose URL fx won't use says why, and the strict parse keeps its one error" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { url: []const u8, problem: EntryProblem }{
        .{ .url = "http://example.com/mcp", .problem = .url_insecure },
        .{ .url = "https://u:p@x.example/mcp", .problem = .url_credentials },
        .{ .url = "https://x.example/mcp#part", .problem = .url_fragment },
        // JSON escapes, so the entry's URL holds a CR and an LF, and no space; the next one holds a space only.
        .{ .url = "http://[::1]:4321/mcp\\r\\nX-Injected:1", .problem = .url_space_or_control },
        .{ .url = "https://x.example/my mcp", .problem = .url_space_or_control },
        .{ .url = "https:///mcp", .problem = .url_no_host },
        .{ .url = "ftp://x.example/mcp", .problem = .url_scheme },
        .{ .url = "https://", .problem = .url },
    };
    for (cases) |c| {
        const json = try alloc.print("{{\"mcpServers\":{{\"web\":{{\"type\":\"http\",\"url\":\"{s}\"}}}}}}", .{c.url});
        defer alloc.free(json);
        var notes: std.ArrayList(WorkspaceDiagnostic) = .empty;
        defer {
            for (notes.items) |*note| note.deinit(alloc);
            notes.deinit(alloc);
        }
        var configs = try parseProfileServers(alloc, json, &notes);
        defer deinitConfigs(alloc, &configs);
        try std.testing.expectEqual(@as(usize, 0), configs.items.len);
        try std.testing.expectEqual(c.problem, notes.items[0].problem.?);
        const said = try renderWorkspaceDiagnostic(alloc, notes.items[0]);
        defer alloc.free(said);
        const want = try alloc.print("~/.fx/mcp.json server 'web' was skipped: {s}.", .{entryProblemWords(c.problem)});
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, said);
        try std.testing.expectError(error.McpConfigInvalidUrl, parseProfileServers(alloc, json, null));
    }
}

test "a plain http loopback URL with no port is an entry the reader loads, with no skip note" {
    const alloc = std.testing.allocator;
    const json = "{\"mcpServers\":{\"web\":{\"type\":\"http\",\"url\":\"http://localhost/mcp\"}}}";
    var notes: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (notes.items) |*note| note.deinit(alloc);
        notes.deinit(alloc);
    }
    var configs = try parseProfileServers(alloc, json, &notes);
    defer deinitConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), notes.items.len);
}

test "entryProblemIn names why the reader skips an entry, and holds back none for a variable that isn't set" {
    const alloc = std.testing.allocator;
    const text =
        \\{"mcpServers":{
        \\"insecure":{"type":"http","url":"http://example.com/mcp"},
        \\"auth":{"type":"http","url":"https://x.example/mcp","headers":{"authorization":"Bearer x"}},
        \\"var":{"type":"http","url":"https://x.example/mcp","headers":{"X-K":"${"}},
        \\"unset":{"type":"http","url":"https://x.example/mcp","headers":{"X-K":"${FX_PROJECT_CONFIG_UNSET_VAR}"}},
        \\"ok":{"type":"http","url":"https://x.example/mcp"}}}
    ;
    try std.testing.expectEqual(EntryProblem.url_insecure, (try entryProblemIn(alloc, true, text, "insecure")).?);
    try std.testing.expectEqual(EntryProblem.authorization, (try entryProblemIn(alloc, true, text, "auth")).?);
    try std.testing.expectEqual(EntryProblem.variable, (try entryProblemIn(alloc, true, text, "var")).?);
    try std.testing.expect(try entryProblemIn(alloc, true, text, "unset") == null);
    try std.testing.expect(try entryProblemIn(alloc, true, text, "ok") == null);
    // .mcp.json has its own rules: it takes an Authorization header, and not an insecure address.
    try std.testing.expect(try entryProblemIn(alloc, false, text, "auth") == null);
    try std.testing.expectEqual(EntryProblem.url_insecure, (try entryProblemIn(alloc, false, text, "insecure")).?);
    // Not in the file at all.
    try std.testing.expectEqual(EntryProblem.other, (try entryProblemIn(alloc, true, text, "nope")).?);
}

test "misspelledKeyHolding finds the misspelled key that holds a server by that name, and no other" {
    const alloc = std.testing.allocator;
    const text =
        \\{"mcpServers":{"a":{"command":"x"}},"servers":{"note":1,"c":{"command":"z"}},"mcp_servers":{"b":{"url":"https://b.example/mcp"},"d":7}}
    ;
    // Each name is found under the key that holds it; the first key that holds none of them is not the answer.
    try std.testing.expectEqualStrings("mcp_servers", (try misspelledKeyHolding(alloc, text, "b")).?.key());
    try std.testing.expectEqualStrings("servers", (try misspelledKeyHolding(alloc, text, "c")).?.key());
    // A name that is in the real key, in no key, or under a misspelled key as something that is not a server, is not.
    try std.testing.expect(try misspelledKeyHolding(alloc, text, "a") == null);
    try std.testing.expect(try misspelledKeyHolding(alloc, text, "nope") == null);
    try std.testing.expect(try misspelledKeyHolding(alloc, text, "d") == null);
    try std.testing.expect(try misspelledKeyHolding(alloc, text, "note") == null);
    // Without a name it is `misspelledKey`.
    try std.testing.expectEqualStrings((try misspelledKey(alloc, text)).?.key(), (try misspelledKeyHolding(alloc, text, null)).?.key());
    // Keys and names are read as `std.json` decodes them, so an escape does not hide either.
    const escaped =
        \\{"mcp\u005fservers":{"b\u0062":{"command":"y"}}}
    ;
    try std.testing.expectEqualStrings("mcp_servers", (try misspelledKeyHolding(alloc, escaped, "bb")).?.key());
    // The key's bound and its cut are the scan's: a key longer than the bound is named by how it starts.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(alloc);
    try long.appendSlice(alloc, "{\"mcp_servers");
    for (0..70) |_| try long.appendSlice(alloc, "\u{e9}");
    try long.appendSlice(alloc, "\":{\"b\":{\"command\":\"y\"}}}");
    const found = (try misspelledKeyHolding(alloc, long.items, "b")).?;
    try std.testing.expect(found.cut);
    try std.testing.expect(std.unicode.utf8ValidateSlice(found.key()));
    // Text that is not an object, or not JSON, holds nothing.
    try std.testing.expect(try misspelledKeyHolding(alloc, "[1]", "b") == null);
    try std.testing.expect(try misspelledKeyHolding(alloc, "{ nope", "b") == null);
}

test "misspelledKey reads every key and entry, and the load scan gives the same key a note" {
    const alloc = std.testing.allocator;
    // The key's own text is longer than the buffer the load scan normalizes into.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(alloc);
    try long.appendSlice(alloc, "{\"mcp\":{},\"mcp");
    for (0..150) |_| try long.append(alloc, '_');
    try long.appendSlice(alloc, "servers\":{\"b\":{\"command\":\"y\"}}}");
    const found = try foundKey(alloc, long.items);
    try std.testing.expectEqual(@as(usize, mcp_contract.max_profile_config_warning_key_bytes), found.key().len);
    try std.testing.expectEqualStrings("mcp", found.real());

    // Entries that aren't servers first, then a server, past the load scan's 64.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(alloc);
    try wide.appendSlice(alloc, "{\"servers\":{");
    for (0..64) |i| try wide.print(alloc, "\"n{d}\":{d},", .{ i, i });
    try wide.appendSlice(alloc, "\"real\":{\"command\":\"y\"}}}");
    try std.testing.expectEqualStrings("servers", (try foundKey(alloc, wide.items)).key());
    var scanned = try parseProfileDocument(alloc, wide.items, null);
    defer scanned.deinit(alloc);
    try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.suspicious_key_scan_indeterminate, scanned.diagnostic.?.cause);

    // Not misspellings: the real keys, a servers key that holds no servers, text that isn't an object.
    try std.testing.expect(try misspelledKey(alloc, "{\"mcpServers\":{\"a\":{\"command\":\"x\"}}}") == null);
    try std.testing.expect(try misspelledKey(alloc, "{\"servers\":{\"note\":1},\"mcp\":{}}") == null);
    try std.testing.expect(try misspelledKey(alloc, "[1]") == null);
    try std.testing.expect(try misspelledKey(alloc, "{ nope") == null);
    // A key with more letters and digits than any servers name has is not one, whatever it holds.
    try std.testing.expect(try misspelledKey(alloc, "{\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\":{\"b\":{\"command\":\"y\"}}}") == null);
    try std.testing.expect(try misspelledKey(alloc, "{\"mcpservers-and-more-letters-than-a-name-has\":{\"b\":{\"command\":\"y\"}}}") == null);

    // The note at load, which only a caller that asks for notes gets.
    const typo = "{\"mcpServers\":{\"a\":{\"command\":\"x\"}},\"mcp_servers\":{\"b\":{\"command\":\"y\"}}}";
    var notes: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (notes.items) |*note| note.deinit(alloc);
        notes.deinit(alloc);
    }
    var configs = try parseProfileServers(alloc, typo, &notes);
    defer deinitConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqual(@as(usize, 1), notes.items.len);
    const said = try renderWorkspaceDiagnostic(alloc, notes.items[0]);
    defer alloc.free(said);
    try std.testing.expectEqualStrings(
        "~/.fx/mcp.json: the key \"mcp_servers\" looks like a misspelling of \"mcpServers\", so fx doesn't read it. Move its servers into \"mcpServers\", then delete \"mcp_servers\".",
        said,
    );
    // Without notes the load still flags the key, and the edit check finds the same one.
    var strict = try parseProfileDocument(alloc, typo, null);
    defer strict.deinit(alloc);
    try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.suspicious_server_key, strict.diagnostic.?.cause);
    try std.testing.expectEqualStrings("mcp_servers", strict.diagnostic.?.key().?);
    try std.testing.expectEqualStrings("mcp_servers", (try foundKey(alloc, typo)).key());
}

/// The misspelled key of `text`, or a failed test when the scan finds none, so a scan
/// that misses reads as a failure the test names, not a crash.
fn foundKey(alloc: Allocator, text: []const u8) !MisspelledKey {
    return (try misspelledKey(alloc, text)) orelse error.TestUnexpectedResult;
}

/// The text between `starts with "` and the next `" looks` of a note, or null.
fn startsWithQuoted(note: []const u8) ?[]const u8 {
    const open = "starts with \"";
    const at = std.mem.find(u8, note, open) orelse return null;
    const rest = note[at + open.len ..];
    const end = std.mem.find(u8, rest, "\" looks like") orelse return null;
    return rest[0..end];
}

test "a misspelled key too long to show whole is named by how it starts, cut at a character, and never as a key the file lacks" {
    const alloc = std.testing.allocator;
    // The key's text, the servers key it is read as, and whether the note must name it by how it starts.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(alloc);
    try wide.appendSlice(alloc, "mcp_servers");
    for (0..70) |_| try wide.appendSlice(alloc, "\u{e9}"); // 11 + 140 bytes: a cut at 128 lands inside a character
    var underscores: std.ArrayList(u8) = .empty;
    defer underscores.deinit(alloc);
    try underscores.appendSlice(alloc, "mcp_servers");
    for (0..139) |_| try underscores.append(alloc, '_'); // 150 bytes of ASCII
    var controls: std.ArrayList(u8) = .empty;
    defer controls.deinit(alloc);
    try controls.appendSlice(alloc, "mcp_servers");
    for (0..100) |_| try controls.append(alloc, 0x01); // 111 bytes, but each shows as four: the note's text is cut
    const keys = [_][]const u8{ wide.items, underscores.items, controls.items };
    for (keys) |key| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try text.appendSlice(alloc, "{\"");
        for (key) |byte| switch (byte) {
            0x01 => try text.appendSlice(alloc, "\\u0001"),
            else => try text.append(alloc, byte),
        };
        try text.appendSlice(alloc, "\":{\"a\":{\"command\":\"x\"}}}");
        const found = try foundKey(alloc, text.items);
        // What is kept is whole characters of the file's key.
        try std.testing.expect(std.unicode.utf8ValidateSlice(found.key()));
        try std.testing.expect(std.mem.startsWith(u8, key, found.key()));
        const note = try renderWorkspaceDiagnostic(alloc, .{ .profile = true, .cause = .misspelled_key, .misspelled = found });
        defer alloc.free(note);
        try std.testing.expect(std.unicode.utf8ValidateSlice(note));
        // It says the key starts so, and names no key that is not in the file.
        try std.testing.expect(std.mem.find(u8, note, "the key that starts with \"mcp_servers") != null);
        try std.testing.expect(std.mem.find(u8, note, "the key \"mcp_servers") == null);
        try std.testing.expect(std.mem.endsWith(u8, note, "then delete that key."));
        // The quoted start is a start of the key, as the terminal-safe text shows it.
        const quoted = startsWithQuoted(note).?;
        try std.testing.expect(std.mem.startsWith(u8, quoted, "mcp_servers"));
        try std.testing.expect(std.mem.startsWith(u8, key, std.mem.trimEnd(u8, quoted, ".")) or std.mem.find(u8, quoted, "\\x01") != null);
    }
    // A key that fits is named whole, as before.
    const whole = try foundKey(alloc, "{\"mcp_servers\":{\"a\":{\"command\":\"x\"}}}");
    const said = try renderWorkspaceDiagnostic(alloc, .{ .profile = true, .cause = .misspelled_key, .misspelled = whole });
    defer alloc.free(said);
    try std.testing.expect(std.mem.find(u8, said, "the key \"mcp_servers\" looks like") != null);
    try std.testing.expect(std.mem.find(u8, said, "starts with") == null);
}

test "project config failures preserve exact error types and identities" {
    const invalid = failServerConfig(error.McpConfigInvalidType);
    try std.testing.expect(
        @TypeOf(invalid) == error{McpConfigInvalidType}!McpServerConfig,
    );
    try std.testing.expectError(error.McpConfigInvalidType, invalid);
    try std.testing.expectError(
        error.McpConfigServerMustBeObject,
        failServerConfig(error.McpConfigServerMustBeObject),
    );
    try std.testing.expectError(error.OutOfMemory, failServerConfig(error.OutOfMemory));

    const invalid_profile = failProfileParse(error.McpConfigInvalidJson);
    try std.testing.expect(
        @TypeOf(invalid_profile) == error{McpConfigInvalidJson}!ProfileParseResult,
    );
    try std.testing.expectError(error.McpConfigInvalidJson, invalid_profile);
}

fn parseServerEntry(
    alloc: Allocator,
    name: []const u8,
    value: std.json.Value,
    policy: ParsePolicy,
) !McpServerConfig {
    if (name.len == 0) return failServerConfig(error.McpConfigEmptyName);
    if (serverNameReadsAsOption(name)) return failServerConfig(error.McpConfigLeadingDashName);
    if (value != .object) return failServerConfig(error.McpConfigServerMustBeObject);
    if (!mcp_contract.sourceAllowsScope(policy.source, policy.scope) or
        !mcp_contract.sourceAllowsWorkspaceAdmission(policy.source, policy.workspace_admission))
    {
        return failServerConfig(error.McpConfigPolicyInvalid);
    }
    const object = value.object;
    const type_value = object.get("type");
    const type_string = if (type_value) |kind_value|
        (if (kind_value == .string) kind_value.string else return failServerConfig(error.McpConfigInvalidType))
    else
        "local";
    // Other clients' files spell Streamable HTTP out.
    const transport: McpTransport = if (std.mem.eql(u8, type_string, "sse"))
        .sse
    else if (std.mem.eql(u8, type_string, "http") or std.mem.eql(u8, type_string, "streamable-http"))
        .http
    else
        .stdio;
    if (transport == .stdio and
        !std.mem.eql(u8, type_string, "local") and
        !std.mem.eql(u8, type_string, "stdio")) return failServerConfig(error.McpConfigInvalidType);

    const enabled = if (object.get("enabled")) |field|
        if (field == .bool) field.bool else return failServerConfig(error.McpConfigInvalidEnabled)
    else
        true;
    // One copy of a stdio server for every session whose config matches;
    // a server that keeps state per client says false.
    const shared = if (object.get("shared")) |field|
        if (field == .bool) field.bool else return failServerConfig(error.McpConfigInvalidShared)
    else
        true;
    const configured_required = if (object.get("required")) |field|
        if (field == .bool) field.bool else return failServerConfig(error.McpConfigInvalidRequired)
    else
        false;
    const required = if (policy.force_optional) false else configured_required;

    if (transport != .stdio) {
        const url_value = object.get("url") orelse return failServerConfig(error.McpConfigMissingUrl);
        if (url_value != .string) return failServerConfig(error.McpConfigInvalidUrl);
        http_config.validateEndpoint(url_value.string) catch return failServerConfig(error.McpConfigInvalidUrl);
        const timeouts = try parseTimeouts(object);
        const env = try parseSelectedEnvironment(alloc, object);
        errdefer freeEnvVars(alloc, env);
        const headers = try parseRemoteHeaders(
            alloc,
            object,
            policy.allow_authorization_header,
        );
        errdefer freeHttpHeaders(alloc, headers);
        const header_env = try parseRemoteHeaderEnv(alloc, object);
        errdefer freeHttpHeaderEnv(alloc, header_env);
        const bearer_token_env = try parseOptionalOwnedString(alloc, object, "bearer_token_env");
        errdefer if (bearer_token_env) |field| mem_utils.free(alloc, field);
        if (bearer_token_env) |field| if (!isValidEnvName(field)) return failServerConfig(error.McpConfigInvalidBearerEnvironment);
        var auth = parseProfileAuth(alloc, object) catch |err| switch (err) {
            error.OutOfMemory => return failServerConfig(error.OutOfMemory),
            else => return failServerConfig(error.McpConfigInvalidOAuth),
        };
        errdefer if (auth) |*field| field.deinit(alloc);
        const owned_name = try alloc.dupe(u8, name);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_url = try alloc.dupe(u8, url_value.string);
        return .{
            .name = owned_name,
            .source = policy.source,
            .scope = policy.scope,
            .required = required,
            .transport = transport,
            .url = owned_url,
            .env = env,
            .headers = headers,
            .header_env = header_env,
            .bearer_token_env = bearer_token_env,
            .auth = auth,
            .allow_stored_credentials = policy.allow_stored_credentials,
            .enabled = enabled,
            .shared = shared,
            .workspace_admission = policy.workspace_admission,
            .startup_timeout_ms = timeouts.startup_ms,
            .operation_timeout_ms = timeouts.operation_ms,
        };
    }

    const timeouts = try parseTimeouts(object);
    const restart_limit = parseUnsignedPolicy(
        object,
        "restart_limit",
        mcp_contract.default_restart_limit,
        0,
        std.math.maxInt(u8),
    ) catch return failServerConfig(error.McpConfigInvalidRestartLimit);
    // The usual mistake: a remote server copied without its type.
    if (type_value == null and object.get("url") != null) return failServerConfig(error.McpConfigUrlWithoutType);
    const command = parseCommandSpec(alloc, object) catch |err| switch (err) {
        error.OutOfMemory => return failServerConfig(error.OutOfMemory),
        else => return failServerConfig(error.McpConfigInvalidCommand),
    };
    errdefer freeParsedCommandSpec(alloc, command);
    const env = try parseSelectedEnvironment(alloc, object);
    errdefer freeEnvVars(alloc, env);
    return .{
        .name = try alloc.dupe(u8, name),
        .source = policy.source,
        .scope = policy.scope,
        .required = required,
        .transport = .stdio,
        .command = command.command,
        .args = command.args,
        .env = env,
        .enabled = enabled,
        .shared = shared,
        .workspace_admission = policy.workspace_admission,
        .startup_timeout_ms = timeouts.startup_ms,
        .operation_timeout_ms = timeouts.operation_ms,
        .restart_limit = @intCast(restart_limit),
    };
}

fn parseTimeouts(object: std.json.ObjectMap) error{
    McpConfigInvalidStartupTimeout,
    McpConfigInvalidOperationTimeout,
}!ParsedTimeouts {
    const startup_ms = parseUnsignedPolicy(
        object,
        "startup_timeout_ms",
        mcp_contract.default_startup_timeout_ms,
        1,
        std.math.maxInt(u32),
    ) catch return error.McpConfigInvalidStartupTimeout;
    const operation_ms = parseUnsignedPolicy(
        object,
        "operation_timeout_ms",
        mcp_contract.default_operation_timeout_ms,
        1,
        std.math.maxInt(u32),
    ) catch return error.McpConfigInvalidOperationTimeout;
    return .{
        .startup_ms = @intCast(startup_ms),
        .operation_ms = @intCast(operation_ms),
    };
}

fn parseRemoteHeaders(
    alloc: Allocator,
    object: std.json.ObjectMap,
    allow_authorization: bool,
) ![]McpHttpHeader {
    const value = object.get("headers") orelse return @constCast(&.{});
    if (value != .object) return error.McpConfigInvalidHeaders;
    var headers: std.ArrayList(McpHttpHeader) = .empty;
    errdefer freeHttpHeaderList(alloc, &headers);
    try headers.ensureTotalCapacity(alloc, value.object.count());
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) return error.McpConfigInvalidHeaders;
        if (!allow_authorization and std.ascii.eqlIgnoreCase(entry.key_ptr.*, "authorization")) return error.McpConfigAuthorizationHeader;
        const owned_name = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_value = try alloc.dupe(u8, entry.value_ptr.*.string);
        headers.appendAssumeCapacity(.{ .name = owned_name, .value = owned_value });
    }
    http_config.validateStaticHeaders(headers.items) catch return error.McpConfigInvalidHeaders;
    return headers.toOwnedSlice(alloc);
}

fn parseRemoteHeaderEnv(alloc: Allocator, object: std.json.ObjectMap) ![]McpHttpHeaderEnv {
    const value = object.get("header_env") orelse return @constCast(&.{});
    if (value != .object) return error.McpConfigInvalidHeaders;
    var refs: std.ArrayList(McpHttpHeaderEnv) = .empty;
    errdefer freeHttpHeaderEnvList(alloc, &refs);
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "authorization")) return error.McpConfigAuthorizationHeader;
        if (entry.value_ptr.* != .string or
            !isValidEnvName(entry.value_ptr.*.string)) return error.McpConfigInvalidHeaders;
        for (refs.items) |previous| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, previous.name)) return error.McpConfigInvalidHeaders;
        }
        const owned_name = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, owned_name);
        const owned_env = try alloc.dupe(u8, entry.value_ptr.*.string);
        errdefer mem_utils.free(alloc, owned_env);
        try refs.append(alloc, .{
            .name = owned_name,
            .env = owned_env,
        });
    }
    const validation = try alloc.alloc(McpHttpHeader, refs.items.len);
    defer alloc.free(validation);
    for (refs.items, 0..) |ref, index| validation[index] = .{ .name = ref.name, .value = @constCast("value") };
    http_config.validateStaticHeaders(validation) catch return error.McpConfigInvalidHeaders;
    return refs.toOwnedSlice(alloc);
}

fn parseProfileAuth(alloc: Allocator, object: std.json.ObjectMap) !?McpAuthConfig {
    const value = object.get("oauth") orelse return null;
    if (value != .object) return error.McpConfigInvalidOAuth;
    const auth_object = value.object;
    var auth: McpAuthConfig = .{};
    errdefer auth.deinit(alloc);
    auth.resource = try parseOptionalOwnedString(alloc, auth_object, "resource");
    auth.client_id = try parseOptionalOwnedString(alloc, auth_object, "client_id");
    auth.client_secret_env = try parseOptionalOwnedString(alloc, auth_object, "client_secret_env");
    auth.client_metadata_url = try parseOptionalOwnedString(alloc, auth_object, "client_metadata_url");
    if (auth_object.get("scopes")) |field| {
        auth.scopes = try parseStringArray(alloc, field);
    }
    auth.callback_port = try parseOptionalPort(auth_object, "callback_port");
    if (auth.client_secret_env) |field| {
        if (!isValidEnvName(field) or auth.client_id == null) return error.McpConfigInvalidOAuth;
    }
    if (auth.resource) |field| http_config.validateOAuthResource(field) catch return error.McpConfigInvalidOAuth;
    if (auth.client_metadata_url) |field| http_config.validateClientMetadataUrl(field) catch return error.McpConfigInvalidOAuth;
    return auth;
}

fn parseOptionalPort(object: std.json.ObjectMap, key: []const u8) !?u16 {
    const value = object.get(key) orelse return null;
    if (value != .integer) return error.McpConfigInvalidOAuth;
    if (value.integer < 1 or value.integer > 65535) return error.McpConfigInvalidOAuth;
    return @intCast(value.integer);
}

fn parseOptionalOwnedString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or std.mem.trim(u8, value.string, " \t\r\n").len == 0) return error.McpConfigInvalidOAuth;
    return @as(?[]u8, try alloc.dupe(u8, value.string));
}

fn isValidEnvName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    for (value[1..]) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

fn parseUnsignedPolicy(
    object: std.json.ObjectMap,
    key: []const u8,
    default_value: anytype,
    min_value: u64,
    max_value: u64,
) !u64 {
    const value = object.get(key) orelse return @intCast(default_value);
    if (value != .integer or value.integer < 0) return error.McpConfigInvalidPolicy;
    const parsed = std.math.cast(u64, value.integer) orelse return error.McpConfigInvalidPolicy;
    if (parsed < min_value or parsed > max_value) return error.McpConfigInvalidPolicy;
    return parsed;
}

fn parseSelectedEnvironment(alloc: Allocator, object: std.json.ObjectMap) ![]McpEnvVar {
    const value = if (object.get("environment")) |environment|
        environment
    else
        object.get("env") orelse return @constCast(&.{});
    return parseEnvironment(alloc, value);
}

const ParsedCommandSpec = struct { command: []u8, args: [][]u8 };

fn parseCommandSpec(alloc: Allocator, object: std.json.ObjectMap) !ParsedCommandSpec {
    const command_value = object.get("command") orelse return error.McpMissingCommand;
    switch (command_value) {
        .string => {
            const args: [][]u8 = if (object.get("args")) |field|
                try parseStringArray(alloc, field)
            else
                @constCast(&.{});
            errdefer freeOwnedStrings(alloc, args);
            return .{
                .command = try alloc.dupe(u8, command_value.string),
                .args = args,
            };
        },
        .array => {
            if (command_value.array.items.len == 0 or command_value.array.items[0] != .string) {
                return error.McpMissingCommand;
            }
            const command = try alloc.dupe(u8, command_value.array.items[0].string);
            errdefer mem_utils.free(alloc, command);
            const args = try alloc.alloc([]u8, command_value.array.items.len - 1);
            errdefer mem_utils.free(alloc, args);
            var initialized: usize = 0;
            errdefer for (args[0..initialized]) |arg| mem_utils.free(alloc, arg);
            for (command_value.array.items[1..], 0..) |field, index| {
                if (field != .string) return error.McpMissingCommand;
                args[index] = try alloc.dupe(u8, field.string);
                initialized += 1;
            }
            return .{ .command = command, .args = args };
        },
        else => return error.McpMissingCommand,
    }
}

fn freeParsedCommandSpec(alloc: Allocator, spec: ParsedCommandSpec) void {
    alloc.free(spec.command);
    freeOwnedStrings(alloc, spec.args);
}

fn parseEnvironment(alloc: Allocator, value: std.json.Value) ![]McpEnvVar {
    if (value != .object) return error.McpConfigInvalidEnvironment;
    var vars: std.ArrayList(McpEnvVar) = .empty;
    errdefer {
        for (vars.items) |entry| {
            alloc.free(entry.key);
            alloc.free(entry.value);
        }
        vars.deinit(alloc);
    }
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .string) return error.McpConfigInvalidEnvironment;
        const key = try alloc.dupe(u8, entry.key_ptr.*);
        errdefer mem_utils.free(alloc, key);
        const entry_value = try alloc.dupe(u8, entry.value_ptr.*.string);
        errdefer mem_utils.free(alloc, entry_value);
        try vars.append(alloc, .{
            .key = key,
            .value = entry_value,
        });
    }
    return vars.toOwnedSlice(alloc);
}

fn parseStringArray(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.McpConfigInvalidStringArray;
    const items = try alloc.alloc([]u8, value.array.items.len);
    errdefer mem_utils.free(alloc, items);
    var initialized: usize = 0;
    errdefer for (items[0..initialized]) |item| mem_utils.free(alloc, item);
    for (value.array.items, 0..) |field, index| {
        if (field != .string) return error.McpConfigInvalidStringArray;
        items[index] = try alloc.dupe(u8, field.string);
        initialized += 1;
    }
    return items;
}

fn parseUniqueStringArray(alloc: Allocator, value: std.json.Value) ![][]u8 {
    const parsed = try parseStringArray(alloc, value);
    var parsed_owned = true;
    errdefer if (parsed_owned) freeOwnedStrings(alloc, parsed);
    var unique: std.ArrayList([]u8) = .empty;
    errdefer freeOwnedList(alloc, &unique);
    for (parsed) |name| {
        if (name.len == 0) return error.InvalidProjectMcpChoices;
        if (!containsName(unique.items, name)) try appendOwnedName(alloc, &unique, name);
    }
    freeOwnedStrings(alloc, parsed);
    parsed_owned = false;
    return unique.toOwnedSlice(alloc);
}

noinline fn setApproved(alloc: Allocator, approved: *std.ArrayList([]u8), entry: []const u8) !void {
    const name = splitEntry(entry).name;
    var i: usize = 0;
    while (i < approved.items.len) {
        if (std.mem.eql(u8, splitEntry(approved.items[i]).name, name)) {
            alloc.free(approved.orderedRemove(i));
        } else i += 1;
    }
    try appendOwnedName(alloc, approved, entry);
}

noinline fn appendNamesExcept(
    alloc: Allocator,
    output: *std.ArrayList([]u8),
    input: []const []const u8,
    excluded: ?struct { value: []const u8, strip_hash: bool },
) !void {
    for (input) |name| {
        if (excluded) |ex| if (std.mem.eql(u8, if (ex.strip_hash) splitEntry(name).name else name, ex.value)) continue;
        if (!containsName(output.items, name)) try appendOwnedName(alloc, output, name);
    }
}

noinline fn appendOwnedName(
    alloc: Allocator,
    output: *std.ArrayList([]u8),
    name: []const u8,
) !void {
    const owned = try alloc.dupe(u8, name);
    errdefer mem_utils.free(alloc, owned);
    try output.append(alloc, owned);
}

fn cloneStrings(alloc: Allocator, values: []const []const u8) ![][]u8 {
    const result = try alloc.alloc([]u8, values.len);
    errdefer mem_utils.free(alloc, result);
    var initialized: usize = 0;
    errdefer for (result[0..initialized]) |value| mem_utils.free(alloc, value);
    for (values, 0..) |value, index| {
        result[index] = try alloc.dupe(u8, value);
        initialized += 1;
    }
    return result;
}

noinline fn containsName(values: []const []const u8, name: []const u8) bool {
    for (values) |value| if (std.mem.eql(u8, value, name)) return true;
    return false;
}

/// Whether a server of `configs` has this name: the one rule for which of two servers keeps a name, in `mergeNative`,
/// `appendWorkspaceAfterAcpPrimary`, and the host's compose (`builtins/mcp.zig`).
pub fn configNamePresent(configs: []const McpServerConfig, name: []const u8) bool {
    for (configs) |config| if (std.mem.eql(u8, config.name, name)) return true;
    return false;
}

fn deinitConfigs(alloc: Allocator, configs: *std.ArrayList(McpServerConfig)) void {
    for (configs.items) |*config| config.deinit(alloc);
    configs.deinit(alloc);
}

pub noinline fn freeOwnedStrings(alloc: Allocator, values: []const []const u8) void {
    if (values.len == 0) return;
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

noinline fn freeOwnedList(alloc: Allocator, values: *std.ArrayList([]u8)) void {
    for (values.items) |value| alloc.free(value);
    values.deinit(alloc);
}

fn freeEnvVars(alloc: Allocator, vars: []const McpEnvVar) void {
    mcp_contract.freeEnvVars(alloc, vars);
}

fn freeHttpHeaders(alloc: Allocator, headers: []const McpHttpHeader) void {
    if (headers.len == 0) return;
    for (headers) |header| {
        alloc.free(header.name);
        alloc.free(header.value);
    }
    alloc.free(headers);
}

fn freeHttpHeaderEnv(alloc: Allocator, headers: []const McpHttpHeaderEnv) void {
    mcp_contract.freeHttpHeaderEnv(alloc, headers);
}

fn freeHttpHeaderList(alloc: Allocator, headers: *std.ArrayList(McpHttpHeader)) void {
    for (headers.items) |header| {
        alloc.free(header.name);
        alloc.free(header.value);
    }
    headers.deinit(alloc);
}

fn freeHttpHeaderEnvList(alloc: Allocator, headers: *std.ArrayList(McpHttpHeaderEnv)) void {
    for (headers.items) |header| {
        alloc.free(header.name);
        alloc.free(header.env);
    }
    headers.deinit(alloc);
}

test "a server that sets required or a non-default restart_limit gets a note naming the key" {
    const alloc = std.testing.allocator;
    var notes: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (notes.items) |*note| note.deinit(alloc);
        notes.deinit(alloc);
    }
    const configs = [_]McpServerConfig{
        .{ .name = "plain", .command = "x" },
        .{ .name = "gated", .transport = .http, .url = "https://g.example/mcp", .required = true },
        .{ .name = "retry", .command = "x", .restart_limit = 3, .source = .workspace },
    };
    try noteIgnoredKeys(alloc, &notes, &configs);
    try std.testing.expectEqual(@as(usize, 2), notes.items.len);
    const first = try renderWorkspaceDiagnostic(alloc, notes.items[0]);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("~/.fx/mcp.json server 'gated' sets \"required\", which fx ignores; remove it.", first);
    const second = try renderWorkspaceDiagnostic(alloc, notes.items[1]);
    defer alloc.free(second);
    try std.testing.expectEqualStrings(".mcp.json server 'retry' sets \"restart_limit\", which fx ignores; remove it.", second);
}

test "profile document accepts mcpServers alias and preserves strict entry parsing" {
    const alloc = std.testing.allocator;
    const text = "{\"mcpServers\":{\"local\":{\"command\":\"node\",\"args\":[\"server.js\"]}}}";
    var result = try parseProfileDocument(alloc, text, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    try std.testing.expectEqualStrings("local", result.configs.items[0].name);
    try std.testing.expectEqualStrings("node", result.configs.items[0].command.?);
    try std.testing.expect(result.diagnostic == null);
    // The edit check flags nothing in a document that has only the real keys.
    try std.testing.expect(try misspelledKey(alloc, text) == null);
}

test "profile document keeps canonical mcp and reports ignored nonempty alias" {
    const alloc = std.testing.allocator;
    const text = "{\"mcp\":{\"canonical\":{\"command\":\"one\"}},\"mcpServers\":{\"ignored\":{\"command\":\"two\"}}}";
    var result = try parseProfileDocument(alloc, text, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    try std.testing.expectEqualStrings("canonical", result.configs.items[0].name);
    try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.ignored_mcp_servers_alias, result.diagnostic.?.cause);
    // Both keys are real ones, so the edit check flags neither.
    try std.testing.expect(try misspelledKey(alloc, text) == null);
}

test "profile servers note each one ignored under mcpServers beside mcp" {
    const alloc = std.testing.allocator;
    var notes: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (notes.items) |*note| note.deinit(alloc);
        notes.deinit(alloc);
    }
    var configs = try parseProfileServers(
        alloc,
        "{\"mcp\":{\"alpha\":{\"command\":\"one\"},\"shared\":{\"command\":\"two\"}},\"mcpServers\":{\"beta\":{\"command\":\"three\"},\"shared\":{\"command\":\"four\"}}}",
        &notes,
    );
    defer deinitConfigs(alloc, &configs);

    try std.testing.expectEqual(@as(usize, 2), configs.items.len);
    try std.testing.expectEqualStrings("alpha", configs.items[0].name);
    try std.testing.expectEqualStrings("two", configs.items[1].command.?);
    // "shared" loads from "mcp", so only "beta" was left out.
    try std.testing.expectEqual(@as(usize, 1), notes.items.len);
    const text = try renderWorkspaceDiagnostic(alloc, notes.items[0]);
    defer alloc.free(text);
    try std.testing.expectEqualStrings(
        "~/.fx/mcp.json server 'beta' was skipped: the file has both \"mcp\" and \"mcpServers\", and fx reads only \"mcp\"; merge them into one.",
        text,
    );
}

test "profile document blocks suspicious sibling keys beside canonical mcp" {
    const alloc = std.testing.allocator;
    const text = "{\"mcp\":{\"canonical\":{\"command\":\"one\"}},\"MCP-Servers\":{\"shadow\":{\"command\":\"two\"}},\"metadata\":{\"owner\":\"team\"}}";
    var result = try parseProfileDocument(alloc, text, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    try std.testing.expectEqualStrings("canonical", result.configs.items[0].name);
    try std.testing.expect(result.diagnostic != null);
    try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.suspicious_server_key, result.diagnostic.?.cause);
    try std.testing.expectEqualStrings("MCP-Servers", result.diagnostic.?.key().?);
    // The edit check finds the same key, so a write is refused.
    try std.testing.expectEqualStrings("MCP-Servers", (try foundKey(alloc, text)).key());
}

test "profile document reports the first exact server-like unsupported key" {
    const alloc = std.testing.allocator;
    const text = "{\"metadata\":{\"entry\":{\"command\":\"ignored\"}},\"MCP-Servers\":{\"one\":{\"command\":\"node\"}},\"servers\":{\"two\":{\"url\":\"https://example.test/mcp\"}}}";
    var result = try parseProfileDocument(alloc, text, null);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), result.configs.items.len);
    try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.suspicious_server_key, result.diagnostic.?.cause);
    try std.testing.expectEqualStrings("MCP-Servers", result.diagnostic.?.key().?);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostic.?.additional_matches);
    // The edit check names the same first key.
    try std.testing.expectEqualStrings("MCP-Servers", (try foundKey(alloc, text)).key());
}

test "profile document bounds suspicious-key scans" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeByte('{');
    for (0..65) |index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("\"metadata{d}\":{{}}", .{index});
    }
    try out.writer.writeByte('}');
    const json = try out.toOwnedSlice();
    defer alloc.free(json);

    var result = try parseProfileDocument(alloc, json, null);
    defer result.deinit(alloc);
    try std.testing.expectEqual(mcp_contract.ProfileConfigWarningCause.suspicious_key_scan_indeterminate, result.diagnostic.?.cause);
    // The load scan gives up on a big file, but the edit check reads every key, so it decides: none here is a misspelling.
    try std.testing.expect(try misspelledKey(alloc, json) == null);
}

test "profile parser preserves validation precedence for multiply invalid entries" {
    const cases = .{
        .{
            .json = "{\"mcp\":{\"bad\":{\"type\":\"http\",\"startup_timeout_ms\":0,\"env\":3}}}",
            .expected = error.McpConfigMissingUrl,
        },
        .{
            .json = "{\"mcp\":{\"bad\":{\"type\":\"http\",\"url\":\"https://example.test/mcp\",\"startup_timeout_ms\":0,\"env\":3}}}",
            .expected = error.McpConfigInvalidStartupTimeout,
        },
        .{
            .json = "{\"mcp\":{\"bad\":{\"startup_timeout_ms\":0,\"restart_limit\":999,\"command\":3,\"env\":3}}}",
            .expected = error.McpConfigInvalidStartupTimeout,
        },
        .{
            .json = "{\"mcp\":{\"bad\":{\"restart_limit\":999,\"command\":3,\"env\":3}}}",
            .expected = error.McpConfigInvalidRestartLimit,
        },
        .{
            .json = "{\"mcp\":{\"bad\":{\"command\":3,\"env\":3}}}",
            .expected = error.McpConfigInvalidCommand,
        },
    };
    inline for (cases) |case| {
        try std.testing.expectError(
            case.expected,
            parseProfileServers(std.testing.allocator, case.json, null),
        );
    }
}

test "workspace parsing stamps optional credential-isolated configs" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcpServers":{"local":{"command":"node","args":["server.js"],"required":true},"remote":{"type":"http","url":"https://example.test/mcp"}}}
    ;
    var result = try parseWorkspaceJson(alloc, json, .workspace, .{});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), result.configs.items.len);
    for (result.configs.items) |config| {
        try std.testing.expectEqual(mcp_contract.ConfigSource.workspace, config.source);
        try std.testing.expectEqual(mcp_contract.ConfigScope.workspace, config.scope);
        try std.testing.expect(!config.required);
        try std.testing.expect(!config.allow_stored_credentials);
        try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.pending, config.workspace_admission.?);
    }
}

test "workspace template expansion is explicit bounded and deterministic" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("SET", "value");
    try environment.put("EMPTY", "");

    const cases = [_]struct {
        input: []const u8,
        expected: []const u8,
    }{
        .{ .input = "plain", .expected = "plain" },
        .{ .input = "before-${SET}-after", .expected = "before-value-after" },
        .{ .input = "${MISSING:-fallback}", .expected = "fallback" },
        .{ .input = "${EMPTY:-fallback}", .expected = "" },
        .{ .input = "${SET}/${SET}", .expected = "value/value" },
        .{ .input = "$${SET}", .expected = "${SET}" },
        .{ .input = "header:$${MISSING}", .expected = "header:${MISSING}" },
        .{ .input = "$${MISSING}-${SET}", .expected = "${MISSING}-value" },
        .{ .input = "pa$$word", .expected = "pa$$word" },
        .{ .input = "$${", .expected = "${" },
    };
    for (cases) |case| {
        var budget = WorkspaceExpansionBudget.init();
        var expansion = try expandWorkspaceTemplate(alloc, case.input, &environment, &budget);
        defer expansion.deinit(alloc);
        switch (expansion) {
            .expanded => |value| try std.testing.expectEqualStrings(case.expected, value),
            .missing, .invalid, .limit_exceeded => return error.TestUnexpectedResult,
        }
    }

    var missing_budget = WorkspaceExpansionBudget.init();
    var missing = try expandWorkspaceTemplate(alloc, "Bearer ${REQUIRED}", &environment, &missing_budget);
    defer missing.deinit(alloc);
    switch (missing) {
        .missing => |name| try std.testing.expectEqualStrings("REQUIRED", name),
        .expanded, .invalid, .limit_exceeded => return error.TestUnexpectedResult,
    }

    var malformed_budget = WorkspaceExpansionBudget.init();
    var malformed = try expandWorkspaceTemplate(alloc, "${NOT-CLOSED", &environment, &malformed_budget);
    defer malformed.deinit(alloc);
    try std.testing.expect(malformed == .invalid);

    var long_name: [129]u8 = undefined;
    long_name[0] = 'A';
    @memset(long_name[1..], 'B');
    try environment.put(&long_name, "long-name-value");
    const long_template = try alloc.print("${{{s}}}", .{long_name});
    defer alloc.free(long_template);
    var long_budget = WorkspaceExpansionBudget.init();
    var long_expansion = try expandWorkspaceTemplate(
        alloc,
        long_template,
        &environment,
        &long_budget,
    );
    defer long_expansion.deinit(alloc);
    switch (long_expansion) {
        .expanded => |value| try std.testing.expectEqualStrings("long-name-value", value),
        .missing, .invalid, .limit_exceeded => return error.TestUnexpectedResult,
    }
}

test "workspace environment diagnostics isolate entries and profile values stay literal" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("COMMAND", "node");
    var approved_names = [_][]u8{ @constCast("good"), @constCast("bad") };

    var workspace = try parseWorkspaceJsonWithEnvironment(
        alloc,
        "{\"mcpServers\":{\"good\":{\"command\":\"${COMMAND}\"},\"bad\":{\"command\":\"${REQUIRED}\"}}}",
        .workspace,
        .{ .approved = &approved_names },
        &environment,
    );
    defer workspace.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), workspace.configs.items.len);
    try std.testing.expectEqualStrings("node", workspace.configs.items[0].command.?);
    try std.testing.expectEqual(@as(usize, 1), workspace.diagnostics.items.len);
    const diagnostic = workspace.diagnostics.items[0];
    try std.testing.expectEqual(WorkspaceDiagnosticCause.missing_environment_variable, diagnostic.cause);
    try std.testing.expectEqual(WorkspaceEnvironmentField.command, diagnostic.environment_field.?);
    try std.testing.expectEqualStrings("REQUIRED", diagnostic.environment_variable.?);

    var profile = try parseProfileDocument(
        alloc,
        "{\"mcp\":{\"literal\":{\"command\":\"${COMMAND}\"}}}",
        null,
    );
    defer profile.deinit(alloc);
    try std.testing.expectEqualStrings("${COMMAND}", profile.configs.items[0].command.?);
}

test "workspace environment expansion requires approved admission" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("COMMAND", "node");
    try environment.put("VALUE", "expanded");

    var workspace = try parseWorkspaceJsonWithEnvironment(
        alloc,
        "{\"mcpServers\":{\"local\":{\"command\":\"${COMMAND}\",\"args\":[\"${VALUE}\"],\"env\":{\"TOKEN\":\"${VALUE}\"}},\"remote\":{\"type\":\"http\",\"url\":\"https://example.test/mcp\",\"headers\":{\"Authorization\":\"Bearer ${VALUE}\"}}}}",
        .workspace,
        .{},
        &environment,
    );
    defer workspace.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), workspace.configs.items.len);
    try std.testing.expectEqualStrings("${COMMAND}", workspace.configs.items[0].command.?);
    try std.testing.expectEqualStrings("${VALUE}", workspace.configs.items[0].args[0]);
    try std.testing.expectEqualStrings("${VALUE}", workspace.configs.items[0].env[0].value);
    try std.testing.expectEqualStrings("Bearer ${VALUE}", workspace.configs.items[1].headers[0].value);
    try std.testing.expectEqual(@as(usize, 0), workspace.diagnostics.items.len);
}

test "workspace environment expansion enforces one aggregate file budget" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    const large = try alloc.alloc(u8, 600 * 1024);
    defer alloc.free(large);
    @memset(large, 'x');
    try environment.put("LARGE", large);
    var approved_names = [_][]u8{ @constCast("first"), @constCast("second") };

    var workspace = try parseWorkspaceJsonWithEnvironment(
        alloc,
        "{\"mcpServers\":{\"first\":{\"command\":\"${LARGE}\"},\"second\":{\"command\":\"${LARGE}\"}}}",
        .workspace,
        .{ .approved = &approved_names },
        &environment,
    );
    defer workspace.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), workspace.configs.items.len);
    try std.testing.expectEqualStrings("first", workspace.configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), workspace.diagnostics.items.len);
    try std.testing.expectEqual(
        WorkspaceDiagnosticCause.environment_expansion_limit_exceeded,
        workspace.diagnostics.items[0].cause,
    );
    try std.testing.expectEqualStrings("second", workspace.diagnostics.items[0].server_name.?);
}

test "workspace environment expansion never refunds rejected entry work" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    const large = try alloc.alloc(u8, 600 * 1024);
    defer alloc.free(large);
    @memset(large, 'x');
    try environment.put("LARGE", large);
    var approved_names = [_][]u8{ @constCast("rejected_late"), @constCast("later") };

    var workspace = try parseWorkspaceJsonWithEnvironment(
        alloc,
        "{\"mcpServers\":{\"rejected_late\":{\"command\":\"${LARGE}\",\"args\":[\"${MISSING}\"]},\"later\":{\"command\":\"${LARGE}\"}}}",
        .workspace,
        .{ .approved = &approved_names },
        &environment,
    );
    defer workspace.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 0), workspace.configs.items.len);
    try std.testing.expectEqual(@as(usize, 2), workspace.diagnostics.items.len);
    try std.testing.expectEqual(
        WorkspaceDiagnosticCause.missing_environment_variable,
        workspace.diagnostics.items[0].cause,
    );
    try std.testing.expectEqual(
        WorkspaceDiagnosticCause.environment_expansion_limit_exceeded,
        workspace.diagnostics.items[1].cause,
    );
}

test "workspace environment expansion rejects exhausted budget before allocation" {
    const alloc = testing_allocator.no_resize;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("TOKEN", "secret");

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var value: []const u8 = "${TOKEN}";
    var budget = WorkspaceExpansionBudget{ .remaining = 0 };
    const failure = expandOwnedConstWorkspaceValue(
        failing.allocator(),
        &value,
        &environment,
        .command,
        &budget,
    ) catch |err| {
        try std.testing.expect(err != error.OutOfMemory);
        return;
    };
    try std.testing.expect(failure != null);
    try std.testing.expect(failure.? == .limit_exceeded);
}

test "workspace Authorization header expansion does not broaden profile headers" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("TOKEN", "secret");
    var approved_names = [_][]u8{@constCast("remote")};

    var workspace = try parseWorkspaceJsonWithEnvironment(
        alloc,
        "{\"mcpServers\":{\"remote\":{\"type\":\"http\",\"url\":\"https://example.test/mcp\",\"headers\":{\"Authorization\":\"Bearer ${TOKEN}\"}}}}",
        .workspace,
        .{ .approved = &approved_names },
        &environment,
    );
    defer workspace.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), workspace.configs.items.len);
    try std.testing.expectEqualStrings("Bearer secret", workspace.configs.items[0].headers[0].value);

    try std.testing.expectError(
        error.McpConfigAuthorizationHeader,
        parseProfileServers(
            alloc,
            "{\"mcp\":{\"remote\":{\"type\":\"http\",\"url\":\"https://example.test/mcp\",\"headers\":{\"Authorization\":\"Bearer ${TOKEN}\"}}}}",
            null,
        ),
    );
}

test "workspace parsing isolates invalid entries" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcpServers":{"good":{"command":["node","server.js"]},"bad":{"command":3}}}
    ;
    var result = try parseWorkspaceJson(alloc, json, .workspace, .{});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    try std.testing.expectEqualStrings("good", result.configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.items.len);
    try std.testing.expectEqualStrings("bad", result.diagnostics.items[0].server_name.?);
}

test "streamable-http reads as http in both files" {
    const alloc = std.testing.allocator;
    var profile = try parseProfileServers(alloc, "{\"mcpServers\":{\"web\":{\"type\":\"streamable-http\",\"url\":\"https://w.example/mcp\"}}}", null);
    defer deinitConfigs(alloc, &profile);
    try std.testing.expectEqual(McpTransport.http, profile.items[0].transport);
    var project = try parseWorkspaceJson(alloc, "{\"mcpServers\":{\"web\":{\"type\":\"streamable-http\",\"url\":\"https://w.example/mcp\"}}}", .workspace, .{});
    defer project.deinit(alloc);
    try std.testing.expectEqual(McpTransport.http, project.configs.items[0].transport);
    try std.testing.expectEqual(@as(usize, 0), project.diagnostics.items.len);
}

test "choice transitions are normalized and reject precedence is stable" {
    const alloc = std.testing.allocator;
    var current = ProjectMcpChoices{
        .enable_all = true,
        .approved = try cloneStrings(alloc, &.{ "alpha", "beta" }),
        .rejected = try cloneStrings(alloc, &.{"gamma"}),
    };
    defer current.deinit(alloc);
    var rejected = try applyAction(alloc, current, .{ .reject = "alpha" });
    defer rejected.choices.deinit(alloc);
    try std.testing.expectEqual(Admission.rejected, resolveAdmission("alpha", 1, rejected.choices));
    try std.testing.expectEqual(Admission.legacy, resolveAdmission("beta", 1, rejected.choices));

    var approved = try applyAction(alloc, rejected.choices, .{ .approve = "alpha\t0000000000000001" });
    defer approved.choices.deinit(alloc);
    try std.testing.expectEqual(Admission.approved, resolveAdmission("alpha", 1, approved.choices));
}

test "native merge keeps the primary whole entry" {
    const alloc = std.testing.allocator;
    var primary: std.ArrayList(McpServerConfig) = .empty;
    defer deinitConfigs(alloc, &primary);
    try primary.append(alloc, .{ .name = try alloc.dupe(u8, "same"), .command = try alloc.dupe(u8, "profile") });
    var workspace: std.ArrayList(McpServerConfig) = .empty;
    defer deinitConfigs(alloc, &workspace);
    try workspace.append(alloc, .{
        .name = try alloc.dupe(u8, "same"),
        .source = .workspace,
        .scope = .workspace,
        .command = try alloc.dupe(u8, "workspace"),
        .workspace_admission = .approved,
    });
    try workspace.append(alloc, .{
        .name = try alloc.dupe(u8, "only"),
        .source = .workspace,
        .scope = .workspace,
        .command = try alloc.dupe(u8, "workspace"),
        .workspace_admission = .approved,
    });
    var merged = try mergeNative(alloc, &primary, &workspace);
    defer deinitConfigs(alloc, &merged);
    try std.testing.expectEqual(@as(usize, 2), merged.items.len);
    try std.testing.expectEqualStrings("profile", merged.items[0].command.?);
    try std.testing.expectEqualStrings("only", merged.items[1].name);
}

test "ACP primary duplicates remain ordered while workspace collisions are excluded" {
    const alloc = std.testing.allocator;
    var output: std.ArrayList(McpServerConfig) = .empty;
    defer deinitConfigs(alloc, &output);
    try output.append(alloc, .{
        .name = try alloc.dupe(u8, "same"),
        .source = .acp,
        .scope = .acp_session,
        .command = try alloc.dupe(u8, "one"),
    });
    try output.append(alloc, .{
        .name = try alloc.dupe(u8, "same"),
        .source = .acp,
        .scope = .acp_session,
        .command = try alloc.dupe(u8, "two"),
    });
    var workspace: std.ArrayList(McpServerConfig) = .empty;
    defer deinitConfigs(alloc, &workspace);
    try workspace.append(alloc, .{
        .name = try alloc.dupe(u8, "same"),
        .source = .workspace,
        .scope = .workspace,
        .command = try alloc.dupe(u8, "workspace"),
        .workspace_admission = .pending,
    });
    try workspace.append(alloc, .{
        .name = try alloc.dupe(u8, "only"),
        .source = .workspace,
        .scope = .workspace,
        .command = try alloc.dupe(u8, "workspace"),
        .workspace_admission = .pending,
    });
    try appendWorkspaceAfterAcpPrimary(alloc, &output, &workspace);
    try std.testing.expectEqual(@as(usize, 3), output.items.len);
    try std.testing.expectEqualStrings("one", output.items[0].command.?);
    try std.testing.expectEqualStrings("two", output.items[1].command.?);
    try std.testing.expectEqualStrings("only", output.items[2].name);
}

test "workspace parsing releases every partial allocation failure" {
    const json =
        \\{"mcpServers":{"bad":{"command":3},"remote":{"type":"http","url":"https://example.test/mcp","env":{"TOKEN":"value"},"header_env":{"X-Test":"TEST_ENV"}},"local":{"command":"node","args":["server.js"],"env":{"A":"B"}}}}
    ;
    var fail_index: usize = 0;
    while (fail_index < 256) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        var result = parseWorkspaceJson(failing.allocator(), json, .workspace, .{}) catch |err| switch (err) {
            error.OutOfMemory => continue,
        };
        result.deinit(failing.allocator());
        break;
    }
    try std.testing.expect(fail_index < 256);
}

test "choice parsing and mutation release every partial allocation failure" {
    const alloc = testing_allocator.no_resize;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"enabledMcpjsonServers\":[\"alpha\",\"overlap\"],\"disabledMcpjsonServers\":[\"overlap\",\"beta\"],\"enableAllProjectMcpServers\":true}",
        .{},
    );
    defer parsed.deinit();
    var fail_index: usize = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            alloc,
            .{ .fail_index = fail_index },
        );
        var diagnostics: std.ArrayList(WorkspaceDiagnostic) = .empty;
        defer {
            for (diagnostics.items) |*diagnostic| diagnostic.deinit(failing.allocator());
            diagnostics.deinit(failing.allocator());
        }
        var choices = parseChoices(
            failing.allocator(),
            parsed.value,
            &diagnostics,
        ) catch |err| switch (err) {
            error.OutOfMemory => continue,
            else => return err,
        };
        choices.deinit(failing.allocator());
        break;
    }
    try std.testing.expect(fail_index < 128);

    var current = ProjectMcpChoices{
        .enable_all = true,
        .approved = try cloneStrings(alloc, &.{ "alpha", "beta" }),
        .rejected = try cloneStrings(alloc, &.{ "gamma", "delta" }),
    };
    defer current.deinit(alloc);
    fail_index = 0;
    while (fail_index < 128) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            alloc,
            .{ .fail_index = fail_index },
        );
        var transition = applyAction(
            failing.allocator(),
            current,
            .{ .reject = "alpha" },
        ) catch |err| switch (err) {
            error.OutOfMemory => continue,
        };
        transition.choices.deinit(failing.allocator());
        break;
    }
    try std.testing.expect(fail_index < 128);
}

test "a profile entry fx can't read is skipped with a note naming it, and the rest load" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcpServers":{"webonly":{"url":"http://127.0.0.1:9/mcp"},"ok":{"command":"true"},"bad":{"type":"http","url":"https://x.example/mcp","enabled":"yes"}}}
    ;
    var skipped: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (skipped.items) |*note| note.deinit(alloc);
        skipped.deinit(alloc);
    }
    var configs = try parseProfileServers(alloc, json, &skipped);
    defer deinitConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("ok", configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 2), skipped.items.len);
    const expected = [_][]const u8{
        "~/.fx/mcp.json server 'webonly' was skipped: it has a \"url\" but no \"type\"; add \"type\": \"http\".",
        "~/.fx/mcp.json server 'bad' was skipped: its \"enabled\" isn't valid.",
    };
    for (skipped.items, expected) |note, words| {
        const said = try renderWorkspaceDiagnostic(alloc, note);
        defer alloc.free(said);
        try std.testing.expectEqualStrings(words, said);
    }
    // Without a list the file still fails, as rewriting it needs.
    try std.testing.expectError(error.McpConfigUrlWithoutType, parseProfileServers(alloc, json, null));
}

test "a project entry fx can't read says why in words" {
    const alloc = std.testing.allocator;
    const json =
        \\{"mcpServers":{"odd":{"type":"pigeon","url":"https://x.example/mcp"},"plain":7}}
    ;
    var result = try parseWorkspaceJson(alloc, json, .workspace, .{});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.configs.items.len);
    const expected = [_][]const u8{
        ".mcp.json server 'odd' was skipped: its \"type\" isn't valid.",
        ".mcp.json server 'plain' was skipped: it isn't a JSON object.",
    };
    try std.testing.expectEqual(expected.len, result.diagnostics.items.len);
    for (result.diagnostics.items, expected) |note, words| {
        const said = try renderWorkspaceDiagnostic(alloc, note);
        defer alloc.free(said);
        try std.testing.expectEqualStrings(words, said);
    }
}

test "a server reads \"shared\": false, and a value that isn't a bool says so" {
    const alloc = std.testing.allocator;
    var result = try parseWorkspaceJson(alloc,
        \\{"mcpServers":{"own":{"command":"node","shared":false},"odd":{"command":"node","shared":"no"}}}
    , .workspace, .{});
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), result.configs.items.len);
    try std.testing.expect(!result.configs.items[0].shared);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.items.len);
    const said = try renderWorkspaceDiagnostic(alloc, result.diagnostics.items[0]);
    defer alloc.free(said);
    try std.testing.expectEqualStrings(".mcp.json server 'odd' was skipped: its \"shared\" isn't valid.", said);
    // A profile server with the same value fails outright, as its other fields do.
    try std.testing.expectError(
        error.McpConfigInvalidShared,
        parseProfileServers(alloc, "{\"mcp\":{\"odd\":{\"command\":[\"node\"],\"shared\":\"no\"}}}", null),
    );
}

test "a profile server defaults to shared" {
    const alloc = std.testing.allocator;
    var result = try parseProfileDocument(alloc, "{\"mcp\":{\"default\":{\"command\":[\"node\"]},\"own\":{\"command\":[\"node\"],\"shared\":false}}}", null);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), result.configs.items.len);
    try std.testing.expect(result.configs.items[0].shared);
    try std.testing.expect(!result.configs.items[1].shared);
}

test "a note about a whole MCP config file names the file and why, not a server" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { diagnostic: WorkspaceDiagnostic, want: []const u8 }{
        .{ .diagnostic = .{ .cause = .invalid_json }, .want = ".mcp.json was skipped: it isn't valid JSON, so fx loads none of its servers." },
        .{ .diagnostic = .{ .cause = .root_must_be_object }, .want = ".mcp.json was skipped: it isn't a JSON object, so fx loads none of its servers." },
        .{ .diagnostic = .{ .cause = .servers_must_be_object }, .want = ".mcp.json was skipped: its \"mcpServers\" isn't a JSON object, so fx loads none of its servers." },
        .{ .diagnostic = .{ .cause = .invalid_entry, .file_problem = .not_regular_file }, .want = ".mcp.json was skipped: it is a directory, device, FIFO, socket, or link, not a plain file, so fx loads none of its servers." },
        .{ .diagnostic = .{ .cause = .invalid_entry, .file_problem = .too_large }, .want = ".mcp.json was skipped: it is larger than 1 MiB, so fx loads none of its servers." },
        .{ .diagnostic = .{ .cause = .invalid_entry, .file_problem = .unreadable }, .want = ".mcp.json was skipped: fx can't read it, so fx loads none of its servers." },
    };
    for (cases) |case| {
        const rendered = try renderWorkspaceDiagnostic(alloc, case.diagnostic);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(case.want, rendered);
    }
}

test "revoke_all clears all approved servers and keeps rejected ones" {
    const alloc = std.testing.allocator;
    var approved = [_][]u8{@constCast("docs")};
    var rejected = [_][]u8{@constCast("other")};
    const current: ProjectMcpChoices = .{ .enable_all = true, .approved = &approved, .rejected = &rejected };
    var transition = try applyAction(alloc, current, .revoke_all);
    defer transition.choices.deinit(alloc);
    try std.testing.expect(!transition.choices.enable_all);
    try std.testing.expectEqual(@as(usize, 0), transition.choices.approved.len);
    try std.testing.expectEqual(@as(usize, 1), transition.choices.rejected.len);
    try std.testing.expectEqualStrings("other", transition.choices.rejected[0]);

    var unchanged = try applyAction(alloc, .{}, .revoke_all);
    defer unchanged.choices.deinit(alloc);
}

test "empty and leading-dash MCP server names are skipped with warnings while valid servers load" {
    const alloc = std.testing.allocator;
    const workspace_json =
        \\{"mcpServers":{
        \\  "":{"command":"true"},
        \\  "-":{"command":"true"},
        \\  "--all":{"command":"true"},
        \\  "-h":{"type":"http","url":"https://x.example/mcp"},
        \\  "caf\u00e9 two":{"command":"true"},
        \\  "my-server":{"command":"true"}
        \\}}
    ;
    var ws = try parseWorkspaceJson(alloc, workspace_json, .workspace, .{});
    defer ws.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), ws.configs.items.len);
    try std.testing.expectEqualStrings("caf\u{e9} two", ws.configs.items[0].name);
    try std.testing.expectEqualStrings("my-server", ws.configs.items[1].name);
    try std.testing.expectEqual(@as(usize, 4), ws.diagnostics.items.len);
    const expected_ws = [_][]const u8{
        ".mcp.json server '' was skipped: its name is empty.",
        ".mcp.json server '-' was skipped: its name starts with \"-\".",
        ".mcp.json server '--all' was skipped: its name starts with \"-\".",
        ".mcp.json server '-h' was skipped: its name starts with \"-\".",
    };
    for (ws.diagnostics.items, expected_ws) |diag, want| {
        const rendered = try renderWorkspaceDiagnostic(alloc, diag);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(want, rendered);
    }

    const profile_json =
        \\{"mcp":{
        \\  "":{"command":["true"]},
        \\  "-":{"command":["true"]},
        \\  "--all":{"command":["true"]},
        \\  "-h":{"type":"http","url":"https://x.example/mcp"},
        \\  "my-server":{"command":["true"]}
        \\}}
    ;
    var notes: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (notes.items) |*note| note.deinit(alloc);
        notes.deinit(alloc);
    }
    var configs = try parseProfileServers(alloc, profile_json, &notes);
    defer deinitConfigs(alloc, &configs);
    try std.testing.expectEqual(@as(usize, 1), configs.items.len);
    try std.testing.expectEqualStrings("my-server", configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 4), notes.items.len);
    const expected_profile = [_][]const u8{
        "~/.fx/mcp.json server '' was skipped: its name is empty.",
        "~/.fx/mcp.json server '-' was skipped: its name starts with \"-\".",
        "~/.fx/mcp.json server '--all' was skipped: its name starts with \"-\".",
        "~/.fx/mcp.json server '-h' was skipped: its name starts with \"-\".",
    };
    for (notes.items, expected_profile) |note, want| {
        const rendered = try renderWorkspaceDiagnostic(alloc, note);
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings(want, rendered);
    }

    try std.testing.expect(!serverNameReadsAsOption(""));
    try std.testing.expect(!serverNameReadsAsOption("my-server"));
    try std.testing.expect(serverNameReadsAsOption("-"));
    try std.testing.expect(serverNameReadsAsOption("--all"));
    try std.testing.expectError(error.McpConfigEmptyName, parseProfileServers(alloc, "{\"mcp\":{\"\":7}}", null));
    try std.testing.expectError(error.McpConfigLeadingDashName, parseProfileServers(alloc, "{\"mcp\":{\"--all\":7}}", null));
    try std.testing.expectEqual(EntryProblem.name_empty, (try entryProblemIn(alloc, true, profile_json, "")).?);
    try std.testing.expectEqual(EntryProblem.name_leading_dash, (try entryProblemIn(alloc, true, profile_json, "-")).?);
    try std.testing.expectEqual(EntryProblem.name_leading_dash, (try entryProblemIn(alloc, false, workspace_json, "--all")).?);
    try std.testing.expect(try entryProblemIn(alloc, true, profile_json, "my-server") == null);
}

test "inline hash parsing, admission, meta names, and transitions" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { in: []const u8, name: []const u8, hash: u64 }{
        .{ .in = "docs", .name = "docs", .hash = 0 },
        .{ .in = "docs@0123456789abcdef", .name = "docs@0123456789abcdef", .hash = 0 },
        .{ .in = "docs\tprod", .name = "docs\tprod", .hash = 0 },
        .{ .in = "docs\t123", .name = "docs\t123", .hash = 0 },
        .{ .in = "\t0123456789abcdef", .name = "\t0123456789abcdef", .hash = 0 },
        .{ .in = "docs\t0123456789ABCDEF", .name = "docs\t0123456789ABCDEF", .hash = 0 },
        .{ .in = "@scope/docs", .name = "@scope/docs", .hash = 0 },
        .{ .in = "@scope/docs\t000000000000000f", .name = "@scope/docs", .hash = 0xf },
        .{ .in = "docs\t0000000000000000", .name = "docs", .hash = 2 },
    };
    for (cases) |c| {
        const s = splitEntry(c.in);
        try std.testing.expectEqualStrings(c.name, s.name);
        try std.testing.expectEqual(c.hash, s.hash);
    }
    const fmt = try formatEntry(alloc, "@scope/docs", 0xf);
    defer alloc.free(fmt);
    try std.testing.expectEqualStrings("@scope/docs\t000000000000000f", fmt);
    const msg = try formatChangedServer(alloc, "d\x1b[2J");
    defer alloc.free(msg);
    try std.testing.expectEqualStrings("The MCP server \"d\\x1b[2J\" has changed since you approved it.", msg);

    var a = try parseWorkspaceJson(alloc, "{\"mcpServers\":{\"d\":{\"args\":[\"1\"],\"command\":\"x\"}}}", .workspace, .{});
    defer a.deinit(alloc);
    var b = try parseWorkspaceJson(alloc, "{\n \"mcpServers\": { \"d\": { \"command\": \"x\", \"args\": [\"1\"] } }\n}", .workspace, .{});
    defer b.deinit(alloc);
    var c = try parseWorkspaceJson(alloc, "{\"mcpServers\":{\"d\":{\"command\":\"y\"}}}", .workspace, .{});
    defer c.deinit(alloc);
    const fp = a.configs.items[0].fingerprint;
    try std.testing.expectEqual(fp, b.configs.items[0].fingerprint);
    try std.testing.expect(fp != c.configs.items[0].fingerprint);
    try std.testing.expect(fp & 1 == 1);

    const pinned = try formatEntry(alloc, "d", fp);
    defer alloc.free(pinned);
    var ok_list = [_][]u8{pinned};
    var conflict = [_][]u8{ pinned, @constCast("d\t0000000000000003") };
    var bare = [_][]u8{@constCast("d")};
    var rej = [_][]u8{@constCast("d")};
    try std.testing.expectEqual(Admission.approved, resolveAdmission("d", fp, .{ .approved = &ok_list }));
    try std.testing.expectEqual(Admission.changed, resolveAdmission("d", fp, .{ .approved = &conflict, .enable_all = true }));
    try std.testing.expectEqual(Admission.legacy, resolveAdmission("d", fp, .{ .approved = &bare }));
    try std.testing.expectEqual(Admission.legacy, resolveAdmission("d", fp, .{ .enable_all = true }));
    try std.testing.expectEqual(Admission.rejected, resolveAdmission("d", fp, .{ .approved = &ok_list, .rejected = &rej, .enable_all = true }));
    try std.testing.expectEqual(Admission.pending, resolveAdmission("d", fp, .{}));

    var env_arr = [_]McpEnvVar{.{ .key = @constCast("API_KEY"), .value = @constCast("tok_test_VAL_SECRET") }};
    var hdr_arr = [_]McpHttpHeader{.{ .name = @constCast("X-Tenant"), .value = @constCast("hdr_test_VAL_SECRET") }};
    var henv_arr = [_]McpHttpHeaderEnv{.{ .name = @constCast("X-Auth"), .env = @constCast("HDR_ENV") }};
    const cfg: McpServerConfig = .{
        .name = "d",
        .env = &env_arr,
        .headers = &hdr_arr,
        .header_env = &henv_arr,
        .bearer_token_env = @constCast("BEARER_ENV"),
        .auth = .{ .client_secret_env = @constCast("OAUTH_SECRET_ENV") },
    };
    const meta = (try formatMetaNames(alloc, &cfg)).?;
    defer alloc.free(meta);
    try std.testing.expectEqualStrings("env: API_KEY, HDR_ENV, BEARER_ENV, OAUTH_SECRET_ENV · headers: X-Tenant, X-Auth", meta);
    try std.testing.expect(std.mem.find(u8, meta, "VAL_SECRET") == null);
    try std.testing.expect((try formatMetaNames(alloc, &.{ .name = "empty" })) == null);

    var pin_rej = try applyAction(alloc, .{ .approved = &bare, .rejected = &rej, .enable_all = true }, .{ .pin = &.{pinned} });
    defer pin_rej.choices.deinit(alloc);
    try std.testing.expect(!pin_rej.choices.enable_all);
    try std.testing.expectEqualStrings("d", pin_rej.choices.approved[0]);
    var pin_ok = try applyAction(alloc, .{ .approved = &bare, .enable_all = true }, .{ .pin = &.{pinned} });
    defer pin_ok.choices.deinit(alloc);
    try std.testing.expect(!pin_ok.choices.enable_all);
    try std.testing.expectEqualStrings(pinned, pin_ok.choices.approved[0]);
    var all_res = try applyAction(alloc, .{ .rejected = &rej }, .{ .approve_all = &.{ pinned, "other\t0000000000000005" } });
    defer all_res.choices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), all_res.choices.approved.len);
    try std.testing.expectEqualStrings("other\t0000000000000005", all_res.choices.approved[0]);
}

test "parseWorkspaceJson enforces json_depth.max_depth per server entry" {
    const alloc = std.testing.allocator;
    // Entry object itself is level 1, so 63 inner `[` reach depth 64 (allowed) and 64 reach 65 (rejected).
    const prefix = "{\"mcpServers\":{\"bad\":{\"command\":\"true\",\"x\":";
    const mid = "},\"good\":{\"command\":\"true\"}},\"notes\":";
    const deep_notes = text_utils.repeat("[", 300) ++ text_utils.repeat("]", 300);
    const at_limit = prefix ++ text_utils.repeat("[", json_depth.max_depth - 1) ++ "0" ++ text_utils.repeat("]", json_depth.max_depth - 1) ++ mid ++ deep_notes ++ "}";
    var ok = try parseWorkspaceJson(alloc, at_limit, .workspace, .{});
    defer ok.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), ok.configs.items.len);
    try std.testing.expectEqual(@as(usize, 0), ok.diagnostics.items.len);
    try std.testing.expect(ok.configs.items[0].fingerprint != 0);

    const past_limit = prefix ++ text_utils.repeat("[", json_depth.max_depth) ++ "0" ++ text_utils.repeat("]", json_depth.max_depth) ++ mid ++ deep_notes ++ "}";
    var deep_one = try parseWorkspaceJson(alloc, past_limit, .workspace, .{});
    defer deep_one.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), deep_one.configs.items.len);
    try std.testing.expectEqualStrings("good", deep_one.configs.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), deep_one.diagnostics.items.len);
    try std.testing.expectEqual(EntryProblem.too_deep, deep_one.diagnostics.items[0].problem.?);
    const rendered = try renderWorkspaceDiagnostic(alloc, deep_one.diagnostics.items[0]);
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings(".mcp.json server 'bad' was skipped: it is nested more than 64 levels deep.", rendered);

    for ([_]struct { open: []const u8, close: []const u8 }{
        .{ .open = "[", .close = "]" },
        .{ .open = "{\"a\":", .close = "}" },
    }) |shape| {
        var huge: std.ArrayList(u8) = .empty;
        defer huge.deinit(alloc);
        try huge.appendSlice(alloc, prefix);
        for (0..100_000) |_| try huge.appendSlice(alloc, shape.open);
        try huge.append(alloc, '0');
        for (0..100_000) |_| try huge.appendSlice(alloc, shape.close);
        try huge.appendSlice(alloc, "},\"good\":{\"command\":\"true\"}}}");
        var deep_huge = try parseWorkspaceJson(alloc, huge.items, .workspace, .{});
        defer deep_huge.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), deep_huge.configs.items.len);
        try std.testing.expectEqualStrings("good", deep_huge.configs.items[0].name);
        try std.testing.expectEqual(EntryProblem.too_deep, deep_huge.diagnostics.items[0].problem.?);
    }
}

test "inline hash fixed-seed property fuzz" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x2026_1228);
    const rand = prng.random();
    const alphabet = "abcdef0123456789@\t/_-ABCDEFg!";
    for (0..320) |i| {
        var buf: [40]u8 = undefined;
        const n = rand.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        const s = splitEntry(buf[0..n]);
        try std.testing.expect(s.name.len <= n);
        if (s.hash != 0) try std.testing.expectEqual(n - 17, s.name.len);

        const h: u64 = rand.int(u64) | 1;
        const nlen = rand.intRangeAtMost(usize, 1, 16);
        const enc = try formatEntry(alloc, buf[0..nlen], h);
        defer alloc.free(enc);
        const dec = splitEntry(enc);
        try std.testing.expectEqualStrings(buf[0..nlen], dec.name);
        try std.testing.expectEqual(h, dec.hash);

        const j1 = try alloc.print("{{\"mcpServers\":{{\"s\":{{\"command\":\"c{d}\",\"env\":{{\"A\":\"{d}\",\"B\":\"{d}\"}}}}}}}}", .{ i, i, i + 1 });
        defer alloc.free(j1);
        const j2 = try alloc.print(" {{ \"mcpServers\": {{ \"s\": {{ \"env\": {{ \"B\": \"{d}\", \"A\": \"{d}\" }}, \"command\": \"c{d}\" }} }} }} ", .{ i + 1, i, i });
        defer alloc.free(j2);
        var r1 = try parseWorkspaceJson(alloc, j1, .workspace, .{});
        defer r1.deinit(alloc);
        var r2 = try parseWorkspaceJson(alloc, j2, .workspace, .{});
        defer r2.deinit(alloc);
        try std.testing.expectEqual(r1.configs.items[0].fingerprint, r2.configs.items[0].fingerprint);

        var sentinel_buf: [24]u8 = undefined;
        const val = try std.mem.print(&sentinel_buf, "tok_fuzz_{x}", .{rand.int(u32)});
        var ev = [_]McpEnvVar{.{ .key = @constCast("K"), .value = val }};
        const m = (try formatMetaNames(alloc, &.{ .name = "s", .env = &ev })).?;
        defer alloc.free(m);
        try std.testing.expect(std.mem.find(u8, m, val) == null);

        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(alloc);
        const mode = i % 3;
        if (mode == 0) {
            const depth = rand.intRangeAtMost(usize, 0, 100);
            try raw.appendSlice(alloc, "{\"mcpServers\":{\"s\":{\"command\":\"true\",\"x\":");
            try raw.appendNTimes(alloc, '[', depth);
            try raw.append(alloc, '0');
            try raw.appendNTimes(alloc, ']', depth);
            try raw.appendSlice(alloc, "},\"ok\":{\"command\":\"true\"}}}");
            var rf = try parseWorkspaceJson(alloc, raw.items, .workspace, .{});
            defer rf.deinit(alloc);
            if (depth + 1 > json_depth.max_depth) {
                try std.testing.expectEqual(@as(usize, 1), rf.configs.items.len);
                try std.testing.expectEqualStrings("ok", rf.configs.items[0].name);
                try std.testing.expectEqual(EntryProblem.too_deep, rf.diagnostics.items[0].problem.?);
            } else {
                try std.testing.expectEqual(@as(usize, 2), rf.configs.items.len);
                try std.testing.expectEqual(@as(usize, 0), rf.diagnostics.items.len);
            }
        } else if (mode == 1) {
            const depth = rand.intRangeAtMost(usize, 0, 100);
            try raw.appendSlice(alloc, "{\"mcpServers\":{\"ok\":{\"command\":\"true\"}},\"notes\":");
            try raw.appendNTimes(alloc, '[', depth);
            try raw.appendNTimes(alloc, ']', depth);
            try raw.append(alloc, '}');
            var rf = try parseWorkspaceJson(alloc, raw.items, .workspace, .{});
            defer rf.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 1), rf.configs.items.len);
            try std.testing.expectEqual(@as(usize, 0), rf.diagnostics.items.len);
        } else {
            const json_chars = "{}[]\"\\a:,0";
            const rlen = rand.intRangeAtMost(usize, 0, 160);
            for (0..rlen) |_| try raw.append(alloc, json_chars[rand.uintLessThan(usize, json_chars.len)]);
            var rf = try parseWorkspaceJson(alloc, raw.items, .workspace, .{});
            defer rf.deinit(alloc);
        }
    }

    for (0..320) |i| {
        var name_buf: [16]u8 = undefined;
        const name_len = rand.intRangeAtMost(usize, 1, name_buf.len);
        for (name_buf[0..name_len]) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
        if (i % 2 == 0) name_buf[rand.uintLessThan(usize, name_len)] = '@';
        const name = name_buf[0..name_len];
        const other_name: []const u8 = if (std.mem.eql(u8, name, "other@srv")) "alt@srv" else "other@srv";

        const fp: u64 = rand.int(u64) | 1;
        const step: u64 = rand.int(u64) << 1;
        const fp_other: u64 = fp ^ (if (step == 0) 2 else step);
        const other_fp: u64 = rand.int(u64) | 1;

        const pin_fp = try formatEntry(alloc, name, fp);
        defer alloc.free(pin_fp);
        const pin_other = try formatEntry(alloc, name, fp_other);
        defer alloc.free(pin_other);
        const other_pin = try formatEntry(alloc, other_name, other_fp);
        defer alloc.free(other_pin);

        const has_rejected = rand.boolean();
        const has_match = rand.boolean();
        const has_mismatch = rand.boolean();
        const has_legacy = rand.boolean();
        const enable_all = rand.boolean();
        const other_approved_bare = rand.boolean();
        const other_approved_pin = rand.boolean();
        const other_rejected = rand.boolean();

        var approved: std.ArrayList([]u8) = .empty;
        defer approved.deinit(alloc);
        if (has_match) try approved.append(alloc, pin_fp);
        if (has_mismatch) try approved.append(alloc, pin_other);
        if (has_legacy) try approved.append(alloc, name);
        if (other_approved_bare) try approved.append(alloc, @constCast(other_name));
        if (other_approved_pin) try approved.append(alloc, other_pin);
        rand.shuffle([]u8, approved.items);

        var rejected: std.ArrayList([]u8) = .empty;
        defer rejected.deinit(alloc);
        if (has_rejected) try rejected.append(alloc, name);
        if (other_rejected) try rejected.append(alloc, @constCast(other_name));
        rand.shuffle([]u8, rejected.items);

        const choices: ProjectMcpChoices = .{
            .enable_all = enable_all,
            .approved = approved.items,
            .rejected = rejected.items,
        };
        const legacy_ok = has_legacy and text_utils.isTerminalSafe(name);
        const want: Admission = if (has_rejected)
            .rejected
        else if (has_mismatch)
            .changed
        else if (has_match)
            .approved
        else if (legacy_ok or enable_all)
            .legacy
        else
            .pending;
        try std.testing.expectEqual(want, resolveAdmission(name, fp, choices));

        const want_other: Admission = if (has_rejected)
            .rejected
        else if (has_match)
            .changed
        else if (has_mismatch)
            .approved
        else if (legacy_ok or enable_all)
            .legacy
        else
            .pending;
        try std.testing.expectEqual(want_other, resolveAdmission(name, fp_other, choices));

        const unrelated_before = resolveAdmission(other_name, other_fp, choices);

        var t_approve = try applyAction(alloc, choices, .{ .approve = pin_fp });
        defer t_approve.choices.deinit(alloc);
        try std.testing.expectEqual(Admission.approved, resolveAdmission(name, fp, t_approve.choices));
        try std.testing.expectEqual(Admission.changed, resolveAdmission(name, fp_other, t_approve.choices));
        try std.testing.expect(!containsName(t_approve.choices.rejected, name));
        try std.testing.expectEqual(enable_all, t_approve.choices.enable_all);
        try std.testing.expectEqual(unrelated_before, resolveAdmission(other_name, other_fp, t_approve.choices));
        var name_entries: usize = 0;
        for (t_approve.choices.approved) |entry| {
            if (std.mem.eql(u8, splitEntry(entry).name, name)) {
                try std.testing.expectEqualStrings(pin_fp, entry);
                name_entries += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), name_entries);

        var t_reapprove = try applyAction(alloc, t_approve.choices, .{ .approve = pin_other });
        defer t_reapprove.choices.deinit(alloc);
        try std.testing.expectEqual(Admission.approved, resolveAdmission(name, fp_other, t_reapprove.choices));
        try std.testing.expectEqual(Admission.changed, resolveAdmission(name, fp, t_reapprove.choices));

        var t_reject = try applyAction(alloc, choices, .{ .reject = name });
        defer t_reject.choices.deinit(alloc);
        try std.testing.expectEqual(Admission.rejected, resolveAdmission(name, fp, t_reject.choices));
        try std.testing.expectEqual(Admission.rejected, resolveAdmission(name, fp_other, t_reject.choices));
        try std.testing.expect(containsName(t_reject.choices.rejected, name));
        for (t_reject.choices.approved) |entry| try std.testing.expect(!std.mem.eql(u8, splitEntry(entry).name, name));
        try std.testing.expectEqual(unrelated_before, resolveAdmission(other_name, other_fp, t_reject.choices));

        var t_pin = try applyAction(alloc, choices, .{ .pin = &.{pin_fp} });
        defer t_pin.choices.deinit(alloc);
        try std.testing.expect(!t_pin.choices.enable_all);
        try std.testing.expectEqual(if (want == .legacy) Admission.approved else want, resolveAdmission(name, fp, t_pin.choices));
        if (want == .legacy) try std.testing.expectEqual(Admission.changed, resolveAdmission(name, fp_other, t_pin.choices));

        var t_all = try applyAction(alloc, choices, .{ .approve_all = &.{pin_fp} });
        defer t_all.choices.deinit(alloc);
        try std.testing.expect(!t_all.choices.enable_all);
        if (has_rejected) {
            try std.testing.expectEqual(Admission.rejected, resolveAdmission(name, fp, t_all.choices));
        } else {
            try std.testing.expectEqual(Admission.approved, resolveAdmission(name, fp, t_all.choices));
            try std.testing.expectEqual(Admission.changed, resolveAdmission(name, fp_other, t_all.choices));
        }

        var t_revoke = try applyAction(alloc, choices, .revoke_all);
        defer t_revoke.choices.deinit(alloc);
        try std.testing.expect(!t_revoke.choices.enable_all);
        try std.testing.expectEqual(@as(usize, 0), t_revoke.choices.approved.len);
        try std.testing.expectEqual(has_rejected, containsName(t_revoke.choices.rejected, name));
        try std.testing.expectEqual(if (has_rejected) Admission.rejected else Admission.pending, resolveAdmission(name, fp, t_revoke.choices));
        try std.testing.expectEqual(if (other_rejected) Admission.rejected else Admission.pending, resolveAdmission(other_name, other_fp, t_revoke.choices));
    }

    // Literal rejection isolation and tab-separated legacy pin invariants (512+ steps).
    const long_245 = text_utils.repeat("a", 245);
    const long_1024 = text_utils.repeat("b", 1007) ++ "@0123456789abcdef";
    const long_1041 = text_utils.repeat("c", 1024) ++ "\t0123456789abcdef";
    const pool = [_][]const u8{
        "docs",
        "docs@0123456789abcdef",
        "docs@0000000000000000",
        "docs\tprod",
        "docs\t0123456789ABCDEF",
        "docs\t0123456789abcdef",
        "server\x00a",
        long_245,
        long_1024,
        long_1041,
    };
    for ([_][]const u8{ "docs@0123456789abcdef", "docs\tprod" }) |legacy_entry| {
        var app = [_][]u8{@constCast(legacy_entry)};
        try std.testing.expectEqual(Admission.pending, resolveAdmission("docs", 0x0123456789abcdef, .{ .approved = &app }));
        try std.testing.expectEqual(Admission.pending, resolveAdmission("docs", 1, .{ .approved = &app }));
    }
    var plain_docs = [_][]u8{@constCast("docs")};
    try std.testing.expectEqual(Admission.legacy, resolveAdmission("docs", 0x11, .{ .approved = &plain_docs }));
    var pinned_docs = try applyAction(alloc, .{ .approved = &plain_docs }, .{ .pin = &.{"docs\t0000000000000011"} });
    defer pinned_docs.choices.deinit(alloc);
    try std.testing.expectEqualStrings("docs\t0000000000000011", pinned_docs.choices.approved[0]);

    var cur: ProjectMcpChoices = .{};
    defer cur.deinit(alloc);
    for (0..540) |step| {
        if (step % 45 == 0) {
            cur.deinit(alloc);
            cur = .{};
        }
        const pick = pool[rand.uintLessThan(usize, pool.len)];
        const h: u64 = rand.int(u64) | 1;
        const pin = try formatEntry(alloc, pick, h);
        defer alloc.free(pin);
        const pick2 = pool[rand.uintLessThan(usize, pool.len)];
        const pin2 = try formatEntry(alloc, pick2, rand.int(u64) | 1);
        defer alloc.free(pin2);
        const action: ProjectMcpAction = switch (rand.uintLessThan(u8, 6)) {
            0 => .{ .approve = pin },
            1 => .{ .reject = pick },
            2 => .{ .approve_all = &.{ pin, pin2 } },
            3 => .{ .pin = &.{pin} },
            4 => .revoke_all,
            else => .reset,
        };
        var next = try applyAction(alloc, cur, action);
        errdefer next.choices.deinit(alloc);

        // Invariant 1: a rejected entry disappears only on .reset or exact .approve of its literal name.
        for (cur.rejected) |r| {
            const may_drop = switch (action) {
                .reset => true,
                .approve => |e| std.mem.eql(u8, splitEntry(e).name, r),
                else => false,
            };
            if (!may_drop) try std.testing.expect(containsName(next.choices.rejected, r));
        }
        // Invariant 2: .reject removes only entries whose splitEntry(entry).name equals literal name, and removes all such entries.
        if (action == .reject) {
            for (next.choices.approved) |e| try std.testing.expect(!std.mem.eql(u8, splitEntry(e).name, pick));
            for (cur.approved) |e| {
                if (!std.mem.eql(u8, splitEntry(e).name, pick)) try std.testing.expect(containsName(next.choices.approved, e));
            }
            try std.testing.expect(containsName(next.choices.rejected, pick));
        }
        cur.deinit(alloc);
        cur = next.choices;
    }
}

test "saved choice forms only admit exact pinned entries or plain legacy names" {
    const Ref = struct {
        fn parseTrailingHex(entry: []const u8, sep: u8) ?struct { prefix: []const u8, hash: u64 } {
            if (entry.len < 18 or entry[entry.len - 17] != sep) return null;
            const at = entry.len - 17;
            var h: u64 = 0;
            for (entry[at + 1 ..]) |b| {
                const d: u8 = switch (b) {
                    '0'...'9' => b - '0',
                    'a'...'f' => b - 'a' + 10,
                    else => return null,
                };
                h = (h << 4) | d;
            }
            return .{ .prefix = entry[0..at], .hash = if (h == 0) 2 else h };
        }

        fn model(name: []const u8, fp: u64, choices: ProjectMcpChoices) Admission {
            for (choices.rejected) |r| {
                if (std.mem.eql(u8, r, name)) return .rejected;
            }
            var has_match = false;
            var has_legacy = false;
            for (choices.approved) |e| {
                if (parseTrailingHex(e, '\t')) |p| {
                    if (std.mem.eql(u8, p.prefix, name)) {
                        if (p.hash != fp) return .changed;
                        has_match = true;
                    }
                    continue;
                }
                if (std.mem.eql(u8, e, name) and parseTrailingHex(e, '@') == null and text_utils.isTerminalSafe(e)) {
                    has_legacy = true;
                }
            }
            if (has_match) return .approved;
            if (choices.enable_all or has_legacy) return .legacy;
            return .pending;
        }
    };

    const alloc = std.testing.allocator;
    const h_hex = "0123456789abcdef";
    const h_val: u64 = 0x0123456789abcdef;
    const z_hex = "0000000000000000";

    // Explicit check: .pin must not convert "docs@0123456789abcdef" for either name, while plain "docs" upgrades.
    {
        var legacy_at = [_][]u8{@constCast("docs@" ++ h_hex)};
        const choices: ProjectMcpChoices = .{ .approved = &legacy_at };
        try std.testing.expectEqual(Admission.pending, resolveAdmission("docs", h_val, choices));
        try std.testing.expectEqual(Admission.pending, resolveAdmission("docs@" ++ h_hex, h_val, choices));
        var pin_attempt = try applyAction(alloc, choices, .{
            .pin = &.{ "docs\t" ++ h_hex, "docs@" ++ h_hex ++ "\t" ++ h_hex },
        });
        defer pin_attempt.choices.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), pin_attempt.choices.approved.len);
        try std.testing.expectEqualStrings("docs@" ++ h_hex, pin_attempt.choices.approved[0]);
        try std.testing.expectEqual(Admission.pending, resolveAdmission("docs", h_val, pin_attempt.choices));
        try std.testing.expectEqual(Admission.pending, resolveAdmission("docs@" ++ h_hex, h_val, pin_attempt.choices));

        var plain = [_][]u8{@constCast("docs")};
        var pin_plain = try applyAction(alloc, .{ .approved = &plain }, .{ .pin = &.{"docs\t" ++ h_hex} });
        defer pin_plain.choices.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), pin_plain.choices.approved.len);
        try std.testing.expectEqualStrings("docs\t" ++ h_hex, pin_plain.choices.approved[0]);
    }

    const forms = [_][]const u8{
        "docs",
        "docs@" ++ h_hex,
        "docs@" ++ z_hex,
        "@" ++ h_hex,
        "docs\t" ++ h_hex,
        "docs\t" ++ z_hex,
        "\t" ++ h_hex,
        "docs@" ++ h_hex ++ "\t" ++ h_hex,
        "docs\t" ++ h_hex ++ "@" ++ h_hex,
        "docs@" ++ h_hex ++ "@" ++ h_hex,
        "docs\t" ++ h_hex ++ "\t" ++ h_hex,
        "docs@0123456789ABCDEF",
        "docs@0123456789AbCdEf",
        "docs@0123456789abcde",
        "docs@0123456789abcdef0",
        "docs\tprod",
        "docs\nprod",
        "docs\x00prod",
        "",
    };

    const fps = [_]u64{ 0, 1, 2, h_val, h_val ^ 2, 0xffff_ffff_ffff_ffff };
    for (forms) |name| {
        for (forms) |entry| {
            var app = [_][]u8{@constCast(entry)};
            for (fps) |fp| {
                for ([_]bool{ false, true }) |enable_all| {
                    const ch: ProjectMcpChoices = .{ .enable_all = enable_all, .approved = &app };
                    try std.testing.expectEqual(Ref.model(name, fp, ch), resolveAdmission(name, fp, ch));
                }
            }
        }
    }

    var prng: std.Random.DefaultPrng = .init(0x2026_1230);
    const rand = prng.random();
    const alphabet = "ab019fF@\t\n";
    var rand_bufs: [8][48]u8 = undefined;
    for (0..1200) |iter| {
        var rand_slices: [8][]u8 = undefined;
        for (0..rand_bufs.len) |k| {
            const len = rand.intRangeAtMost(usize, 0, rand_bufs[k].len);
            for (rand_bufs[k][0..len]) |*b| b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
            rand_slices[k] = rand_bufs[k][0..len];
        }
        var approved: std.ArrayList([]u8) = .empty;
        defer approved.deinit(alloc);
        var rejected: std.ArrayList([]u8) = .empty;
        defer rejected.deinit(alloc);
        const n_app = rand.intRangeAtMost(usize, 0, 6);
        for (0..n_app) |_| {
            const item: []u8 = if (rand.boolean())
                @constCast(forms[rand.uintLessThan(usize, forms.len)])
            else
                rand_slices[rand.uintLessThan(usize, rand_slices.len)];
            try approved.append(alloc, item);
        }
        const n_rej = rand.intRangeAtMost(usize, 0, 4);
        for (0..n_rej) |_| {
            const item: []u8 = if (rand.boolean())
                @constCast(forms[rand.uintLessThan(usize, forms.len)])
            else
                rand_slices[rand.uintLessThan(usize, rand_slices.len)];
            try rejected.append(alloc, item);
        }
        const query: []const u8 = if (iter % 3 == 0)
            forms[rand.uintLessThan(usize, forms.len)]
        else if (iter % 3 == 1 and approved.items.len > 0)
            approved.items[rand.uintLessThan(usize, approved.items.len)]
        else
            rand_slices[rand.uintLessThan(usize, rand_slices.len)];
        const fp: u64 = if (rand.boolean()) fps[rand.uintLessThan(usize, fps.len)] else (rand.int(u64) | 1);
        const choices: ProjectMcpChoices = .{
            .enable_all = rand.boolean(),
            .approved = approved.items,
            .rejected = rejected.items,
        };
        try std.testing.expectEqual(Ref.model(query, fp, choices), resolveAdmission(query, fp, choices));
    }
}
