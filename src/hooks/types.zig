//! The values the hooks decisions work with: the six events, their payloads,
//! one hook from a file, and the file it came from.

const std = @import("std");
const limits = @import("limits.zig");

/// One of the six event points where fx runs user hooks.
pub const Tag = enum {
    pre_tool_use,
    post_tool_use,
    user_prompt_submit,
    stop,
    session_start,
    notification,

    /// The event's name in hook files, hook input, answers, and traces.
    pub fn fileName(self: Tag) []const u8 {
        return switch (self) {
            .pre_tool_use => "PreToolUse",
            .post_tool_use => "PostToolUse",
            .user_prompt_submit => "UserPromptSubmit",
            .stop => "Stop",
            .session_start => "SessionStart",
            .notification => "Notification",
        };
    }

    /// Reads an event name from a hook file, exactly and case-sensitively.
    pub fn fromFileName(name: []const u8) ?Tag {
        for (std.enums.values(Tag)) |tag| {
            if (std.mem.eql(u8, name, tag.fileName())) return tag;
        }
        return null;
    }
};

/// The kind of attention a Notification hook is told about.
pub const NotificationKind = enum { permission_prompt, question };

/// fx's own rules for the names of an MCP tool. A tool's name in a call is its alias, which names one tool. Its
/// permission name is what permission rules spell, and several tools can have the same one.
pub const McpNameRules = struct {
    /// Whether an older fx could have given the tool with `permission_name` the name `written`.
    older_name: *const fn (written: []const u8, permission_name: []const u8) bool,
    /// Whether an allow stands for a pattern that matched these names. `exact` is false for a pattern with a `*`.
    allow_stands: *const fn (on_alias: bool, on_permission: bool, exact: bool) bool,
};

const PreToolUse = struct {
    tool_use_id: []const u8,
    tool_name: []const u8,
    /// The tool input as JSON text.
    tool_input: []const u8,
    /// For an MCP tool, the name permission rules use beside the tool name.
    /// Hook matching tests both names; stdin still carries only `tool_name`.
    tool_permission_name: ?[]const u8 = null,
    /// Set for an MCP tool.
    mcp_name_rules: ?McpNameRules = null,
};

const PostToolUse = struct {
    tool_use_id: []const u8,
    tool_name: []const u8,
    /// The tool input as JSON text.
    tool_input: []const u8,
    tool_result: []const u8,
    /// For an MCP tool, the name permission rules use beside the tool name.
    tool_permission_name: ?[]const u8 = null,
    /// Set for an MCP tool.
    mcp_name_rules: ?McpNameRules = null,
};

const UserPromptSubmit = struct { prompt: []const u8 };
const Stop = struct {
    continuation_active: bool,
    /// How often Stop hooks continued this turn so far. At 3 no hook starts.
    continuations: u8 = 0,
};
const Notification = struct { kind: NotificationKind, message: []const u8 };

/// The payload of one event. `session_start` has no payload of its own.
pub fn Payload(comptime tag: Tag) type {
    return switch (tag) {
        .pre_tool_use => PreToolUse,
        .post_tool_use => PostToolUse,
        .user_prompt_submit => UserPromptSubmit,
        .stop => Stop,
        .session_start => void,
        .notification => Notification,
    };
}

/// One event with its payload. All slices are borrowed from the caller.
pub const Event = union(enum) {
    pre_tool_use: PreToolUse,
    post_tool_use: PostToolUse,
    user_prompt_submit: UserPromptSubmit,
    stop: Stop,
    session_start,
    notification: Notification,
};

/// What fx does when a hook breaks: block the action, or continue without it.
pub const IfBroken = enum { block, @"continue" };

/// One hook parsed from a hook file. All slices are allocated in the parsed
/// file's arena.
pub const Hook = struct {
    event: Tag,
    id: []const u8,
    /// The tool names this hook matches; null matches every tool.
    tool: ?[]const []const u8 = null,
    command: []const u8,
    args: []const []const u8 = &.{},
    /// Timeout in seconds, from min_timeout_seconds to max_timeout_seconds.
    timeout: u32 = limits.default_timeout_seconds,
    if_broken: IfBroken = .block,
};

/// Which hook file a hook came from.
pub const Source = enum { own, project };
