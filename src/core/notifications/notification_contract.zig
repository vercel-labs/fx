const std = @import("std");

const RegistrationError = error{
    EmptyHandlerName,
    HandlerNameTooLong,
    InvalidHandlerName,
    DuplicateHandlerName,
    RuntimeFrozen,
};

pub const ConfigureError = std.mem.Allocator.Error || RegistrationError;

/// Why fx needs the person: an approval, a question, or a route-recovery choice.
pub const AttentionKind = enum {
    permission,
    question,
    route_recovery,
};

pub const Preferences = struct {
    turn_end: bool = false,
    attention_required: bool = false,
    // Max retains the ordinary sound gates and enables additional direct cues.
    max: bool = false,
};

pub const Cue = enum {
    success,
    @"error",
    bloom,
    press,
    click,
    release,
    toggle,
};

pub const Kind = enum {
    turn_end,
    attention_required,
};

pub const Notification = struct {
    kind: Kind,
    cue: Cue = .success,
    /// Every message the turn a turn-end cue is for answered was a
    /// monitor's event.
    monitor_events_only: bool = false,
};

pub const Provider = struct {
    configure: *const fn (*anyopaque) ConfigureError!void,
    set_preferences: *const fn (*anyopaque, Preferences) void,
    preferences: *const fn (*const anyopaque) Preferences,
    max_enabled: *const fn (*const anyopaque) bool,
    queue: *const fn (*anyopaque, Notification) void,
    presentation_finished: *const fn (*anyopaque) void,
    flush: *const fn (*anyopaque) void,
    play_cue: *const fn (*anyopaque, Cue) void,
    play_max_cue: *const fn (*anyopaque, Cue) void,
    /// The session id names the agent whose turn needs attention.
    dispatch_attention_required: *const fn (*anyopaque, ?[]const u8, u64, AttentionKind) void,
};
