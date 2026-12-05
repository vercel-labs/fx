//! The settings fx knows, like the kernel's sysctl table: every key it reads
//! from the profile `settings.json`, a workspace override inside it, or a
//! project `.fx.json`. Startup ignores keys missing from this list; `fx doctor`
//! reports them.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const sandbox_team_key = "sandbox_team";
pub const sandbox_project_key = "sandbox_project";

pub const Where = enum {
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
pub const Text = enum {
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

const Span = struct {
    off: u16 = null_offset,
    len: u16 = 0,

    const null_offset: u16 = std.math.maxInt(u16);

    fn slice(self: Span) []const u8 {
        if (self.len == 0) return "";
        return packed_data.blob[self.off..][0..self.len];
    }

    fn optional(self: Span) ?[]const u8 {
        if (self.off == null_offset) return null;
        return self.slice();
    }
};

pub const WordIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *WordIter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len = self.bytes[self.offset];
        self.offset += 1;
        const word = self.bytes[self.offset..][0..len];
        self.offset += len;
        return word;
    }

    pub fn count(self: WordIter) usize {
        var iter = self;
        var n: usize = 0;
        while (iter.next() != null) n += 1;
        return n;
    }

    pub fn first(self: WordIter) ?[]const u8 {
        var iter = self;
        return iter.next();
    }
};

pub const LineIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *LineIter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len: usize = @as(usize, self.bytes[self.offset]) | (@as(usize, self.bytes[self.offset + 1]) << 8);
        self.offset += 2;
        const line = self.bytes[self.offset..][0..len];
        self.offset += len;
        return line;
    }

    pub fn count(self: LineIter) usize {
        var iter = self;
        var n: usize = 0;
        while (iter.next() != null) n += 1;
        return n;
    }
};

pub fn packWords(comptime words: []const []const u8) []const u8 {
    if (words.len == 0) return "";
    const Storage = comptime blk: {
        var total: usize = 0;
        for (words) |w| {
            if (w.len > std.math.maxInt(u8)) @compileError("packed setting word exceeds u8");
            total += 1 + w.len;
        }
        var buf: [total]u8 = undefined;
        var pos: usize = 0;
        for (words) |w| {
            buf[pos] = @intCast(w.len);
            pos += 1;
            @memcpy(buf[pos..][0..w.len], w);
            pos += w.len;
        }
        const final = buf;
        break :blk struct {
            const bytes = final;
        };
    };
    return &Storage.bytes;
}

/// Comptime-only declarative metadata for a setting key, packed into
/// `packed_data` with zero pointers in `__DATA_CONST,__const`.
const ExtraSpec = struct {
    children: []const []const u8 = &.{},
    child_descriptions: []const []const u8 = &.{},
    secret_children: []const []const u8 = &.{},
    values: []const []const u8 = &.{},
    minimum: ?i64 = null,
    maximum: ?i64 = null,
    max_items: ?usize = null,
    superseded_by: ?[]const u8 = null,
};

const KeySpec = struct {
    name: []const u8,
    description: []const u8,
    extra: ?*const ExtraSpec = null,
    where: Where,
    kind: Kind,
    text: Text = .any,
    map: bool = false,
    workspace_only: bool = false,
    top_level_only: bool = false,
};

const PackedExtra = struct {
    children: Span = .{ .off = 0, .len = 0 },
    child_descriptions: Span = .{ .off = 0, .len = 0 },
    secret_children: Span = .{ .off = 0, .len = 0 },
    values: Span = .{ .off = 0, .len = 0 },
    superseded_by: Span = .{},
    minimum: i64 = 0,
    maximum: i64 = 0,
    max_items: u32 = 0,
    has_minimum: bool = false,
    has_maximum: bool = false,
    has_max_items: bool = false,
};

const no_extra: u8 = std.math.maxInt(u8);

pub const Key = struct {
    name_span: Span,
    description_span: Span,
    extra_index: u8 = no_extra,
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

    pub fn name(self: Key) []const u8 {
        return self.name_span.slice();
    }

    pub fn description(self: Key) []const u8 {
        return self.description_span.slice();
    }

    fn extra(self: Key) ?PackedExtra {
        if (self.extra_index == no_extra) return null;
        return packed_data.extras[self.extra_index];
    }

    pub fn childrenBytes(self: Key) []const u8 {
        return if (self.extra()) |e| e.children.slice() else "";
    }

    pub fn children(self: Key) WordIter {
        return .{ .bytes = self.childrenBytes() };
    }

    pub fn childDescriptions(self: Key) LineIter {
        return .{ .bytes = if (self.extra()) |e| e.child_descriptions.slice() else "" };
    }

    pub fn values(self: Key) WordIter {
        return .{ .bytes = if (self.extra()) |e| e.values.slice() else "" };
    }

    pub fn minimum(self: Key) ?i64 {
        const e = self.extra() orelse return null;
        return if (e.has_minimum) e.minimum else null;
    }

    pub fn maximum(self: Key) ?i64 {
        const e = self.extra() orelse return null;
        return if (e.has_maximum) e.maximum else null;
    }

    pub fn maxItems(self: Key) ?usize {
        const e = self.extra() orelse return null;
        return if (e.has_max_items) e.max_items else null;
    }

    fn supersededBy(self: Key) ?[]const u8 {
        const e = self.extra() orelse return null;
        return e.superseded_by.optional();
    }

    pub fn hasChild(self: Key, target: []const u8) bool {
        var iter = self.children();
        while (iter.next()) |child| {
            if (std.mem.eql(u8, child, target)) return true;
        }
        return self.hasSecretChild(target);
    }

    pub fn hasSecretChild(self: Key, target: []const u8) bool {
        const e = self.extra() orelse return false;
        var iter: WordIter = .{ .bytes = e.secret_children.slice() };
        while (iter.next()) |child| {
            if (std.mem.eql(u8, child, target)) return true;
        }
        return false;
    }

    pub fn secretChildCount(self: Key) usize {
        const e = self.extra() orelse return 0;
        return (WordIter{ .bytes = e.secret_children.slice() }).count();
    }

    /// Whether editors should mark the key as old: retired or superseded.
    pub fn deprecated(self: Key) bool {
        return self.where == .retired or self.supersededBy() != null;
    }
};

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
const experimental_children = [_][]const u8{ "hooks", "monitor", "sandbox_execution", "workspace_capture" };
const experimental_child_descriptions = [_][]const u8{
    "Run hooks from hook files; fx runs only hooks you trust",
    "Offer the monitor tool: the agent starts a command and its output arrives as messages",
    "Run shell commands in a Vercel Sandbox as rules in ~/.fx/sandbox/config.json say",
    "Record the repository's state at each turn's start and end in the session, for evals",
};
const retired_description = "No longer used; fx ignores it";

const key_specs = [_]KeySpec{
    .{ .name = "$schema", .where = .editor, .kind = .string, .top_level_only = true, .description = "The JSON Schema editors use to check this file" },
    .{ .name = "additional_directories", .where = .profile, .kind = .strings, .workspace_only = true, .description = "Directories added to this workspace; manage them with fx workspace" },
    .{ .name = "auto_compact_percent", .where = .profile, .kind = .integer, .extra = &.{ .minimum = 10, .maximum = 80 }, .description = "Start automatic compaction at this percentage of usable input capacity" },
    .{ .name = "auto_upgrade", .where = .profile, .kind = .boolean, .description = "Download and install updates in the background" },
    .{ .name = "cache_warming", .where = .profile, .kind = .boolean, .description = "Keep a waiting Claude conversation's prompt cache alive for up to 30 minutes" },
    .{ .name = "codex_model", .where = .profile, .kind = .string, .extra = &.{ .superseded_by = "models.codex" }, .description = "Older form of models.codex" },
    .{ .name = "collapse_tool_calls", .where = .profile, .kind = .boolean, .description = "Show a summary for each group of tool calls" },
    .{ .name = "context", .where = .project_safe, .kind = .boolean, .description = "Load project instructions such as AGENTS.md" },
    .{ .name = "context_limits", .where = .profile, .kind = .object, .map = true, .description = "Context limits by name, in bytes or off, as --context-limit takes them" },
    .{ .name = "credential_source", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "vercel_oidc_token", "ai_gateway_api_key", "fx_login", "stored_key", "chatgpt_subscription", "grok_subscription", "gemini_api_key", "google_subscription" } }, .description = "The saved credential fx uses; fx login sets it" },
    .{ .name = "disabledMcpjsonServers", .where = .profile, .kind = .strings, .workspace_only = true, .description = "Project MCP servers rejected in this workspace; manage them with fx mcp approve and reject" },
    .{ .name = "effort", .where = .profile, .kind = .string_or_null, .description = "Reasoning effort: auto or a name the model supports; null means auto" },
    .{ .name = "enableAllProjectMcpServers", .where = .profile, .kind = .boolean, .workspace_only = true, .description = "Approve every server in this workspace's .mcp.json, also ones added later; set it with /trust, and keep one server off with fx mcp reject" },
    .{ .name = "enabledMcpjsonServers", .where = .profile, .kind = .strings, .workspace_only = true, .description = "Project MCP servers approved in this workspace; manage them with fx mcp approve and reject" },
    .{ .name = "experimental", .where = .profile, .kind = .switches, .extra = &.{ .children = &experimental_children, .child_descriptions = &experimental_child_descriptions, .secret_children = &.{ "google", "mods" } }, .description = "Unfinished features, off by default" },
    .{ .name = "fast_mode", .where = .profile, .kind = .boolean, .description = "Use faster inference when the model supports it" },
    .{ .name = "fast_mode_model_bound", .where = .profile, .kind = .boolean, .description = "Managed by fx alongside fast_mode" },
    .{ .name = "first_call_tool_choice", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "auto", "none" } }, .description = "Tool choice for the first request of a turn" },
    .{ .name = "grok_model", .where = .profile, .kind = .string, .extra = &.{ .superseded_by = "models.grok" }, .description = "Older form of models.grok" },
    .{ .name = "input_appearance", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "max_agent_steps", .where = .project_safe, .kind = .integer, .extra = &.{ .minimum = 0 }, .description = "Most agent steps per turn; 0 means no limit" },
    .{ .name = "max_tool_result_bytes", .where = .project_safe, .kind = .integer, .extra = &.{ .minimum = 1024 }, .description = "Tool output budget in model context, in bytes" },
    .{ .name = "maxxing_mode", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "message_background", .where = .profile, .kind = .boolean, .description = "Fill the background behind your sent messages" },
    .{ .name = "model", .where = .profile, .kind = .string, .extra = &.{ .superseded_by = "models.gateway" }, .description = "Older form of models.gateway" },
    .{ .name = "models", .where = .profile, .kind = .string_map, .map = true, .description = "The saved model for each provider or connection, such as {\"gateway\": \"<model id>\"}" },
    .{ .name = "permission", .where = .profile, .kind = .object, .map = true, .description = "Permission rules; manage them with /permissions" },
    .{ .name = "permission_mode", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "ask", "auto", "full-access", "yolo" } }, .description = "How fx handles tool calls that need permission; yolo is an older name for full-access" },
    .{ .name = "prompt_history", .where = .profile, .kind = .switches, .extra = &.{ .children = &.{"enabled"}, .child_descriptions = &.{"Save prompts and slash commands for input history"} }, .description = "Input history" },
    .{ .name = "provider", .where = .profile, .kind = .string, .description = "The service for model requests: gateway, google, codex, grok, or a name under providers" },
    .{ .name = "provider_order", .where = .project_safe, .kind = .strings, .extra = &.{ .max_items = 8 }, .description = "Preferred AI Gateway providers, in order" },
    .{ .name = "provider_strict", .where = .project_safe, .kind = .boolean, .description = "Send AI Gateway requests only to the providers in provider_order" },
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
    .{ .name = "status_line", .where = .profile, .kind = .switches, .extra = &.{ .children = &status_line_children, .child_descriptions = &status_line_child_descriptions }, .description = "What the footer shows" },
    .{ .name = "theme", .where = .profile, .kind = .string, .description = "off for the terminal's own colors, fx for fx's own (the default), light, dark, a theme fx ships (see /theme), or the name of a theme file in ~/.fx/themes or an enabled mod" },
    .{ .name = "tool_placement", .where = .profile, .kind = .string_map, .map = true, .extra = &.{ .values = &.{ "direct", "toolbox" } }, .description = "Where each built-in tool is offered: \"direct\" sends it with the tools, \"toolbox\" lists it in the toolbox menu" },
    .{ .name = "trusted", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "ultrafast_mode", .where = .profile, .kind = .boolean, .description = "Request the higher-priced Ultrafast tier for an eligible AI Gateway model" },
    .{ .name = "update_channel", .where = .profile, .kind = .string, .extra = &.{ .values = &.{ "stable", "dev" } }, .description = "Release channel for updates" },
    .{ .name = "web_fetch_worker_model", .where = .retired, .kind = .any, .description = retired_description },
    .{ .name = "workspaces", .where = .profile, .kind = .workspaces, .map = true, .top_level_only = true, .description = "Overrides for each workspace, by absolute path" },
    .{ .name = "yolo_acknowledged", .where = .profile, .kind = .boolean, .description = "Managed by fx after you first confirm full-access mode" },
};

const packed_data = blk: {
    @setEvalBranchQuota(2_000_000);
    var raw_bytes: usize = 0;
    var extra_count: usize = 0;
    for (key_specs) |spec| {
        raw_bytes += spec.name.len + spec.description.len;
        if (spec.extra) |e| {
            extra_count += 1;
            for (e.children) |w| raw_bytes += 1 + w.len;
            for (e.child_descriptions) |l| raw_bytes += 2 + l.len;
            for (e.secret_children) |w| raw_bytes += 1 + w.len;
            for (e.values) |w| raw_bytes += 1 + w.len;
            if (e.superseded_by) |s| raw_bytes += s.len;
        }
    }
    var names_bytes: usize = 0;
    for (key_specs) |spec| names_bytes += 1 + spec.name.len;

    const helper = struct {
        fn intern(buf: []u8, len: *usize, bytes: []const u8) Span {
            if (bytes.len == 0) return .{ .off = 0, .len = 0 };
            if (std.mem.find(u8, buf[0..len.*], bytes)) |existing| {
                return .{ .off = @intCast(existing), .len = @intCast(bytes.len) };
            }
            const off = len.*;
            if (off + bytes.len >= Span.null_offset) @compileError("settings_keys pool exceeds u16");
            @memcpy(buf[off..][0..bytes.len], bytes);
            len.* = off + bytes.len;
            return .{ .off = @intCast(off), .len = @intCast(bytes.len) };
        }

        fn internWords(buf: []u8, len: *usize, words: []const []const u8) Span {
            if (words.len == 0) return .{ .off = 0, .len = 0 };
            var tmp: [2048]u8 = undefined;
            var pos: usize = 0;
            for (words) |w| {
                if (w.len > std.math.maxInt(u8)) @compileError("setting word exceeds u8");
                tmp[pos] = @intCast(w.len);
                pos += 1;
                @memcpy(tmp[pos..][0..w.len], w);
                pos += w.len;
            }
            return intern(buf, len, tmp[0..pos]);
        }

        fn internLines(buf: []u8, len: *usize, lines: []const []const u8) Span {
            if (lines.len == 0) return .{ .off = 0, .len = 0 };
            var tmp: [4096]u8 = undefined;
            var pos: usize = 0;
            for (lines) |l| {
                if (l.len > std.math.maxInt(u16)) @compileError("setting line exceeds u16");
                tmp[pos] = @intCast(l.len & 0xff);
                tmp[pos + 1] = @intCast((l.len >> 8) & 0xff);
                pos += 2;
                @memcpy(tmp[pos..][0..l.len], l);
                pos += l.len;
            }
            return intern(buf, len, tmp[0..pos]);
        }
    };

    var blob_buf: [raw_bytes]u8 = undefined;
    var blob_len: usize = 0;
    var key_arr: [key_specs.len]Key = undefined;
    var extra_arr: [extra_count]PackedExtra = undefined;
    var extra_idx: usize = 0;

    // Intern every key name first so `find()` stays inside one contiguous hot block
    // instead of paging through descriptions and child help strings.
    var name_spans: [key_specs.len]Span = undefined;
    for (key_specs, 0..) |spec, i| {
        if (i > 0 and std.mem.order(u8, key_specs[i - 1].name, spec.name) != .lt) {
            @compileError("settings_keys.key_specs must stay strictly sorted for binary search");
        }
        name_spans[i] = helper.intern(&blob_buf, &blob_len, spec.name);
    }

    for (key_specs, 0..) |spec, i| {
        const idx: u8 = if (spec.extra) |e| eblk: {
            const cur = extra_idx;
            extra_idx += 1;
            extra_arr[cur] = .{
                .children = helper.internWords(&blob_buf, &blob_len, e.children),
                .child_descriptions = helper.internLines(&blob_buf, &blob_len, e.child_descriptions),
                .secret_children = helper.internWords(&blob_buf, &blob_len, e.secret_children),
                .values = helper.internWords(&blob_buf, &blob_len, e.values),
                .superseded_by = if (e.superseded_by) |s| helper.intern(&blob_buf, &blob_len, s) else .{},
                .minimum = e.minimum orelse 0,
                .maximum = e.maximum orelse 0,
                .max_items = if (e.max_items) |m| @intCast(m) else 0,
                .has_minimum = e.minimum != null,
                .has_maximum = e.maximum != null,
                .has_max_items = e.max_items != null,
            };
            break :eblk @intCast(cur);
        } else no_extra;

        key_arr[i] = .{
            .name_span = name_spans[i],
            .description_span = helper.intern(&blob_buf, &blob_len, spec.description),
            .extra_index = idx,
            .where = spec.where,
            .kind = spec.kind,
            .text = spec.text,
            .map = spec.map,
            .workspace_only = spec.workspace_only,
            .top_level_only = spec.top_level_only,
        };
    }

    var names_buf: [names_bytes]u8 = undefined;
    var names_pos: usize = 0;
    for (key_specs) |spec| {
        names_buf[names_pos] = @intCast(spec.name.len);
        names_pos += 1;
        @memcpy(names_buf[names_pos..][0..spec.name.len], spec.name);
        names_pos += spec.name.len;
    }

    const final_blob = blob_buf[0..blob_len].*;
    const final_keys = key_arr;
    const final_extras = extra_arr;
    const final_names = names_buf;
    break :blk struct {
        const blob = final_blob;
        const keys = final_keys;
        const extras = final_extras;
        const names = final_names;
    };
};

pub const keys = packed_data.keys;
const packed_names: []const u8 = &packed_data.names;

pub fn find(target: []const u8) ?Key {
    var lo: usize = 0;
    var hi: usize = keys.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const key = keys[mid];
        switch (std.mem.order(u8, key.name(), target)) {
            .eq => return key,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

/// True when a project `.fx.json` that sets `target` is ignored and the user
/// should be told: a known setting that only the profile may set.
pub fn ignoredInProject(target: []const u8) bool {
    const key = find(target) orelse return false;
    return key.where == .profile;
}

pub const File = enum { profile, project };

pub const UnknownKey = struct {
    /// The key, borrowed from the parsed settings.
    name: []const u8,
    /// The object setting holding the key, such as `status_line`, or null at
    /// the top level.
    parent: ?[]const u8 = null,
    /// The workspace override holding the key, borrowed from the parsed
    /// settings, or null outside `workspaces`.
    workspace: ?[]const u8 = null,
    /// Length-prefixed packed known keys at the same level, for a "did you mean" suggestion.
    known: []const u8,
};

/// Lists the keys in `root` that fx doesn't know. A profile `settings.json`
/// is also checked inside each `workspaces` override. Values of the wrong
/// type are left to the settings parser. Caller owns the returned slice;
/// its strings borrow from `root`.
pub fn findUnknown(alloc: Allocator, root: std.json.Value, file: File) ![]UnknownKey {
    var found: std.ArrayList(UnknownKey) = .empty;
    errdefer found.deinit(alloc);
    if (root != .object) return found.toOwnedSlice(alloc);

    try appendUnknown(alloc, &found, root.object, null);
    if (file == .profile) {
        if (root.object.get("workspaces")) |workspaces| {
            if (workspaces == .object) {
                var iterator = workspaces.object.iterator();
                while (iterator.next()) |entry| {
                    if (entry.value_ptr.* != .object) continue;
                    try appendUnknown(alloc, &found, entry.value_ptr.object, entry.key_ptr.*);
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
) !void {
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const entry_name = entry.key_ptr.*;
        const key = find(entry_name) orelse {
            try found.append(alloc, .{ .name = entry_name, .workspace = workspace, .known = packed_names });
            continue;
        };
        const children_bytes = key.childrenBytes();
        if (children_bytes.len == 0 or entry.value_ptr.* != .object) continue;
        var children_iter = entry.value_ptr.object.iterator();
        while (children_iter.next()) |child| {
            if (key.hasChild(child.key_ptr.*)) continue;
            try found.append(alloc, .{
                .name = child.key_ptr.*,
                .parent = key.name(),
                .workspace = workspace,
                .known = children_bytes,
            });
        }
    }
}

pub const UnknownPart = struct {
    /// The part of the path that names no setting.
    name: []const u8,
    /// The setting holding it, such as `status_line`, or null at the top level.
    parent: ?[]const u8 = null,
    /// Length-prefixed packed known keys at the same level, for a "did you mean" suggestion.
    known: []const u8,
};

/// Null when a dotted `path` names a setting: a listed key, a fixed child
/// such as `status_line.context`, or any path into a map such as
/// `models.codex`. Otherwise the part that isn't known. Retired keys aren't
/// settings. Slices borrow from `path` and the list.
pub fn unknownPart(path: []const u8) ?UnknownPart {
    const dot = std.mem.findScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    const key = find(head) orelse return .{ .name = head, .known = packed_names };
    if (key.where == .retired) return .{ .name = head, .known = packed_names };
    const at = dot orelse return null;
    if (key.map) return null;
    const rest = path[at + 1 ..];
    const parent = key.name();
    const children_bytes = key.childrenBytes();
    if (children_bytes.len == 0) return .{ .name = rest, .parent = parent, .known = "" };
    if (std.mem.findScalar(u8, rest, '.') == null and key.hasChild(rest)) return null;
    return .{ .name = rest, .parent = parent, .known = children_bytes };
}

fn typeContainsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |opt| typeContainsPointer(opt.child),
        .array => |arr| typeContainsPointer(arr.child),
        .@"struct" => |s| {
            inline for (s.field_types) |ft| {
                if (typeContainsPointer(ft)) return true;
            }
            return false;
        },
        .@"union" => |u| {
            inline for (u.field_types) |ft| {
                if (typeContainsPointer(ft)) return true;
            }
            return false;
        },
        else => false,
    };
}

test "settings_keys.keys stores pointer-free packed entries" {
    try std.testing.expect(!typeContainsPointer(Key));
    try std.testing.expect(!typeContainsPointer(PackedExtra));
}

test "packed settings keys match source specs entry by entry" {
    try std.testing.expectEqual(key_specs.len, keys.len);
    for (key_specs, keys) |spec, key| {
        try std.testing.expectEqualStrings(spec.name, key.name());
        try std.testing.expectEqualStrings(spec.description, key.description());
        try std.testing.expectEqual(spec.where, key.where);
        try std.testing.expectEqual(spec.kind, key.kind);
        try std.testing.expectEqual(spec.text, key.text);
        try std.testing.expectEqual(spec.map, key.map);
        try std.testing.expectEqual(spec.workspace_only, key.workspace_only);
        try std.testing.expectEqual(spec.top_level_only, key.top_level_only);
        const found = find(spec.name) orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings(spec.name, found.name());

        const expected_children = if (spec.extra) |e| e.children else &[_][]const u8{};
        var child_iter = key.children();
        for (expected_children) |expected| {
            try std.testing.expectEqualStrings(expected, child_iter.next() orelse return error.TestExpectedEqual);
            try std.testing.expect(key.hasChild(expected));
        }
        try std.testing.expect(child_iter.next() == null);

        const expected_descs = if (spec.extra) |e| e.child_descriptions else &[_][]const u8{};
        var desc_iter = key.childDescriptions();
        for (expected_descs) |expected| {
            try std.testing.expectEqualStrings(expected, desc_iter.next() orelse return error.TestExpectedEqual);
        }
        try std.testing.expect(desc_iter.next() == null);

        const expected_secret = if (spec.extra) |e| e.secret_children else &[_][]const u8{};
        for (expected_secret) |expected| {
            try std.testing.expect(key.hasSecretChild(expected));
            try std.testing.expect(key.hasChild(expected));
        }

        const expected_values = if (spec.extra) |e| e.values else &[_][]const u8{};
        var val_iter = key.values();
        for (expected_values) |expected| {
            try std.testing.expectEqualStrings(expected, val_iter.next() orelse return error.TestExpectedEqual);
        }
        try std.testing.expect(val_iter.next() == null);

        try std.testing.expectEqual(if (spec.extra) |e| e.minimum else null, key.minimum());
        try std.testing.expectEqual(if (spec.extra) |e| e.maximum else null, key.maximum());
        try std.testing.expectEqual(if (spec.extra) |e| e.max_items else null, key.maxItems());
        if (spec.extra) |e| {
            if (e.superseded_by) |expected| {
                try std.testing.expectEqualStrings(expected, key.supersededBy() orelse return error.TestExpectedEqual);
            } else {
                try std.testing.expect(key.supersededBy() == null);
            }
        } else {
            try std.testing.expect(key.supersededBy() == null);
        }
    }
}

test "every key says what it holds and what it does" {
    for (keys) |key| {
        errdefer std.debug.print("key {s}\n", .{key.name()});
        try std.testing.expect(key.description().len > 0);
        try std.testing.expectEqual(key.children().count(), key.childDescriptions().count());
        try std.testing.expectEqual(key.children().count() > 0, key.kind == .switches);
        try std.testing.expectEqual(key.where == .retired, key.kind == .any);
        try std.testing.expect(!(key.workspace_only and key.top_level_only));
        if (key.values().count() > 0) try std.testing.expect(key.kind == .string or key.kind == .string_map);
        if (key.minimum() != null or key.maximum() != null) try std.testing.expectEqual(Kind.integer, key.kind);
        if (key.maxItems() != null) try std.testing.expectEqual(Kind.strings, key.kind);
        if (key.supersededBy()) |path| {
            const dot = std.mem.findScalar(u8, path, '.') orelse path.len;
            try std.testing.expect(find(path[0..dot]) != null);
        }
    }
}

test "keys are unique and sorted so the list stays easy to scan" {
    for (keys[1..], 1..) |key, index| {
        try std.testing.expect(std.mem.order(u8, keys[index - 1].name(), key.name()) == .lt);
    }
}

test "project files ignore profile keys but not project-safe or retired ones" {
    try std.testing.expect(ignoredInProject("model"));
    try std.testing.expect(ignoredInProject("workspaces"));
    try std.testing.expect(ignoredInProject("enabledMcpjsonServers"));
    try std.testing.expect(ignoredInProject("experimental"));
    try std.testing.expect(ignoredInProject("shortcuts"));
    try std.testing.expect(!ignoredInProject("max_agent_steps"));
    try std.testing.expect(!ignoredInProject("provider_order"));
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
    try std.testing.expectEqual(@as(usize, 5), unknown.len);

    try std.testing.expectEqualStrings("fast_mdoe", unknown[0].name);
    try std.testing.expect(unknown[0].parent == null and unknown[0].workspace == null);
    try std.testing.expectEqual(@as(usize, keys.len), (WordIter{ .bytes = unknown[0].known }).count());

    // The old group names are unknown keys now, like any other.
    try std.testing.expectEqualStrings("statusLine", unknown[1].name);
    try std.testing.expect(unknown[1].parent == null and unknown[1].workspace == null);
    try std.testing.expectEqualStrings("notifications", unknown[2].name);
    try std.testing.expect(unknown[2].parent == null and unknown[2].workspace == null);

    try std.testing.expectEqualStrings("efort", unknown[3].name);
    try std.testing.expectEqualStrings("/w", unknown[3].workspace.?);

    try std.testing.expectEqualStrings("statusLine", unknown[4].name);
    try std.testing.expectEqualStrings("/w", unknown[4].workspace.?);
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
    for ([_][]const u8{ "fast_mode", "status_line", "status_line.context", "models", "models.codex", "providers.local.base_url" }) |path| {
        try std.testing.expect(unknownPart(path) == null);
    }

    // The old group name is an unknown top-level key, not a child of a setting.
    const old_group = unknownPart("statusLine.context").?;
    try std.testing.expectEqualStrings("statusLine", old_group.name);
    try std.testing.expect(old_group.parent == null);

    const top = unknownPart("fast_mdoe").?;
    try std.testing.expectEqualStrings("fast_mdoe", top.name);
    try std.testing.expect(top.parent == null and (WordIter{ .bytes = top.known }).count() == keys.len);

    const child = unknownPart("status_line.contxt").?;
    try std.testing.expectEqualStrings("contxt", child.name);
    try std.testing.expectEqualStrings("status_line", child.parent.?);
    try std.testing.expectEqual(@as(usize, 3), (WordIter{ .bytes = child.known }).count());

    const under_value = unknownPart("fast_mode.on").?;
    try std.testing.expectEqualStrings("on", under_value.name);
    try std.testing.expectEqual(@as(usize, 0), (WordIter{ .bytes = under_value.known }).count());

    try std.testing.expect(unknownPart("statusLine.context.x") != null);
    try std.testing.expect(unknownPart("maxxing_mode") != null);
}

test "secret experiments are known settings that no list of children names" {
    for ([_][]const u8{ "experimental.mods", "experimental.google" }) |path| {
        try std.testing.expect(unknownPart(path) == null);
    }
    const experimental = find("experimental").?;
    try std.testing.expect(experimental.hasChild("mods") and experimental.hasChild("google"));
    var child_iter = experimental.children();
    while (child_iter.next()) |child| {
        try std.testing.expect(!experimental.hasSecretChild(child));
    }

    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"experimental":{"mods":true,"google":true,"mdos":true}}
    , .{});
    defer parsed.deinit();
    const unknown = try findUnknown(alloc, parsed.value, .profile);
    defer alloc.free(unknown);
    try std.testing.expectEqual(@as(usize, 1), unknown.len);
    try std.testing.expectEqualStrings("mdos", unknown[0].name);
    var known_iter: WordIter = .{ .bytes = unknown[0].known };
    while (known_iter.next()) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "mods") and !std.mem.eql(u8, name, "google"));
    }
}

test "a non-object file has no unknown keys" {
    const unknown = try findUnknown(std.testing.allocator, .{ .integer = 3 }, .profile);
    defer std.testing.allocator.free(unknown);
    try std.testing.expectEqual(@as(usize, 0), unknown.len);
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
        if (!std.mem.eql(u8, key.name(), "provider")) continue;
        try std.testing.expect(std.mem.find(u8, key.description(), provider_catalog.provider_name_list) != null);
        return;
    }
    return error.TestUnexpectedResult;
}
