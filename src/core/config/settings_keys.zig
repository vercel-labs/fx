//! The settings fx knows, like the kernel's sysctl table: every key it reads
//! from the profile `settings.json`, a workspace override inside it, or a
//! project `.fx.json`. Startup ignores keys missing from this list; `fx doctor`
//! reports them.

const std = @import("std");
const experiment_build = @import("experiment_build.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const provider_order = @import("../shared/provider_order.zig");

const Allocator = std.mem.Allocator;

pub const sandbox_team_key = "sandbox_team";
pub const sandbox_project_key = "sandbox_project";

const Where = enum {
    /// Profile `settings.json` and its workspace overrides. A project
    /// `.fx.json` that sets it is ignored with a warning.
    profile,
    /// Also a repo-safe default in a project `.fx.json`.
    project_safe,
    /// No longer used. Read only so it is ignored without being reported.
    retired,
    /// Known in every settings file and never read by fx: `$schema`, which
    /// editors use to check the file.
    editor,
};

/// What a string key's text must look like, beyond its kind.
const Text = enum {
    /// Any text.
    any,
    /// A Vercel team slug or project name: 1 to `max_resource_name_bytes`
    /// bytes of ASCII letters, digits, `-`, `_`, and `.`, excluding `.` and `..`.
    resource_name,
};

pub const max_resource_name_bytes = 100;
/// `Text.resource_name` as a JSON Schema pattern (no lookahead): ASCII
/// resource characters, excluding `.` and `..`.
pub const resource_name_pattern = "^(?:[.]*[A-Za-z0-9_-][A-Za-z0-9._-]*|[.]{3,})$";

/// Whether `value` is text that a key with rule `rule` takes.
pub fn fitsText(rule: Text, value: []const u8) bool {
    switch (rule) {
        .any => return true,
        .resource_name => {
            if (value.len == 0 or value.len > max_resource_name_bytes) return false;
            if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
            for (value) |byte| switch (byte) {
                'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
                else => return false,
            };
            return true;
        },
    }
}

/// The JSON value fx accepts for a key, as `fx config schema` describes it.
pub const Kind = enum {
    /// Anything. Only retired keys, which fx ignores, use it.
    any,
    boolean,
    integer,
    string,
    /// A string, or null for the default.
    string_or_null,
    /// An array of strings.
    strings,
    /// An object whose values are strings, such as `models`.
    string_map,
    /// An object of switches, named by `children`.
    switches,
    /// An object that fx checks with its own rules, such as `permission`.
    object,
    /// The `workspaces` map from a workspace path to its overrides.
    workspaces,
    /// The `shortcuts` object: each key is a chord, each value a command or a preset.
    shortcuts,
    /// A key fx refuses to load, so a file that has it fails.
    refused,
};

/// Sparse metadata present on a minority of keys, kept out-of-line so the
/// main table avoids ~100 bytes of zero padding per key in `__DATA_CONST,__const`.
const Extra = struct {
    /// Fixed child keys of an object setting, such as `status_line.context`.
    children: []const []const u8 = &.{},
    /// What each of `children` does, in the same order.
    child_descriptions: []const []const u8 = &.{},
    /// Child keys fx reads but no list, schema, or completion shows: the
    /// features that ship dark in `experiments.zig`.
    secret_children: []const []const u8 = &.{},
    /// Child keys fx no longer uses. Like a retired key, `fx doctor` stays
    /// quiet about one, and `fx config` treats it as unknown.
    retired_children: []const []const u8 = &.{},
    /// The strings fx accepts for a string key, or for each value of a string
    /// map, with a fixed set.
    values: []const []const u8 = &.{},
    /// Inclusive bounds of an integer key.
    minimum: ?i64 = null,
    maximum: ?i64 = null,
    /// The most items a `strings` key may hold.
    max_items: ?usize = null,
    /// The key that replaced an older form fx still reads but no longer writes.
    superseded_by: ?[]const u8 = null,
    /// The current name of a renamed setting. fx reads the older name
    /// forever, the current one wins any value both set, and every save of
    /// the settings store writes only the current one.
    renamed_to: ?[]const u8 = null,
    /// Fixed members of an `.object` setting whose values are bounded strings,
    /// such as `gateway_endpoint.base_url`.
    fields: []const Field = &.{},
    /// The names of `fields`, in the same order, for a "did you mean".
    field_names: []const []const u8 = &.{},
};

pub const Key = struct {
    name: []const u8,
    description: []const u8,
    extra: ?*const Extra = null,
    where: Where,
    kind: Kind,
    /// The rule a string key's text must follow, beyond being a string.
    text: Text = .any,
    /// An object whose keys are free-form, such as `models.codex`.
    map: bool = false,
    /// Read only inside a `workspaces` entry, never at the top of the file.
    workspace_only: bool = false,
    /// Read only at the top of the profile, never inside a `workspaces` entry.
    top_level_only: bool = false,

    pub fn fields(self: Key) []const Field {
        return if (self.extra) |e| e.fields else &.{};
    }

    fn fieldNames(self: Key) []const []const u8 {
        return if (self.extra) |e| e.field_names else &.{};
    }

    pub fn hasField(self: Key, name: []const u8) bool {
        for (self.fieldNames()) |field| {
            if (std.mem.eql(u8, field, name)) return true;
        }
        return false;
    }

    pub fn children(self: Key) []const []const u8 {
        return if (self.extra) |e| e.children else &.{};
    }

    pub fn childDescriptions(self: Key) []const []const u8 {
        return if (self.extra) |e| e.child_descriptions else &.{};
    }

    pub fn values(self: Key) []const []const u8 {
        return if (self.extra) |e| e.values else &.{};
    }

    pub fn minimum(self: Key) ?i64 {
        return if (self.extra) |e| e.minimum else null;
    }

    pub fn maximum(self: Key) ?i64 {
        return if (self.extra) |e| e.maximum else null;
    }

    pub fn maxItems(self: Key) ?usize {
        return if (self.extra) |e| e.max_items else null;
    }

    fn supersededBy(self: Key) ?[]const u8 {
        return if (self.extra) |e| e.superseded_by else null;
    }

    pub fn renamedTo(self: Key) ?[]const u8 {
        return if (self.extra) |e| e.renamed_to else null;
    }

    pub fn hasChild(self: Key, name: []const u8) bool {
        for (self.children()) |child| {
            if (std.mem.eql(u8, child, name)) return true;
        }
        return self.hasSecretChild(name);
    }

    pub fn hasSecretChild(self: Key, name: []const u8) bool {
        const extra = self.extra orelse return false;
        for (extra.secret_children) |child| {
            if (std.mem.eql(u8, child, name)) return true;
        }
        return false;
    }

    pub fn hasRetiredChild(self: Key, name: []const u8) bool {
        const extra = self.extra orelse return false;
        for (extra.retired_children) |child| {
            if (std.mem.eql(u8, child, name)) return true;
        }
        return false;
    }

    /// Whether editors should mark the key as old: retired, renamed, or
    /// superseded.
    pub fn deprecated(self: Key) bool {
        return self.where == .retired or self.renamedTo() != null or self.supersededBy() != null;
    }
};

/// A bounded string or the bearer source object.
pub const Field = struct {
    name: []const u8,
    description: []const u8,
    pattern: []const u8 = "",
    max_length: usize = 0,
    required: bool,
    kind: enum { text, bearer_auth } = .text,
};

const gateway_endpoint_fields = [_]Field{
    .{ .name = "base_url", .description = "Public or loopback AI Gateway address", .pattern = gateway_endpoint.base_url_pattern, .max_length = gateway_endpoint.max_base_url_bytes, .required = true },
    .{ .name = "key_file", .description = "Key filename in fx's folder", .pattern = gateway_endpoint.key_file_pattern, .max_length = gateway_endpoint.max_key_file_name_bytes, .required = false },
    .{ .name = "auth", .description = "Bearer token file in the active profile", .required = false, .kind = .bearer_auth },
};
const gateway_endpoint_field_names = [_][]const u8{ "base_url", "key_file", "auth" };

const sound_children = [_][]const u8{ "attention_required", "max", "turn_end" };
const sound_child_descriptions = [_][]const u8{
    "Play a sound when fx needs your attention",
    "Play extra interaction sounds when sound is on",
    "Play a sound when a turn finishes",
};
const status_line_children = [_][]const u8{ "context", "session", "workspace" };
const status_line_child_descriptions = [_][]const u8{
    "Show context usage in the footer",
    "Show the session title in the footer",
    "Show the workspace path and Git branch in the footer",
};
const experimental_children = [_][]const u8{ "hooks", "intercom", "monitor", "respond_style_short", "sandbox_execution", "workspace_capture" };
const experimental_child_descriptions = [_][]const u8{
    "Run hooks from hook files; fx runs only hooks you trust",
    "Intercom, still being built: link fx sessions on this computer so they can exchange messages; takes effect the next time fx starts",
    "Offer the monitor tool: the agent starts a command and its output arrives as messages",
    "Ask for shorter replies by adding \"simple\" to each request sent to the model",
    "Run shell commands in a Vercel Sandbox as rules in ~/.fx/sandbox/config.json say",
    "Record the repository's state at each turn's start and end in the session, for evals",
};
const experimental_secret_children = [_][]const u8{ "inline_tool_images", "child_cooperation", "remove_env_secrets", "provider_usage", "live_steering" };
const retired_description = "No longer used; fx ignores it";

pub fn isExperimentalOnlyKey(name: []const u8) bool {
    return std.mem.eql(u8, name, "env_allow") or
        std.mem.eql(u8, name, "experimental") or
        std.mem.eql(u8, name, "fast_talker") or
        std.mem.eql(u8, name, sandbox_project_key) or
        std.mem.eql(u8, name, sandbox_team_key);
}

const all_keys = [_]Key{
    .{ .name = "$schema", .where = .editor, .kind = .string, .top_level_only = true, .description = "The JSON Schema editors use to check this file" },
    .{ .name = "additional_directories", .where = .profile, .kind = .strings, .workspace_only = true, .description = "Directories added to this workspace; manage them with fx workspace" },
    .{ .name = "auto_compact_percent", .where = .profile, .kind = .integer, .extra = &.{ .minimum = 10, .maximum = 80 }, .description = "Start automatic compaction when the conversation fills this percentage of the input capacity that instructions and tools leave" },
    .{ .name = "auto_upgrade", .where = .profile, .kind = .boolean, .description = "Download and install updates in the background" },
    .{ .name = "cache_warming", .where = .profile, .kind = .boolean, .description = "Keep a waiting Claude conversation's prompt cache alive for up to 30 minutes" },
    .{ .name = "codex_model", .where = .profile, .kind = .string, .extra = &.{ .superseded_by = "models.codex" }, .description = "Older form of models.codex" },
    .{ .name = "collapse_tool_calls", .where = .profile, .kind = .boolean, .description = "Show a summary for each group of tool calls" },
    .{ .name = "context", .where = .project_safe, .kind = .boolean, .description = "Load project instructions such as AGENTS.md" },
    .{ .name = "context_limits", .where = .profile, .kind = .object, .map = true, .description = "Context limits by name, in bytes or off, as --context-limit takes them" },
    .{ .name = "credential_source", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "vercel_oidc_token", "ai_gateway_api_key", "fx_login", "stored_key", "chatgpt_subscription", "grok_subscription", "gemini_api_key", "google_subscription" } }, .description = "The saved credential fx uses; fx login sets it" },
    .{ .name = "disabledMcpjsonServers", .where = .profile, .kind = .strings, .workspace_only = true, .description = "Project MCP servers rejected in this workspace; manage them with fx mcp approve and reject" },
    .{ .name = "effort", .where = .profile, .kind = .string_or_null, .description = "Reasoning effort: auto or a name the model supports; null means auto" },
    .{ .name = "enableAllProjectMcpServers", .where = .profile, .kind = .boolean, .workspace_only = true, .description = "Approve every server in this workspace's .mcp.json (pinned in enabledMcpjsonServerHashes); servers added or changed later still need approval. Set it with /trust, and keep one server off with fx mcp reject" },
    .{ .name = "enabledMcpjsonServerHashes", .where = .profile, .kind = .string_map, .map = true, .workspace_only = true, .description = "SHA-256 fingerprints of approved project MCP servers in this workspace; managed by fx" },
    .{ .name = "enabledMcpjsonServers", .where = .profile, .kind = .strings, .workspace_only = true, .description = "Project MCP servers approved in this workspace; manage them with fx mcp approve and reject" },
    .{ .name = "env_allow", .where = .profile, .kind = .strings, .description = "Variables whose names look secret that the agent's commands still get when fx removes such variables" },
    // `experimental.google` turned the Google provider on before it shipped.
    .{ .name = "experimental", .where = .profile, .kind = .switches, .extra = if (experiment_build.included) &.{ .children = &experimental_children, .child_descriptions = &experimental_child_descriptions, .secret_children = &experimental_secret_children, .retired_children = &.{"google"} } else null, .description = "Unfinished features, off by default" },
    .{ .name = "fast_mode", .where = .profile, .kind = .boolean, .description = "Use faster inference when the model supports it" },
    .{ .name = "fast_mode_model_bound", .where = .profile, .kind = .boolean, .description = "Managed by fx alongside fast_mode" },
    .{ .name = "fast_talker", .where = .profile, .kind = .object, .map = true, .top_level_only = true, .description = "The model and effort that answer while fx works, for experimental live steering, by provider or connection, such as {\"codex\": {\"model\": \"<model id>\", \"effort\": \"low\"}}; unset uses the main model at its lowest effort" },
    .{ .name = "first_call_tool_choice", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "auto", "none" } }, .description = "Tool choice for the first request of a turn" },
    .{ .name = "gateway_endpoint", .where = .profile, .kind = .object, .top_level_only = true, .extra = &.{ .fields = &gateway_endpoint_fields, .field_names = &gateway_endpoint_field_names }, .description = "AI Gateway address and token file" },
    .{ .name = "grok_model", .where = .profile, .kind = .string, .extra = &.{ .superseded_by = "models.grok" }, .description = "Older form of models.grok" },
    .{ .name = "input_appearance", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "max_agent_steps", .where = .project_safe, .kind = .integer, .extra = &.{ .minimum = 0 }, .description = "Most agent steps per turn; 0 means no limit" },
    .{ .name = "max_tool_result_bytes", .where = .project_safe, .kind = .integer, .extra = &.{ .minimum = 1024 }, .description = "Tool output budget in model context, in bytes" },
    .{ .name = "maxxing_mode", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "message_background", .where = .profile, .kind = .boolean, .description = "Fill the background behind your sent messages" },
    .{ .name = "model", .where = .profile, .kind = .string, .extra = &.{ .superseded_by = "models.gateway" }, .description = "Older form of models.gateway" },
    .{ .name = "models", .where = .profile, .kind = .string_map, .map = true, .description = "The saved model for each provider or connection, such as {\"gateway\": \"<model id>\"}" },
    .{ .name = "notifications", .where = .profile, .kind = .switches, .extra = &.{ .children = &sound_children, .child_descriptions = &sound_child_descriptions, .renamed_to = "sound" }, .description = "Older name of sound" },
    .{ .name = "permission", .where = .profile, .kind = .object, .map = true, .description = "Permission rules; manage them with /permissions" },
    .{ .name = "permission_mode", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "ask", "auto", "full-access", "yolo" } }, .description = "How fx handles tool calls that need permission; yolo is an older name for full-access" },
    .{ .name = "prompt_history", .where = .profile, .kind = .switches, .extra = &.{ .children = &.{"enabled"}, .child_descriptions = &.{"Save prompts and slash commands for input history"} }, .description = "Input history" },
    .{ .name = "provider", .where = .profile, .kind = .string, .description = "The service for model requests: gateway, google, codex, grok, or a name under providers" },
    .{ .name = "provider_order", .where = .profile, .kind = .strings, .extra = &.{ .max_items = provider_order.max_entries }, .description = "Preferred AI Gateway providers, in order" },
    .{ .name = "provider_strict", .where = .profile, .kind = .boolean, .description = "Send AI Gateway model requests only to the providers in provider_order; web search backends are search engines, not providers, so it does not limit them" },
    .{ .name = "providers", .where = .profile, .kind = .object, .map = true, .top_level_only = true, .description = "Named custom model connections" },
    .{ .name = "review_model", .where = .profile, .kind = .string, .description = "The AI Gateway model that reviews actions in auto mode" },
    .{ .name = "rex_resume_rule", .where = .profile, .kind = .boolean, .description = "Add fx's resume command to Rex's config, so Rex reopens sessions after a restart" },
    .{ .name = "rex_session_rename", .where = .profile, .kind = .boolean, .description = "In a Rex tab, name the Rex session after the chat's title when Rex lets agents rename sessions" },
    .{ .name = "sandbox", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "sandbox_project", .where = .profile, .kind = .string, .text = .resource_name, .description = "Vercel project name the remote runner copies the repository into; unset uses fx-sandbox" },
    .{ .name = "sandbox_team", .where = .profile, .kind = .string, .text = .resource_name, .description = "Vercel team slug the remote runner copies the repository into; unset uses the Vercel CLI's current team" },
    .{ .name = "session_titles", .where = .profile, .kind = .boolean, .description = "Name each session from its first prompt" },
    .{ .name = "shortcuts", .where = .profile, .kind = .shortcuts, .map = true, .top_level_only = true, .description = "Personal key shortcuts: a key chord such as ctrl+1 or alt+m runs one fx command line, such as \"/fast\", or a saved model preset" },
    // Retired, but still read so that fx can explain the migration.
    .{ .name = "skill_match_fuzzy", .where = .profile, .kind = .refused, .description = "No longer supported; fx refuses a file that sets it, so remove it" },
    .{ .name = "skill_symlink_authorities", .where = .profile, .kind = .strings, .description = "Absolute directories that symlinked skills may resolve into" },
    .{ .name = "slash_menu_categories", .where = .profile, .kind = .boolean, .description = "Show command categories and skill sources in slash menu results" },
    .{ .name = "sound", .where = .profile, .kind = .switches, .extra = &.{ .children = &sound_children, .child_descriptions = &sound_child_descriptions }, .description = "Sounds" },
    .{ .name = "startup_scrollback", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "statusLine", .where = .profile, .kind = .switches, .extra = &.{ .children = &status_line_children, .child_descriptions = &status_line_child_descriptions, .renamed_to = "status_line" }, .description = "Older name of status_line" },
    .{ .name = "status_line", .where = .profile, .kind = .switches, .extra = &.{ .children = &status_line_children, .child_descriptions = &status_line_child_descriptions }, .description = "What the footer shows" },
    .{ .name = "theme", .where = .profile, .kind = .string, .description = "off for the terminal's own colors, fx for fx's own (the default), light, dark, a theme fx ships (see /theme), or the name of a theme file in ~/.fx/themes" },
    .{ .name = "tool_placement", .where = .profile, .kind = .string_map, .map = true, .extra = &.{ .values = &.{ "always", "on_demand", "direct", "toolbox" } }, .description = "When the agent gets each built-in tool: \"always\" puts the tool in every request, and \"on_demand\" lets the agent find it when it needs it (default: on_demand for install_skill" ++ (if (experiment_build.included) " and monitor" else "") ++ "; always for the rest)" },
    .{ .name = "trusted", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "ultrafast_mode", .where = .profile, .kind = .boolean, .description = "Request the higher-priced Ultrafast tier for an eligible AI Gateway model" },
    .{ .name = "update_channel", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "stable", "dev" } }, .description = "Release channel for updates" },
    .{ .name = "web_fetch_worker_model", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "workspaces", .where = .profile, .kind = .workspaces, .map = true, .top_level_only = true, .description = "Overrides for each workspace, by absolute path" },
    .{ .name = "yolo_acknowledged", .where = .profile, .kind = .boolean, .description = "Managed by fx after you first confirm full-access mode" },
};

fn keyCount(comptime include_experiments: bool) usize {
    if (include_experiments) return all_keys.len;
    var count: usize = 0;
    for (all_keys) |key| {
        if (!isExperimentalOnlyKey(key.name)) count += 1;
    }
    return count;
}

pub fn keysFor(comptime include_experiments: bool) [keyCount(include_experiments)]Key {
    @setEvalBranchQuota(10_000);
    if (include_experiments) return all_keys;
    var out: [keyCount(false)]Key = undefined;
    var count: usize = 0;
    for (all_keys) |key| {
        if (isExperimentalOnlyKey(key.name)) continue;
        out[count] = key;
        count += 1;
    }
    return out;
}

pub const keys = keysFor(experiment_build.included);

fn nameCount(comptime include_experiments: bool) usize {
    const list = keysFor(include_experiments);
    var count: usize = 0;
    for (list) |key| {
        if (key.where != .retired) count += 1;
    }
    return count;
}

fn namesFor(comptime include_experiments: bool) [nameCount(include_experiments)][]const u8 {
    const source = keysFor(include_experiments);
    var list: [nameCount(include_experiments)][]const u8 = undefined;
    var count: usize = 0;
    for (source) |key| {
        if (key.where == .retired) continue;
        list[count] = key.name;
        count += 1;
    }
    return list;
}

pub fn find(name: []const u8) ?Key {
    return findIn(&keys, name);
}

pub fn findIn(key_list: []const Key, name: []const u8) ?Key {
    for (key_list) |key| {
        if (std.mem.eql(u8, key.name, name)) return key;
    }
    return null;
}

/// True when a project `.fx.json` that sets `name` is ignored and the user
/// should be told: a known setting that only the profile may set.
pub fn ignoredInProject(name: []const u8) bool {
    const key = find(name) orelse return false;
    return key.where == .profile;
}

/// The older name fx still reads for the setting now called `current`, such
/// as `statusLine` for `status_line`, or null when it has none.
pub fn olderName(current: []const u8) ?[]const u8 {
    for (keys) |key| {
        const renamed_to = key.renamedTo() orelse continue;
        if (std.mem.eql(u8, renamed_to, current)) return key.name;
    }
    return null;
}

/// `path` under a renamed setting's current name, such as
/// `status_line.context` for `statusLine.context`. Any other path comes back
/// unchanged. The result is `path` or a string in the list.
pub fn currentPath(path: []const u8) []const u8 {
    inline for (keys) |key| {
        if (comptime key.renamedTo()) |current| {
            if (std.mem.eql(u8, path, key.name)) return current;
            inline for (comptime key.children()) |child| {
                if (std.mem.eql(u8, path, key.name ++ "." ++ child)) return current ++ "." ++ child;
            }
        }
    }
    return path;
}

pub const File = enum { profile, project };

/// Whether fx skips `value` under `child` of a group saved under its older
/// name, such as `context` in `statusLine`, when the current group doesn't set
/// that child: a switch fx knows that isn't true or false. An older group
/// never makes fx refuse the file, so fx ignores the value, `fx doctor` warns
/// about it, and the next save drops it. A child fx doesn't know is kept as
/// data. `key` is the renamed key or its current one; both have the same
/// children.
pub fn badOlderSwitch(key: Key, child: []const u8, value: std.json.Value) bool {
    return key.hasChild(child) and value != .bool;
}

pub const OlderName = struct {
    older: []const u8,
    current: []const u8,
    /// The older group's value, borrowed from the parsed settings.
    value: std.json.Value = .null,
    /// The current group when it is set beside the older one as an object, so
    /// its values win; borrowed from the parsed settings.
    shadow: ?std.json.ObjectMap = null,
    /// The workspace override holding it, borrowed from the parsed settings,
    /// or null at the top level.
    workspace: ?[]const u8 = null,

    pub fn both(self: OlderName) bool {
        return self.shadow != null;
    }
};

/// Lists the settings that `root` saves under an older name, at the top level
/// and inside each `workspaces` override. Only a profile `settings.json` is
/// checked: the settings store renames them at its next save, and fx never
/// writes a project `.fx.json`. Caller owns the returned slice; its strings
/// borrow from `root` and the list.
pub fn findOlderNames(alloc: Allocator, root: std.json.Value, file: File) ![]OlderName {
    var found: std.ArrayList(OlderName) = .empty;
    errdefer found.deinit(alloc);
    if (root != .object or file != .profile) return found.toOwnedSlice(alloc);
    try appendOlderNames(alloc, &found, root.object, null);
    if (root.object.get("workspaces")) |workspaces| {
        if (workspaces == .object) {
            var iterator = workspaces.object.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                try appendOlderNames(alloc, &found, entry.value_ptr.object, entry.key_ptr.*);
            }
        }
    }
    return found.toOwnedSlice(alloc);
}

fn appendOlderNames(alloc: Allocator, found: *std.ArrayList(OlderName), object: std.json.ObjectMap, workspace: ?[]const u8) !void {
    for (keys) |key| {
        const current = key.renamedTo() orelse continue;
        const value = object.get(key.name) orelse continue;
        // fx ignores a current group that isn't an object.
        const shadow: ?std.json.ObjectMap = if (object.get(current)) |group| (if (group == .object) group.object else null) else null;
        try found.append(alloc, .{ .older = key.name, .current = current, .value = value, .shadow = shadow, .workspace = workspace });
    }
}

pub const UnknownKey = struct {
    /// The key, borrowed from the parsed settings.
    name: []const u8,
    /// The object setting holding the key, such as `status_line`, or null at
    /// the top level.
    parent: ?[]const u8 = null,
    /// The workspace override holding the key, borrowed from the parsed
    /// settings, or null outside `workspaces`.
    workspace: ?[]const u8 = null,
    /// The known keys at the same level, for a "did you mean" suggestion.
    known: []const []const u8,
};

/// Lists the keys in `root` that fx doesn't know. A profile `settings.json`
/// is also checked inside each `workspaces` override. Values of the wrong
/// type are left to the settings parser. Caller owns the returned slice;
/// its strings borrow from `root`.
pub fn findUnknown(alloc: Allocator, root: std.json.Value, file: File) ![]UnknownKey {
    return findUnknownFor(alloc, root, file, experiment_build.included);
}

fn findUnknownFor(
    alloc: Allocator,
    root: std.json.Value,
    file: File,
    comptime include_experiments: bool,
) ![]UnknownKey {
    var found: std.ArrayList(UnknownKey) = .empty;
    errdefer found.deinit(alloc);
    if (root != .object) return found.toOwnedSlice(alloc);

    const key_list = comptime keysFor(include_experiments);
    const name_list = comptime namesFor(include_experiments);
    const quiet_dev_keys = !include_experiments and file == .profile;
    try appendUnknown(alloc, &found, root.object, null, &key_list, &name_list, quiet_dev_keys);
    if (file == .profile) {
        if (root.object.get("workspaces")) |workspaces| {
            if (workspaces == .object) {
                var iterator = workspaces.object.iterator();
                while (iterator.next()) |entry| {
                    if (entry.value_ptr.* != .object) continue;
                    try appendUnknown(alloc, &found, entry.value_ptr.object, entry.key_ptr.*, &key_list, &name_list, quiet_dev_keys);
                }
            }
        }
    }
    return found.toOwnedSlice(alloc);
}

fn appendUnknown(
    alloc: Allocator,
    found: *std.ArrayList(UnknownKey),
    object: std.json.ObjectMap,
    workspace: ?[]const u8,
    key_list: []const Key,
    name_list: []const []const u8,
    quiet_dev_keys: bool,
) !void {
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const name = entry.key_ptr.*;
        const key = findIn(key_list, name) orelse {
            if (quiet_dev_keys and isExperimentalOnlyKey(name)) continue;
            try found.append(alloc, .{ .name = name, .workspace = workspace, .known = name_list });
            continue;
        };
        if (key.fields().len > 0 and entry.value_ptr.* == .object) {
            var members = entry.value_ptr.object.iterator();
            while (members.next()) |member| {
                if (key.hasField(member.key_ptr.*)) continue;
                try found.append(alloc, .{
                    .name = member.key_ptr.*,
                    .parent = key.name,
                    .workspace = workspace,
                    .known = key.fieldNames(),
                });
            }
            continue;
        }
        if (key.children().len == 0 or entry.value_ptr.* != .object) continue;
        var children = entry.value_ptr.object.iterator();
        while (children.next()) |child| {
            if (key.hasChild(child.key_ptr.*) or key.hasRetiredChild(child.key_ptr.*)) continue;
            try found.append(alloc, .{
                .name = child.key_ptr.*,
                .parent = key.name,
                .workspace = workspace,
                .known = key.children(),
            });
        }
    }
}

pub const UnknownPart = struct {
    /// The part of the path that names no setting.
    name: []const u8,
    /// The setting holding it, such as `status_line`, or null at the top level.
    parent: ?[]const u8 = null,
    /// The known keys at the same level, for a "did you mean" suggestion.
    known: []const []const u8,
};

/// Null when a dotted `path` names a setting: a listed key, a fixed child
/// such as `status_line.context`, or any path into a map such as
/// `models.codex`. Otherwise the part that isn't known. Retired keys aren't
/// settings. Slices borrow from `path` and the list.
pub fn unknownPart(path: []const u8) ?UnknownPart {
    return unknownPartFor(path, experiment_build.included);
}

pub fn unknownPartFor(path: []const u8, comptime include_experiments: bool) ?UnknownPart {
    const key_list = comptime keysFor(include_experiments);
    const name_list = comptime namesFor(include_experiments);
    const dot = std.mem.findScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    const key = findIn(&key_list, head) orelse return .{ .name = head, .known = &name_list };
    if (key.where == .retired) return .{ .name = head, .known = &name_list };
    const at = dot orelse return null;
    if (key.map) return null;
    const rest = path[at + 1 ..];
    const parent = key.renamedTo() orelse key.name;
    if (key.children().len == 0) return .{ .name = rest, .parent = parent, .known = &.{} };
    if (std.mem.findScalar(u8, rest, '.') == null and key.hasChild(rest)) return null;
    return .{ .name = rest, .parent = parent, .known = key.children() };
}

test "every key says what it holds and what it does" {
    for (keys) |key| {
        errdefer std.debug.print("key {s}\n", .{key.name});
        try std.testing.expect(key.description.len > 0);
        try std.testing.expectEqual(key.children().len, key.childDescriptions().len);
        try std.testing.expectEqual(key.children().len > 0, key.kind == .switches);
        try std.testing.expectEqual(key.where == .retired, key.kind == .any);
        try std.testing.expect(!(key.workspace_only and key.top_level_only));
        if (key.values().len > 0) try std.testing.expect(key.kind == .string or key.kind == .string_map);
        if (key.minimum() != null or key.maximum() != null) try std.testing.expectEqual(Kind.integer, key.kind);
        if (key.maxItems() != null) try std.testing.expectEqual(Kind.strings, key.kind);
        if (key.fields().len > 0) try std.testing.expectEqual(Kind.object, key.kind);
        try std.testing.expectEqual(key.fields().len, key.fieldNames().len);
        for (key.fields(), key.fieldNames()) |field, name| try std.testing.expectEqualStrings(field.name, name);
        if (key.supersededBy()) |path| {
            const dot = std.mem.findScalar(u8, path, '.') orelse path.len;
            try std.testing.expect(find(path[0..dot]) != null);
        }
    }
}

test "renamed settings point to a current key with the same children" {
    var renamed: usize = 0;
    for (keys) |key| {
        const current = find(key.renamedTo() orelse continue).?;
        renamed += 1;
        try std.testing.expect(current.renamedTo() == null);
        try std.testing.expect(key.deprecated() and !current.deprecated());
        try std.testing.expectEqual(key.where, current.where);
        try std.testing.expectEqual(key.kind, current.kind);
        try std.testing.expectEqual(key.children().len, current.children().len);
        for (key.children()) |child| try std.testing.expect(current.hasChild(child));
        try std.testing.expectEqualStrings(key.name, olderName(current.name).?);
    }
    try std.testing.expectEqual(@as(usize, 2), renamed);
    try std.testing.expect(olderName("fast_mode") == null);
}

test "older names map to the current ones, in paths and in files" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { path: []const u8, expected: []const u8 }{
        .{ .path = "statusLine.context", .expected = "status_line.context" },
        .{ .path = "statusLine", .expected = "status_line" },
        .{ .path = "notifications.max", .expected = "sound.max" },
        .{ .path = "status_line.context", .expected = "status_line.context" },
        .{ .path = "statusLine.contxt", .expected = "statusLine.contxt" },
        .{ .path = "fast_mode", .expected = "fast_mode" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.expected, currentPath(case.path));
    // A mistyped child of an older name is reported under the current one.
    try std.testing.expectEqualStrings("status_line", unknownPart("statusLine.contxt").?.parent.?);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"statusLine":{"context":true},"status_line":{"context":false},"notifications":{"max":true},"sound":7,
        \\ "workspaces":{"/w":{"notifications":{},"sound":{}},"/x":{"sound":{}}}}
    , .{});
    defer parsed.deinit();
    const found = try findOlderNames(alloc, parsed.value, .profile);
    defer alloc.free(found);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    // `sound` isn't an object, so fx ignores it and uses `notifications` alone.
    try std.testing.expectEqualStrings("notifications", found[0].older);
    try std.testing.expectEqualStrings("sound", found[0].current);
    try std.testing.expect(!found[0].both() and found[0].workspace == null);
    try std.testing.expectEqualStrings("statusLine", found[1].older);
    try std.testing.expectEqualStrings("status_line", found[1].current);
    try std.testing.expect(found[1].both() and found[1].workspace == null);
    try std.testing.expect(found[1].value.object.get("context").?.bool);
    try std.testing.expectEqualStrings("notifications", found[2].older);
    try std.testing.expect(found[2].both());
    try std.testing.expectEqualStrings("/w", found[2].workspace.?);

    // fx never rewrites a project file, so its older names are not listed.
    const project = try findOlderNames(alloc, parsed.value, .project);
    defer alloc.free(project);
    try std.testing.expectEqual(@as(usize, 0), project.len);
}

test "an older group's switch is bad only when fx knows it and it isn't true or false" {
    const older = find("statusLine").?;
    try std.testing.expect(badOlderSwitch(older, "context", .{ .integer = 1 }));
    try std.testing.expect(badOlderSwitch(older, "session", .{ .string = "yes" }));
    try std.testing.expect(!badOlderSwitch(older, "context", .{ .bool = false }));
    try std.testing.expect(!badOlderSwitch(older, "future", .{ .integer = 1 }));
}

test "keys are unique and sorted so the list stays easy to scan" {
    for (keys[1..], 1..) |key, index| {
        try std.testing.expect(std.mem.order(u8, keys[index - 1].name, key.name) == .lt);
    }
}

test "project files ignore profile keys but not project-safe or retired ones" {
    try std.testing.expect(ignoredInProject("model"));
    try std.testing.expect(ignoredInProject("workspaces"));
    try std.testing.expect(ignoredInProject("enabledMcpjsonServers"));
    try std.testing.expect(ignoredInProject("enabledMcpjsonServerHashes"));
    try std.testing.expect(ignoredInProject("experimental"));
    try std.testing.expect(ignoredInProject("shortcuts"));
    try std.testing.expect(!ignoredInProject("max_agent_steps"));
    try std.testing.expect(ignoredInProject("provider_order"));
    try std.testing.expect(ignoredInProject("provider_strict"));
    try std.testing.expect(!ignoredInProject("maxxing_mode"));
    try std.testing.expect(!ignoredInProject("not_a_setting"));
}

test "unknown keys are found at the top level, in fixed objects, and in workspace overrides" {
    const alloc = std.testing.allocator;
    const text =
        \\{"fast_mdoe":true,"model":"m","maxxing_mode":1,"sandbox":"os",
        \\ "statusLine":{"context":true,"contxt":false},
        \\ "notifications":"off",
        \\ "models":{"anything":"m"},
        \\ "workspaces":{"/w":{"effort":"high","efort":"low","statusLine":{"sesion":true}},"/bad":3}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();

    const unknown = try findUnknown(alloc, parsed.value, .profile);
    defer alloc.free(unknown);
    try std.testing.expectEqual(@as(usize, 4), unknown.len);

    try std.testing.expectEqualStrings("fast_mdoe", unknown[0].name);
    try std.testing.expect(unknown[0].parent == null and unknown[0].workspace == null);
    try std.testing.expectEqual(liveKeyCount(), unknown[0].known.len);

    // An older name is a known setting, so only a mistyped child is reported.
    try std.testing.expectEqualStrings("contxt", unknown[1].name);
    try std.testing.expectEqualStrings("statusLine", unknown[1].parent.?);
    try std.testing.expectEqual(@as(usize, 3), unknown[1].known.len);

    try std.testing.expectEqualStrings("efort", unknown[2].name);
    try std.testing.expectEqualStrings("/w", unknown[2].workspace.?);

    try std.testing.expectEqualStrings("sesion", unknown[3].name);
    try std.testing.expectEqualStrings("statusLine", unknown[3].parent.?);
    try std.testing.expectEqualStrings("/w", unknown[3].workspace.?);
}

test "a trusted flag that older dev builds saved in a workspace entry is not reported" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        \\{"workspaces":{"/w":{"trusted":true,"efort":"low"}}}
    ,
        .{},
    );
    defer parsed.deinit();

    const unknown = try findUnknown(alloc, parsed.value, .profile);
    defer alloc.free(unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try std.testing.expectEqualStrings("efort", unknown[0].name);
    try std.testing.expectEqualStrings("/w", unknown[0].workspace.?);
    try std.testing.expect(unknownPart("trusted") != null);
}

test "a project file is checked at its top level only" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        \\{"max_agent_step":5,"model":"m","workspaces":{"/w":{"efort":"low"}}}
    ,
        .{},
    );
    defer parsed.deinit();

    const unknown = try findUnknown(alloc, parsed.value, .project);
    defer alloc.free(unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try std.testing.expectEqualStrings("max_agent_step", unknown[0].name);
}

test "dotted paths name listed keys, fixed children, and paths into maps" {
    for ([_][]const u8{ "fast_mode", "status_line", "status_line.context", "statusLine.context", "notifications.max", "models", "models.codex", "providers.local.base_url" }) |path| {
        try std.testing.expect(unknownPart(path) == null);
    }

    const top = unknownPart("fast_mdoe").?;
    try std.testing.expectEqualStrings("fast_mdoe", top.name);
    try std.testing.expect(top.parent == null and top.known.len == liveKeyCount());

    const child = unknownPart("status_line.contxt").?;
    try std.testing.expectEqualStrings("contxt", child.name);
    try std.testing.expectEqualStrings("status_line", child.parent.?);
    try std.testing.expectEqual(@as(usize, 3), child.known.len);

    const under_value = unknownPart("fast_mode.on").?;
    try std.testing.expectEqualStrings("on", under_value.name);
    try std.testing.expectEqual(@as(usize, 0), under_value.known.len);

    try std.testing.expect(unknownPart("statusLine.context.x") != null);
    try std.testing.expect(unknownPart("maxxing_mode") != null);
}

test "secret experiments are known settings that no list of children names" {
    try std.testing.expect(unknownPart("experimental.inline_tool_images") == null);
    // `google` is retired: not a setting, but quiet in a file.
    try std.testing.expect(unknownPart("experimental.google") != null);
    const experimental = find("experimental").?;
    try std.testing.expect(experimental.hasChild("inline_tool_images") and !experimental.hasChild("google"));
    for (experimental.children()) |child| {
        try std.testing.expect(!experimental.hasSecretChild(child));
    }

    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"experimental":{"inline_tool_images":true,"google":true,"inline_tool_imags":true}}
    , .{});
    defer parsed.deinit();
    const unknown = try findUnknown(alloc, parsed.value, .profile);
    defer alloc.free(unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try std.testing.expectEqualStrings("inline_tool_imags", unknown[0].name);
    for (unknown[0].known) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "inline_tool_images") and !std.mem.eql(u8, name, "google"));
    }
}

test "a non-object file has no unknown keys" {
    const unknown = try findUnknown(std.testing.allocator, .{ .integer = 3 }, .profile);
    defer std.testing.allocator.free(unknown);
    try std.testing.expectEqual(@as(usize, 0), unknown.len);
}

/// The keys a did-you-mean suggestion may name: every key but the retired ones.
fn liveKeyCount() usize {
    var count: usize = 0;
    for (keys) |key| {
        if (key.where != .retired) count += 1;
    }
    return count;
}

test "a retired key is never a did-you-mean suggestion" {
    for (comptime namesFor(experiment_build.included)) |name| {
        try std.testing.expect(find(name).?.where != .retired);
    }
    const typo = unknownPart("sandbax").?;
    for (typo.known) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "sandbox"));
    }
    const retired = unknownPart("sandbox").?;
    try std.testing.expect(retired.parent == null);
    for (retired.known) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "sandbox"));
    }
}

test "sandbox names are profile settings that take a Vercel name" {
    for ([_][]const u8{ "sandbox_team", "sandbox_project" }) |name| {
        const key = find(name).?;
        try std.testing.expectEqual(Where.profile, key.where);
        try std.testing.expectEqual(Kind.string, key.kind);
        try std.testing.expectEqual(Text.resource_name, key.text);
        try std.testing.expect(ignoredInProject(name));
    }
    try std.testing.expectEqual(Text.any, find("theme").?.text);
}

test "a resource name is 1 to 100 bytes of letters, digits, dash, underscore, and dot" {
    try std.testing.expect(fitsText(.resource_name, "acme"));
    try std.testing.expect(fitsText(.resource_name, "fx-sandbox"));
    try std.testing.expect(fitsText(.resource_name, "Team.Name_2"));
    const longest = @as([100]u8, @splat('a'));
    try std.testing.expect(fitsText(.resource_name, &longest));
    const too_long = @as([101]u8, @splat('a'));
    try std.testing.expect(!fitsText(.resource_name, &too_long));
    for ([_][]const u8{ "", ".", "..", "a b", "a/b", "a;b", "a$b", "../x", "caf\u{e9}", "a\n" }) |bad| {
        try std.testing.expect(!fitsText(.resource_name, bad));
    }
    for ([_][]const u8{ "a.b", ".a", "..." }) |good| {
        try std.testing.expect(fitsText(.resource_name, good));
    }
    try std.testing.expectEqualStrings("^(?:[.]*[A-Za-z0-9_-][A-Za-z0-9._-]*|[.]{3,})$", resource_name_pattern);
    try std.testing.expect(fitsText(.any, ""));
    try std.testing.expect(fitsText(.any, "anything at all"));
}

// This file imports only std, so the description spells the providers out;
// the test keeps it in the catalog's order.
test "the provider description names the providers in catalog order" {
    const provider_catalog = @import("../auth/provider_catalog.zig");
    for (keys) |key| {
        if (!std.mem.eql(u8, key.name, "provider")) continue;
        try std.testing.expect(std.mem.find(u8, key.description, provider_catalog.provider_name_list) != null);
        return;
    }
    return error.TestUnexpectedResult;
}

test "a mistyped gateway_endpoint member is reported like an unknown key" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"gateway_endpoint":{"base_url":"http://127.0.0.1:8787","keyfile":"a.key"}}
    , .{});
    defer parsed.deinit();
    const unknown = try findUnknown(alloc, parsed.value, .profile);
    defer alloc.free(unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try std.testing.expectEqualStrings("keyfile", unknown[0].name);
    try std.testing.expectEqualStrings("gateway_endpoint", unknown[0].parent.?);
    try std.testing.expectEqual(@as(usize, 3), unknown[0].known.len);
    try std.testing.expectEqualStrings("base_url", unknown[0].known[0]);
    try std.testing.expectEqualStrings("key_file", unknown[0].known[1]);
    try std.testing.expectEqualStrings("auth", unknown[0].known[2]);
}

test "the gateway_endpoint members publish the parser's patterns and bounds" {
    try std.testing.expectEqualStrings(gateway_endpoint.base_url_pattern, gateway_endpoint_fields[0].pattern);
    try std.testing.expectEqual(@as(usize, gateway_endpoint.max_base_url_bytes), gateway_endpoint_fields[0].max_length);
    try std.testing.expectEqualStrings(gateway_endpoint.key_file_pattern, gateway_endpoint_fields[1].pattern);
    try std.testing.expectEqual(@as(usize, gateway_endpoint.max_key_file_name_bytes), gateway_endpoint_fields[1].max_length);
}

test "tool_placement says always and on_demand in plain words, and lists the older words only as values" {
    const key = find("tool_placement").?;
    try std.testing.expect(std.mem.find(u8, key.description, "toolbox") == null);
    try std.testing.expect(std.mem.find(u8, key.description, "direct") == null);
    try std.testing.expect(std.mem.find(u8, key.description, "\"always\" puts the tool in every request") != null);
    try std.testing.expect(std.mem.find(u8, key.description, "\"on_demand\" lets the agent find it when it needs it") != null);
    try std.testing.expectEqualStrings("always", key.values()[0]);
    try std.testing.expectEqualStrings("on_demand", key.values()[1]);
}

test "stable keys omit experimental and experimental-only secondary settings and stay sorted" {
    const stable_keys = comptime keysFor(false);
    const stable_names = comptime namesFor(false);
    for ([_][]const u8{ "experimental", "env_allow", "sandbox_team", "sandbox_project" }) |hidden| {
        try std.testing.expect(findIn(&stable_keys, hidden) == null);
        try std.testing.expect(unknownPartFor(hidden, false) != null);
        for (stable_names) |name| {
            try std.testing.expect(!std.mem.eql(u8, name, hidden));
        }
    }
    for ([_][]const u8{ "experimental.hooks", "experimental.inline_tool_images", "experimental.sandbox_execution", "experimental.remove_env_secrets" }) |dotted| {
        const part = unknownPartFor(dotted, false).?;
        try std.testing.expectEqualStrings("experimental", part.name);
        try std.testing.expect(part.parent == null);
    }
    for (stable_keys[1..], 1..) |key, index| {
        try std.testing.expect(std.mem.order(u8, stable_keys[index - 1].name, key.name) == .lt);
    }
}

test "stable findUnknown stays quiet about dev-only profile keys but reports them in project files" {
    const alloc = std.testing.allocator;
    var profile = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"experimental":{"inline_tool_images":true},"env_allow":["GH_TOKEN"],"sandbox_team":"acme","sandbox_project":"web","fast_mdoe":true}
    , .{});
    defer profile.deinit();
    const profile_unknown = try findUnknownFor(alloc, profile.value, .profile, false);
    defer alloc.free(profile_unknown);
    try std.testing.expectEqual(@as(usize, 1), profile_unknown.len);
    try std.testing.expectEqualStrings("fast_mdoe", profile_unknown[0].name);

    var project = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"experimental":{"inline_tool_images":true},"env_allow":["GH_TOKEN"]}
    , .{});
    defer project.deinit();
    const project_unknown = try findUnknownFor(alloc, project.value, .project, false);
    defer alloc.free(project_unknown);
    try std.testing.expectEqual(@as(usize, 2), project_unknown.len);
}
