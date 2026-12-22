//! What the hooks engine needs from fx. fx fills a Host; the engine starts
//! processes, reads the clock, and writes debug lines only through it.

const std = @import("std");
const config = @import("config.zig");

/// One environment variable fx adds for a hook process.
pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// Why reading a hook process's stdout or stderr failed. Zero-allocation so
/// out-of-memory can always report a failure instead of returning an error.
pub const ReadFailureKind = enum { io_error, concurrency_unavailable, out_of_memory };

/// How to start one hook process. All slices are borrowed for one call.
pub const ProcessRequest = struct {
    /// The program and its arguments. A shell command is {"/bin/sh", "-c", command}.
    argv: []const []const u8,
    stdin: []const u8,
    cwd: []const u8,
    /// The chat that the event's agent runs in, and a subagent's names below
    /// it. The host gives them to the process with the other variables that
    /// fx gives every program it starts.
    session_id: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    /// Applied last, over a copy of the host's own environment that already has fx's variables set; on a name clash these values win.
    env: []const EnvVar,
    timeout_ms: u32,
    stdout_limit: usize,
    stderr_limit: usize,
    /// When this becomes true, the host stops the process and returns `cancelled`.
    cancel: ?*const std.atomic.Value(bool),
    /// The hook's id and event file name, for structured start traces.
    hook_id: []const u8 = "",
    event_name: []const u8 = "",
};

/// A process that exited on its own. Buffers are allocated with the allocator passed to `run_process`.
const Exited = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,
    /// The process wrote more than `stdout_limit` bytes; `stdout` holds the first `stdout_limit`.
    stdout_overflow: bool = false,
};

/// How one hook process ended.
pub const ProcessResult = union(enum) {
    exited: Exited,
    /// A signal stopped the process.
    signaled: struct { signal: u32, stderr: []u8, stdout_bytes: usize = 0 },
    /// The process could not start; the text says why. Allocated like the buffers above.
    spawn_failed: []u8,
    timed_out,
    cancelled,
    /// Reading stdout or stderr failed without allocating.
    read_failed: ReadFailureKind,
};

/// The services fx gives the engine.
pub const Host = struct {
    ctx: *anyopaque,
    /// Runs one hook process to its end. Buffers in the result are allocated with `alloc`.
    /// The engine calls it only on a thread that may block.
    run_process: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, request: ProcessRequest) std.mem.Allocator.Error!ProcessResult,
    /// Milliseconds from a monotonic clock, used only to measure how long a hook ran.
    now_ms: *const fn (ctx: *anyopaque) u64,
    /// Writes one debug line. Must not block for long.
    trace: *const fn (ctx: *anyopaque, line: []const u8) void,
    /// Whether `trace` currently records lines. Null skips formatting trace lines.
    trace_enabled: ?*const fn (ctx: *anyopaque) bool = null,
    /// Whether a hook may start now. The engine asks right before each hook's process starts. Null when the
    /// host does not check, and then every hook starts. The host reads the files.
    hook_gate: ?*const fn (ctx: *anyopaque, alloc: std.mem.Allocator, hook: *const config.Hook) std.mem.Allocator.Error!Gate = null,
};

/// What the host's check says of one hook right before it starts.
pub const Gate = enum {
    /// It starts.
    run,
    /// It waits for trust, such as after its folder lost its trust: it does not start and has no say.
    waits,
    /// The person approved its hook file, and the file's hooks differ now: it does not start, and on an event
    /// that can deny, the run denies, since the guard the person approved is not what would run.
    changed,
};
