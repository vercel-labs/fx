//! The front door of the host hooks module. It runs the hooks that
//! `src/libfx/hooks/` decides on, and is the only file the rest of fx imports.

const std = @import("std");
const hooks_lib = @import("libfx_hooks");

const Allocator = std.mem.Allocator;

pub const Tag = hooks_lib.Tag;
pub const Payload = hooks_lib.Payload;
pub const Event = hooks_lib.Event;
pub const Outcome = hooks_lib.Outcome;

/// The main session's ID and working folder for one hooks call. Both slices
/// are borrowed from the caller and must outlive the call. For a subagent,
/// `session_id` is the main session's ID, not the child's.
pub const Scope = struct {
    session_id: []const u8,
    cwd: []const u8,
};

/// A turn's cancel request. `.none` means the caller has no cancel flag.
pub const Cancel = struct {
    flag: ?*const std.atomic.Value(bool) = null,

    pub const none: Cancel = .{};

    /// True when the caller's cancel flag is set.
    pub fn requested(self: Cancel) bool {
        const flag = self.flag orelse return false;
        return flag.load(.seq_cst);
    }
};

/// The hooks that one running fx keeps while it loads hook files and runs
/// hook processes. One `Hooks` value is owned by its agent runtime.
pub const Hooks = struct {
    /// Runs every hook for one event and returns what all of them decided.
    /// Every slice in the returned outcome is allocated in `arena`; the
    /// caller frees it with the arena. `event`, `at`, and `cancel` are
    /// borrowed for the call. Returns `error.Cancelled` when the caller
    /// cancels before or during the run; no hook process is left then.
    pub fn run(
        self: *Hooks,
        arena: Allocator,
        comptime tag: Tag,
        event: Payload(tag),
        at: Scope,
        cancel: Cancel,
    ) error{ OutOfMemory, Cancelled }!Outcome(tag) {
        _ = self;
        _ = arena;
        _ = event;
        _ = at;
        _ = cancel;
        return .{};
    }

    /// Starts the matching Notification hooks and returns at once. The
    /// hooks run on a task that `Hooks` owns and joins, and their messages go
    /// to the app's notice sink.
    /// `event` and `at` are borrowed for the call. Implementation in slice 8.
    pub fn notify(self: *Hooks, event: Payload(.notification), at: Scope) void {
        _ = self;
        _ = event;
        _ = at;
        @panic("built in slice 8");
    }

    /// Whether any hook in the loaded files listens for `tag`. Reads no file;
    /// answers from the last loaded files. Implementation in slice 8.
    pub fn listens(self: *Hooks, tag: Tag) bool {
        _ = self;
        _ = tag;
        @panic("built in slice 8");
    }
};
