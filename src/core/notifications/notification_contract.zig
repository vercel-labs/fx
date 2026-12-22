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
