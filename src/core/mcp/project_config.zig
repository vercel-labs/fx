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
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;
const McpAuthConfig = mcp_contract.McpAuthConfig;
const McpEnvVar = mcp_contract.McpEnvVar;
const McpHttpHeader = mcp_contract.McpHttpHeader;
const McpHttpHeaderEnv = mcp_contract.McpHttpHeaderEnv;
const McpServerConfig = mcp_contract.McpServerConfig;
const McpTransport = mcp_contract.McpTransport;

pub const enabled_servers_key = "enabledMcpjsonServers";
pub const enabled_hashes_key = "enabledMcpjsonServerHashes";
pub const disabled_servers_key = "disabledMcpjsonServers";
pub const enable_all_key = "enableAllProjectMcpServers";

pub const ServerHash = struct { name: []const u8, hash: [64]u8 };
pub const SortPrev = struct { k: []const u8, i: usize };

pub const ProjectMcpChoices = struct {
    enable_all: bool = false,
    approved: [][]u8 = &.{},
    rejected: [][]u8 = &.{},
    hashes_present: bool = false,
    hashes: []ServerHash = &.{},

    pub fn deinit(self: *ProjectMcpChoices, alloc: Allocator) void {
        freeOwnedStrings(alloc, self.approved);
        freeOwnedStrings(alloc, self.rejected);
        freeHashes(alloc, self.hashes);
        self.* = undefined;
    }
};

pub const ProjectMcpAction = union(enum) {
    approve: ServerHash,
    reject: []const u8,
    approve_all: []const ServerHash,
    backfill: []const ServerHash,
    /// Takes back `approve_all` (`fx hook untrust`): every server waits for approval again, except one the person
    /// approved or rejected by itself, which keeps that choice.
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

pub fn renderWorkspaceDiagnostic(alloc: Allocator, diagnostic: WorkspaceDiagnostic) ![]u8 {
    if (diagnostic.cause == .server_changed) return formatChangedServer(alloc, diagnostic.server_name orelse "unknown");
    var encoded_server = try text_utils.encodeTerminalSafe(alloc, diagnostic.server_name orelse "unknown", 160);
    defer encoded_server.deinit(alloc);
    if (diagnostic.cause == .missing_environment_variable) {
        var encoded_variable = try text_utils.encodeTerminalSafe(alloc, diagnostic.environment_variable orelse "unknown", max_rendered_environment_name_bytes);
        defer encoded_variable.deinit(alloc);
        const field = if (diagnostic.environment_field) |value| @tagName(value) else "value";
        return fmt_rt.allocPrint(alloc, "{s} server '{s}' field {s} requires environment variable '{s}'; set it or use ${{{s}:-default}}.", .{ diagnosticFile(diagnostic), encoded_server.bytes, field, encoded_variable.bytes, encoded_variable.bytes });
    }
    if (diagnostic.cause == .ignored_key) return fmt_rt.allocPrint(alloc, "{s} server '{s}' sets \"{s}\", which fx ignores; remove it.", .{ diagnosticFile(diagnostic), encoded_server.bytes, @tagName(diagnostic.ignored_key orelse .required) });
    if (diagnostic.cause == .misspelled_key) {
        const misspelled = diagnostic.misspelled orelse return alloc.dupe(u8, "the profile has a key that looks like a misspelling of its servers key.");
        const words = try misspelledWords(alloc, misspelled);
        defer alloc.free(words);
        return fmt_rt.allocPrint(alloc, "{s}: {s}.", .{ diagnosticFile(diagnostic), words });
    }
    if (diagnostic.server_name == null) if (wholeFileWords(diagnostic)) |why| return fmt_rt.allocPrint(alloc, "{s} was skipped: {s}, so fx loads none of its servers.", .{ diagnosticFile(diagnostic), why });
    const why: []const u8 = if (diagnostic.cause == .invalid_entry) entryProblemWords(diagnostic.problem orelse .other) else if (diagnostic.cause == .ignored_alias) "the file has both \"mcp\" and \"mcpServers\", and fx reads only \"mcp\"; merge them into one" else @tagName(diagnostic.cause);
    return fmt_rt.allocPrint(alloc, "{s} server '{s}' was skipped: {s}.", .{ diagnosticFile(diagnostic), encoded_server.bytes, why });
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

    pub fn deinit(self: *WorkspaceParseResult, alloc: Allocator) void {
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

fn parseWorkspaceJsonInternal(alloc: Allocator, json_text: []const u8, scope: mcp_contract.ConfigScope, choices: ProjectMcpChoices) Allocator.Error!WorkspaceParseResult {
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
        var config = parseServerEntry(alloc, entry.key_ptr.*, entry.value_ptr.*, .{ .source = .workspace, .scope = scope, .force_optional = true, .allow_stored_credentials = false, .allow_authorization_header = true, .workspace_admission = .pending }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try noteInvalidEntry(alloc, &result.diagnostics, false, entry.key_ptr.*, err, entry.value_ptr.*);
                continue;
            },
        };
        errdefer config.deinit(alloc);
        const fp = serverFingerprint(&config);
        const decision = resolveAdmission(config.name, fp, choices);
        config.fingerprint = fp;
        config.workspace_admission = decision.admission;
        config.approval_changed = decision.changed;
        if (decision.changed) {
            const dup = try alloc.dupe(u8, config.name);
            errdefer alloc.free(dup);
            try result.diagnostics.append(alloc, .{ .server_name = dup, .cause = .server_changed });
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

pub noinline fn parseChoices(alloc: Allocator, workspace_value: ?std.json.Value, diagnostics: *std.ArrayList(WorkspaceDiagnostic)) !ProjectMcpChoices {
    const value = workspace_value orelse return .{};
    if (value != .object) return error.InvalidProjectMcpChoices;
    const object = value.object;
    var out: ProjectMcpChoices = .{};
    errdefer out.deinit(alloc);
    if (object.get(disabled_servers_key)) |field| out.rejected = try parseUniqueStringArray(alloc, field);
    if (object.get(enable_all_key)) |field| {
        if (field != .bool) return error.InvalidProjectMcpChoices;
        out.enable_all = field.bool;
    }
    if (object.get(enabled_hashes_key)) |field| {
        out.hashes_present = true;
        out.hashes = try parseHashes(alloc, field);
    }
    if (object.get(enabled_servers_key)) |field| {
        const raw = try parseUniqueStringArray(alloc, field);
        defer freeOwnedStrings(alloc, raw);
        var normalized: std.ArrayList([]u8) = .empty;
        errdefer freeOwnedList(alloc, &normalized);
        for (raw) |name| {
            if (containsName(out.rejected, name)) {
                const server_name = try alloc.dupe(u8, name);
                errdefer mem_utils.free(alloc, server_name);
                try diagnostics.append(alloc, .{ .server_name = server_name, .cause = .approved_rejected_overlap });
                continue;
            }
            try appendOwnedName(alloc, &normalized, name);
        }
        out.approved = try normalized.toOwnedSlice(alloc);
    }
    return out;
}

pub noinline fn applyAction(alloc: Allocator, current: ProjectMcpChoices, action: ProjectMcpAction) !ProjectMcpTransition {
    var out: ProjectMcpChoices = .{ .enable_all = if (action == .approve_all) true else if (action == .revoke_all or action == .reset) false else current.enable_all };
    errdefer out.deinit(alloc);
    {
        var approved: std.ArrayList([]u8) = .empty;
        errdefer freeOwnedList(alloc, &approved);
        var rejected: std.ArrayList([]u8) = .empty;
        errdefer freeOwnedList(alloc, &rejected);
        switch (action) {
            .approve => |e| {
                try appendNamesExcept(alloc, &approved, current.approved, null);
                if (!containsName(approved.items, e.name)) try appendOwnedName(alloc, &approved, e.name);
                try appendNamesExcept(alloc, &rejected, current.rejected, e.name);
            },
            .reject => |name| {
                try appendNamesExcept(alloc, &approved, current.approved, name);
                try appendNamesExcept(alloc, &rejected, current.rejected, null);
                if (!containsName(rejected.items, name)) try appendOwnedName(alloc, &rejected, name);
            },
            .approve_all, .backfill, .revoke_all => {
                try appendNamesExcept(alloc, &approved, current.approved, null);
                try appendNamesExcept(alloc, &rejected, current.rejected, null);
            },
            .reset => {},
        }
        out.approved = try approved.toOwnedSlice(alloc);
        out.rejected = try rejected.toOwnedSlice(alloc);
    }
    const extra: usize = switch (action) {
        .approve => 1,
        .approve_all, .backfill => |s| s.len,
        else => 0,
    };
    if (current.hashes.len + extra > 0) {
        const buf = try alloc.alloc(ServerHash, current.hashes.len + extra);
        var len: usize = 0;
        errdefer freeHashBuf(alloc, buf, len);
        for (current.hashes) |e| {
            const drop = containsName(out.rejected, e.name) or action == .reset or ((action == .approve_all or action == .revoke_all) and !containsName(out.approved, e.name));
            if (!drop) try putHashAt(alloc, buf, &len, e);
        }
        switch (action) {
            .approve => |e| try putHashAt(alloc, buf, &len, e),
            .approve_all => |snap| for (snap) |e| if (!containsName(out.rejected, e.name)) try putHashAt(alloc, buf, &len, e),
            .backfill => |snap| if (!current.hashes_present and (current.enable_all or current.approved.len > 0)) for (snap) |e| if (!containsName(out.rejected, e.name) and (current.enable_all or containsName(out.approved, e.name))) try putHashAt(alloc, buf, &len, e),
            .reject, .revoke_all, .reset => {},
        }
        out.hashes = try finishHashBuf(alloc, buf, len);
    }
    out.hashes_present = switch (action) {
        .approve, .approve_all => true,
        .reset => false,
        .backfill => current.hashes_present or current.enable_all or current.approved.len > 0,
        .reject, .revoke_all => out.hashes.len > 0 or (current.hashes_present and (out.enable_all or out.approved.len > 0)),
    };
    return .{ .choices = out };
}

noinline fn resolveAdmission(name: []const u8, fp: [64]u8, choices: ProjectMcpChoices) struct { admission: mcp_contract.WorkspaceAdmission, changed: bool = false } {
    if (containsName(choices.rejected, name)) return .{ .admission = .rejected };
    const in_approved = containsName(choices.approved, name);
    if (!choices.enable_all and !in_approved) return .{ .admission = .pending };
    if (!choices.hashes_present) return .{ .admission = .approved };
    if (findHash(choices.hashes, name)) |saved| return if (std.mem.eql(u8, saved, &fp)) .{ .admission = .approved } else .{ .admission = .pending, .changed = true };
    return .{ .admission = .pending, .changed = in_approved };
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
        auth.scopes_configured = true;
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

noinline fn appendNamesExcept(
    alloc: Allocator,
    output: *std.ArrayList([]u8),
    input: []const []const u8,
    excluded: ?[]const u8,
) !void {
    for (input) |name| {
        if (excluded) |value| if (std.mem.eql(u8, name, value)) continue;
        if (!containsName(output.items, name)) try appendOwnedName(alloc, output, name);
    }
}

fn appendOwnedName(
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

const Sha256 = std.crypto.hash.sha2.Sha256;
pub noinline fn formatChangedServer(alloc: Allocator, name: []const u8) Allocator.Error![]u8 {
    var safe = try text_utils.encodeTerminalSafe(alloc, name, 160);
    defer safe.deinit(alloc);
    return fmt_rt.allocPrint(alloc, "The MCP server \"{s}\" has changed since you approved it.", .{safe.bytes});
}
/// Canonical SHA-256 hex digest over a pre-expansion config before `cwd` is mutated.
noinline fn serverFingerprint(c: *const McpServerConfig) [64]u8 {
    var h = Sha256.init(.{});
    feedRaw(&h, "fx-mcp-v1\x00");
    feedStr(&h, c.name);
    feedRaw(&h, &.{switch (c.transport) {
        .stdio => 0,
        .http => 1,
        .sse => 2,
    }});
    feedOpt(&h, c.command);
    feedStrs(&h, c.args);
    feedOpt(&h, c.cwd);
    feedPairs(&h, c.env);
    feedOpt(&h, c.url);
    feedPairs(&h, c.headers);
    feedPairs(&h, c.header_env);
    feedOpt(&h, c.bearer_token_env);
    feedRaw(&h, &.{@intFromBool(c.auth != null)});
    if (c.auth) |a| {
        for ([_]?[]const u8{ a.resource, a.client_id, a.client_secret_env, a.client_metadata_url }) |v| feedOpt(&h, v);
        feedRaw(&h, &.{@intFromBool(a.scopes_configured)});
        feedStrs(&h, a.scopes);
        feedRaw(&h, &.{@intFromBool(a.callback_port != null)});
        if (a.callback_port) |p| feedInt(&h, u16, p);
    }
    feedRaw(&h, &.{@intFromBool(c.shared)});
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}
noinline fn feedRaw(h: *Sha256, s: []const u8) void {
    h.update(s);
}
fn feedInt(h: *Sha256, comptime T: type, v: T) void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    feedRaw(h, &b);
}
noinline fn feedStr(h: *Sha256, s: []const u8) void {
    feedInt(h, u32, @intCast(s.len));
    feedRaw(h, s);
}
noinline fn feedOpt(h: *Sha256, s: ?[]const u8) void {
    feedRaw(h, &.{@intFromBool(s != null)});
    if (s) |v| feedStr(h, v);
}
noinline fn feedStrs(h: *Sha256, items: []const []const u8) void {
    feedInt(h, u32, @intCast(items.len));
    for (items) |s| feedStr(h, s);
}
fn feedPairs(h: *Sha256, items: anytype) void {
    const f = @typeInfo(@typeInfo(@TypeOf(items)).pointer.child).@"struct".field_names;
    feedInt(h, u32, @intCast(items.len));
    var prev: ?SortPrev = null;
    for (0..items.len) |_| {
        const e = &items[nextSortedKey(items, &prev)];
        feedStr(h, @field(e, f[0]));
        feedStr(h, @field(e, f[1]));
    }
}
pub fn nextSortedKey(items: anytype, prev: *?SortPrev) usize {
    const T = @typeInfo(@TypeOf(items)).pointer.child;
    const kf = @typeInfo(T).@"struct".field_names[0];
    const S = struct {
        fn at(p: *const anyopaque, i: usize) []const u8 {
            const ptr: [*]const T = @ptrCast(@alignCast(p));
            return @field(ptr[i], kf);
        }
    };
    return nextSorted(items.len, prev, @ptrCast(items.ptr), S.at);
}
noinline fn nextSorted(n: usize, prev: *?SortPrev, ctx: *const anyopaque, at: *const fn (*const anyopaque, usize) []const u8) usize {
    var best: ?usize = null;
    for (0..n) |i| {
        const k = at(ctx, i);
        if (prev.*) |p| if (std.mem.order(u8, k, p.k) == .lt or (std.mem.eql(u8, k, p.k) and i <= p.i)) continue;
        if (best == null or std.mem.order(u8, k, at(ctx, best.?)) == .lt) best = i;
    }
    prev.* = .{ .k = at(ctx, best.?), .i = best.? };
    return best.?;
}
pub noinline fn isValidServerNameKey(name: []const u8) bool {
    return name.len > 0 and name.len <= 1024 and std.unicode.utf8ValidateSlice(name) and std.mem.findScalar(u8, name, 0) == null;
}
pub noinline fn isValidHash(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |b| if (!((b >= '0' and b <= '9') or (b >= 'a' and b <= 'f'))) return false;
    return true;
}
pub noinline fn findHash(hashes: []const ServerHash, name: []const u8) ?*const [64]u8 {
    for (hashes) |*e| if (std.mem.eql(u8, e.name, name)) return &e.hash;
    return null;
}
noinline fn putHashAt(alloc: Allocator, buf: []ServerHash, len: *usize, entry: ServerHash) Allocator.Error!void {
    if (findHash(buf[0..len.*], entry.name)) |dst| {
        @constCast(dst).* = entry.hash;
        return;
    }
    const name = try alloc.dupe(u8, entry.name);
    buf[len.*] = .{ .name = name, .hash = entry.hash };
    len.* += 1;
}
noinline fn freeHashBuf(alloc: Allocator, buf: []const ServerHash, init_len: usize) void {
    for (buf[0..init_len]) |*e| alloc.free(e.name);
    alloc.free(buf);
}
pub noinline fn freeHashes(alloc: Allocator, hashes: []const ServerHash) void {
    freeHashBuf(alloc, hashes, hashes.len);
}
noinline fn finishHashBuf(alloc: Allocator, buf: []ServerHash, len: usize) Allocator.Error![]ServerHash {
    if (len == 0) {
        alloc.free(buf);
        return &.{};
    }
    return if (len == buf.len) buf else alloc.realloc(buf, len);
}
noinline fn parseHashes(alloc: Allocator, field: std.json.Value) ![]ServerHash {
    if (field != .object) return error.InvalidProjectMcpChoices;
    const count = field.object.count();
    if (count == 0) return &.{};
    const buf = try alloc.alloc(ServerHash, count);
    var len: usize = 0;
    errdefer freeHashBuf(alloc, buf, len);
    var it = field.object.iterator();
    while (it.next()) |e| {
        if (!isValidServerNameKey(e.key_ptr.*) or e.value_ptr.* != .string or !isValidHash(e.value_ptr.string)) return error.InvalidProjectMcpChoices;
        try putHashAt(alloc, buf, &len, .{ .name = e.key_ptr.*, .hash = e.value_ptr.string[0..64].* });
    }
    return finishHashBuf(alloc, buf, len);
}
pub noinline fn collectHashes(alloc: Allocator, configs: []const McpServerConfig, approved_only: bool) Allocator.Error![]ServerHash {
    if (configs.len == 0) return &.{};
    const buf = try alloc.alloc(ServerHash, configs.len);
    var len: usize = 0;
    errdefer freeHashBuf(alloc, buf, len);
    for (configs) |*c| if ((!approved_only or c.workspace_admission == .approved) and isValidServerNameKey(c.name)) try putHashAt(alloc, buf, &len, .{ .name = c.name, .hash = c.fingerprint orelse serverFingerprint(c) });
    return finishHashBuf(alloc, buf, len);
}

fn freeOwnedStrings(alloc: Allocator, values: []const []const u8) void {
    if (values.len == 0) return;
    for (values) |value| alloc.free(value);
    alloc.free(values);
}

fn freeOwnedList(alloc: Allocator, values: *std.ArrayList([]u8)) void {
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
    const h: [64]u8 = @splat('a');
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.rejected, resolveAdmission("alpha", h, rejected.choices).admission);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.approved, resolveAdmission("beta", h, rejected.choices).admission);

    var approved = try applyAction(alloc, rejected.choices, .{ .approve = .{ .name = "alpha", .hash = h } });
    defer approved.choices.deinit(alloc);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.approved, resolveAdmission("alpha", h, approved.choices).admission);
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
        "{\"enabledMcpjsonServers\":[\"alpha\",\"overlap\"],\"enabledMcpjsonServerHashes\":{\"alpha\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"disabledMcpjsonServers\":[\"overlap\",\"beta\"],\"enableAllProjectMcpServers\":true}",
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

test "revoke_all takes back approve_all and keeps each server's own choice" {
    const alloc = std.testing.allocator;
    var approved = [_][]u8{@constCast("docs")};
    var rejected = [_][]u8{@constCast("other")};
    const current: ProjectMcpChoices = .{ .enable_all = true, .approved = &approved, .rejected = &rejected };
    var transition = try applyAction(alloc, current, .revoke_all);
    defer transition.choices.deinit(alloc);
    try std.testing.expect(!transition.choices.enable_all);
    try std.testing.expectEqual(@as(usize, 1), transition.choices.approved.len);
    try std.testing.expectEqualStrings("docs", transition.choices.approved[0]);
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

test "serverFingerprint, formatChangedServer, parseChoices, applyAction, and resolveAdmission" {
    const alloc = std.testing.allocator;
    const h1: [64]u8 = @splat('1');
    const h2: [64]u8 = @splat('2');
    var e1 = [_]McpEnvVar{.{ .key = @constCast("A"), .value = @constCast("1") }};
    var e2 = [_]McpEnvVar{.{ .key = @constCast("A"), .value = @constCast("2") }};
    var hd1 = [_]McpHttpHeader{.{ .name = @constCast("X"), .value = @constCast("1") }};
    var hd2 = [_]McpHttpHeader{.{ .name = @constCast("X"), .value = @constCast("2") }};
    var he1 = [_]McpHttpHeaderEnv{.{ .name = @constCast("Y"), .env = @constCast("E1") }};
    var he2 = [_]McpHttpHeaderEnv{.{ .name = @constCast("Y"), .env = @constCast("E2") }};
    var s1 = [_][]u8{@constCast("r")};
    var s2 = [_][]u8{@constCast("w")};
    const base: McpServerConfig = .{
        .name = "s",
        .transport = .stdio,
        .command = "true",
        .args = &.{ "a", "bc" },
        .cwd = "/w",
        .env = &e1,
        .url = "https://a.example",
        .headers = &hd1,
        .header_env = &he1,
        .bearer_token_env = @constCast("T1"),
        .shared = true,
        .auth = .{ .resource = @constCast("r1"), .client_id = @constCast("c1"), .client_secret_env = @constCast("s1"), .client_metadata_url = @constCast("m1"), .scopes_configured = true, .scopes = &s1, .callback_port = 80 },
    };
    const fp0 = serverFingerprint(&base);
    try std.testing.expect(isValidHash(&fp0));
    var non = base;
    non.enabled = false;
    non.startup_timeout_ms = 9;
    non.operation_timeout_ms = 9;
    non.required = true;
    non.restart_limit = 9;
    try std.testing.expectEqual(fp0, serverFingerprint(&non));
    for (0..20) |i| {
        var m = base;
        switch (i) {
            0 => m.name = "t",
            1 => m.transport = .http,
            2 => m.transport = .sse,
            3 => m.command = "false",
            4 => m.args = &.{ "ab", "c" },
            5 => m.args = &.{"${FOO}"},
            6 => m.cwd = "/x",
            7 => m.env = &e2,
            8 => m.url = "https://b.example",
            9 => m.headers = &hd2,
            10 => m.header_env = &he2,
            11 => m.bearer_token_env = @constCast("T2"),
            12 => m.auth = null,
            13 => m.auth.?.resource = @constCast("r2"),
            14 => m.auth.?.client_id = @constCast("c2"),
            15 => m.auth.?.client_secret_env = @constCast("s2"),
            16 => m.auth.?.client_metadata_url = @constCast("m2"),
            17 => m.auth.?.scopes = &s2,
            18 => m.auth.?.callback_port = 81,
            else => m.shared = false,
        }
        try std.testing.expect(!std.mem.eql(u8, &fp0, &serverFingerprint(&m)));
    }
    var r1 = base;
    r1.transport = .http;
    var r2 = r1;
    r2.env = &e2;
    try std.testing.expect(!std.mem.eql(u8, &serverFingerprint(&r1), &serverFingerprint(&r2)));
    var ao = base;
    ao.auth = .{ .scopes_configured = false };
    var ae = base;
    ae.auth = .{ .scopes_configured = true };
    try std.testing.expect(!std.mem.eql(u8, &serverFingerprint(&ao), &serverFingerprint(&ae)));
    const p_raw = "{\"mcpServers\":{\"s\":{\"command\":\"true\",\"args\":[\"${FOO}\"]}}}";
    var w1 = try parseWorkspaceJson(alloc, p_raw, .workspace, .{});
    defer w1.deinit(alloc);
    try std.testing.expectEqualStrings("${FOO}", w1.configs.items[0].args[0]);
    const msg = try formatChangedServer(alloc, "a\x1b[31m\nb\u{202E}c");
    defer alloc.free(msg);
    try std.testing.expect(std.mem.findScalar(u8, msg, 0x1b) == null and std.mem.findScalar(u8, msg, '\n') == null and std.mem.find(u8, msg, "\u{202E}") == null);
    const z64 = text_utils.repeat("0", 64);
    const a64 = text_utils.repeat("A", 64);
    const g64 = text_utils.repeat("g", 64);
    const long_key = text_utils.repeat("a", 1025);
    for ([_][]const u8{
        "{\"enabledMcpjsonServerHashes\":[]}",
        "{\"enabledMcpjsonServerHashes\":{\"\":\"" ++ z64 ++ "\"}}",
        "{\"enabledMcpjsonServerHashes\":{\"a\\u0000b\":\"" ++ z64 ++ "\"}}",
        "{\"enabledMcpjsonServerHashes\":{\"" ++ long_key ++ "\":\"" ++ z64 ++ "\"}}",
        "{\"enabledMcpjsonServerHashes\":{\"a\":1}}",
        "{\"enabledMcpjsonServerHashes\":{\"a\":\"ab\"}}",
        "{\"enabledMcpjsonServerHashes\":{\"a\":\"" ++ a64 ++ "\"}}",
        "{\"enabledMcpjsonServerHashes\":{\"a\":\"" ++ g64 ++ "\"}}",
    }) |bad| {
        var pv = try std.json.parseFromSlice(std.json.Value, alloc, bad, .{});
        defer pv.deinit();
        var diags: std.ArrayList(WorkspaceDiagnostic) = .empty;
        defer diags.deinit(alloc);
        try std.testing.expectError(error.InvalidProjectMcpChoices, parseChoices(alloc, pv.value, &diags));
    }
    var st = try applyAction(alloc, .{}, .{ .approve = .{ .name = "a", .hash = h1 } });
    defer st.choices.deinit(alloc);
    var st2 = try applyAction(alloc, st.choices, .{ .reject = "a" });
    defer st2.choices.deinit(alloc);
    try std.testing.expect(!st2.choices.hashes_present and st2.choices.hashes.len == 0);
    var st3 = try applyAction(alloc, st2.choices, .{ .approve_all = &.{ .{ .name = "a", .hash = h1 }, .{ .name = "b", .hash = h1 } } });
    defer st3.choices.deinit(alloc);
    try std.testing.expect(findHash(st3.choices.hashes, "a") == null and findHash(st3.choices.hashes, "b") != null);
    var st4 = try applyAction(alloc, st3.choices, .{ .approve_all = &.{.{ .name = "c", .hash = h2 }} });
    defer st4.choices.deinit(alloc);
    try std.testing.expect(findHash(st4.choices.hashes, "b") == null and findHash(st4.choices.hashes, "c") != null);
    var st5 = try applyAction(alloc, st4.choices, .{ .approve = .{ .name = "solo", .hash = h1 } });
    defer st5.choices.deinit(alloc);
    var st6 = try applyAction(alloc, st5.choices, .revoke_all);
    defer st6.choices.deinit(alloc);
    try std.testing.expect(!st6.choices.enable_all and findHash(st6.choices.hashes, "solo") != null and findHash(st6.choices.hashes, "c") == null);
    var st7 = try applyAction(alloc, st6.choices, .reset);
    defer st7.choices.deinit(alloc);
    try std.testing.expect(!st7.choices.hashes_present and st7.choices.approved.len == 0 and st7.choices.rejected.len == 0);
    var leg_ok = [_][]u8{@constCast("a")};
    var leg_no = [_][]u8{@constCast("r")};
    const legacy: ProjectMcpChoices = .{ .approved = &leg_ok, .rejected = &leg_no };
    var bf = try applyAction(alloc, legacy, .{ .backfill = &.{ .{ .name = "a", .hash = h1 }, .{ .name = "r", .hash = h1 }, .{ .name = "x", .hash = h1 } } });
    defer bf.choices.deinit(alloc);
    try std.testing.expect(bf.choices.hashes_present and bf.choices.hashes.len == 1 and findHash(bf.choices.hashes, "a") != null);
    var bf2 = try applyAction(alloc, bf.choices, .{ .backfill = &.{.{ .name = "a", .hash = h2 }} });
    defer bf2.choices.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &h1, findHash(bf2.choices.hashes, "a").?);
    var ap = [_][]u8{@constCast("in")};
    var rj = [_][]u8{@constCast("no")};
    var hs = [_]ServerHash{.{ .name = "in", .hash = h1 }};
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.rejected, resolveAdmission("no", h1, .{ .rejected = &rj }).admission);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.pending, resolveAdmission("u", h1, .{}).admission);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.approved, resolveAdmission("in", h2, .{ .approved = &ap }).admission);
    try std.testing.expectEqual(mcp_contract.WorkspaceAdmission.approved, resolveAdmission("in", h1, .{ .approved = &ap, .hashes_present = true, .hashes = &hs }).admission);
    const ch = resolveAdmission("in", h2, .{ .approved = &ap, .hashes_present = true, .hashes = &hs });
    try std.testing.expect(ch.admission == .pending and ch.changed);
    const miss = resolveAdmission("in", h1, .{ .approved = &ap, .hashes_present = true });
    try std.testing.expect(miss.admission == .pending and miss.changed);
    const fresh = resolveAdmission("new", h1, .{ .enable_all = true, .hashes_present = true });
    try std.testing.expect(fresh.admission == .pending and !fresh.changed);
}

const project_mcp_choices_buffer_bytes = 4096;

fn checkParseChoicesFuzz(bytes: []const u8) !void {
    var depth: usize = 0;
    for (bytes) |b| switch (b) {
        '{', '[' => {
            depth += 1;
            if (depth > 64) return;
        },
        '}', ']' => depth -|= 1,
        else => {},
    };
    const alloc = std.testing.allocator;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return;
    defer parsed.deinit();
    var diags: std.ArrayList(WorkspaceDiagnostic) = .empty;
    defer {
        for (diags.items) |*d| d.deinit(alloc);
        diags.deinit(alloc);
    }
    var c = parseChoices(alloc, parsed.value, &diags) catch |err| switch (err) {
        error.InvalidProjectMcpChoices, error.McpConfigInvalidStringArray, error.OutOfMemory => return,
    };
    defer c.deinit(alloc);
    for (c.hashes) |e| {
        try std.testing.expect(e.name.len > 0 and e.name.len <= 1024 and std.unicode.utf8ValidateSlice(e.name) and std.mem.findScalar(u8, e.name, 0) == null);
        try std.testing.expectEqual(@as(usize, 64), e.hash.len);
        for (e.hash) |b| try std.testing.expect((b >= '0' and b <= '9') or (b >= 'a' and b <= 'f'));
    }
    for (c.approved) |a| try std.testing.expect(!containsName(c.rejected, a));
}

fn fuzzProjectMcpChoices(_: void, smith: *std.testing.Smith) !void {
    var buf: [project_mcp_choices_buffer_bytes]u8 = undefined;
    try checkParseChoicesFuzz(buf[0..smith.slice(&buf)]);
}

test "fixed-seed property check of serverFingerprint invariance and parseChoices fuzz helper" {
    const alloc = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5eed_cafe);
    const rng = prng.random();
    var dup = [_]McpEnvVar{ .{ .key = @constCast("k"), .value = @constCast("1") }, .{ .key = @constCast("k"), .value = @constCast("2") } };
    const dup_cfg: McpServerConfig = .{ .name = "d", .env = &dup };
    _ = serverFingerprint(&dup_cfg);
    var p1 = try parseWorkspaceJson(alloc, "{\"mcpServers\":{\"s\":{\"command\":\"true\",\"args\":[\"x\"],\"env\":{\"B\":\"2\",\"A\":\"1\"}}}}", .workspace, .{});
    defer p1.deinit(alloc);
    var p2 = try parseWorkspaceJson(alloc, "{\"mcpServers\":{\"s\":{\"command\":[\"true\",\"x\"],\"environment\":{\"A\":\"1\",\"B\":\"2\"}}}}", .workspace, .{});
    defer p2.deinit(alloc);
    try std.testing.expectEqual(serverFingerprint(&p1.configs.items[0]), serverFingerprint(&p2.configs.items[0]));
    const keys = [_][]u8{ @constCast("k0"), @constCast("k1"), @constCast("k2"), @constCast("k3") };
    const vals = [_][]u8{ @constCast("v0"), @constCast("v1"), @constCast("v2"), @constCast("v3") };
    for (0..200) |_| {
        var ev_a: [4]McpEnvVar = undefined;
        var ev_b: [4]McpEnvVar = undefined;
        var hd_a: [4]McpHttpHeader = undefined;
        var hd_b: [4]McpHttpHeader = undefined;
        var he_a: [4]McpHttpHeaderEnv = undefined;
        var he_b: [4]McpHttpHeaderEnv = undefined;
        for (0..4) |j| {
            const v = vals[rng.uintLessThan(usize, 4)];
            ev_a[j] = .{ .key = keys[j], .value = v };
            hd_a[j] = .{ .name = keys[j], .value = v };
            he_a[j] = .{ .name = keys[j], .env = v };
        }
        ev_b = ev_a;
        hd_b = hd_a;
        he_b = he_a;
        rng.shuffle(McpEnvVar, &ev_b);
        rng.shuffle(McpHttpHeader, &hd_b);
        rng.shuffle(McpHttpHeaderEnv, &he_b);
        const ca: McpServerConfig = .{ .name = "s", .command = vals[rng.uintLessThan(usize, 4)], .env = &ev_a, .headers = &hd_a, .header_env = &he_a, .shared = rng.boolean() };
        const cb: McpServerConfig = .{ .name = "s", .command = ca.command, .env = &ev_b, .headers = &hd_b, .header_env = &he_b, .shared = ca.shared };
        try std.testing.expectEqual(serverFingerprint(&ca), serverFingerprint(&cb));
        var cm = ca;
        cm.shared = !ca.shared;
        try std.testing.expect(!std.mem.eql(u8, &serverFingerprint(&ca), &serverFingerprint(&cm)));
        var raw: [64]u8 = undefined;
        const n = rng.uintLessThan(usize, raw.len);
        rng.bytes(raw[0..n]);
        try checkParseChoicesFuzz(raw[0..n]);
    }
}

test "project_mcp_choices: parseChoices decodes or refuses fuzzed workspace JSON without crashing" {
    try std.testing.fuzz({}, fuzzProjectMcpChoices, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "{}",
            "[]",
            "{\"enabledMcpjsonServers\":[\"a\"],\"enabledMcpjsonServerHashes\":{\"a\":\"" ++ text_utils.repeat("0", 64) ++ "\"}}",
            "{\"enabledMcpjsonServers\":[\"a\"],\"disabledMcpjsonServers\":[\"a\"],\"enableAllProjectMcpServers\":true}",
            "{\"enabledMcpjsonServerHashes\":[]}",
            "{\"enabledMcpjsonServerHashes\":{\"a\":\"" ++ text_utils.repeat("A", 64) ++ "\"}}",
        }) ++ @import("fuzz_corpus").project_mcp_choices.*),
    });
}

test "every saved input of the project_mcp_choices fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").project_mcp_choices, project_mcp_choices_buffer_bytes);
}
