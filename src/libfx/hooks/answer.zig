//! How one hook process ended and what it answered.

const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// Why a hook program could not be started.
pub const NotStarted = union(enum) {
    missing_program: []const u8,
    not_executable: []const u8,
};

/// How one hook process ended.
pub const Exit = union(enum) {
    /// The process exited normally with this code.
    code: u8,
    /// A signal ended the process.
    signal: u8,
    /// fx stopped the process at its timeout, in seconds.
    timeout: u32,
    /// fx stopped the process because the turn was cancelled.
    stopped,
    /// The program could not be started.
    not_started: NotStarted,
};

/// What one hook process printed. The slices are borrowed from the caller.
pub const Output = struct {
    /// At most limits.max_stdout_bytes.
    stdout: []const u8,
    /// True when the hook printed more than fx keeps, so `stdout` is not whole.
    stdout_over_limit: bool = false,
    /// The first limits.max_stderr_bytes.
    stderr: []const u8 = "",
};

/// Why a hook's answer is broken. Slices are allocated in the answer's arena.
pub const Cause = union(enum) {
    exit_code: struct { code: u8, stderr_first_line: []const u8 = "" },
    signal: u8,
    timeout: u32,
    not_one_object,
    empty_answer,
    unknown_key: []const u8,
    wrong_decision: []const u8,
    no_reason,
    not_utf8,
    too_large,
    missing_program: []const u8,
    not_executable: []const u8,
};

/// What one hook answered. Every slice is allocated in the answer's arena.
pub const Answer = union(enum) {
    none,
    allow,
    deny: []const u8,
    context: []const u8,
    @"continue": []const u8,
    broken: Cause,
};

/// Reads one hook's exit and output as an answer. `exit` is how the process
/// ended, and `output` is what it printed. fx looks at the exit
/// first, then the size, then UTF-8, then the JSON. A stopped hook has no
/// answer and is not passed here. Every slice in the returned answer is
/// allocated in `arena`; the caller frees them by freeing `arena`.
/// Implementation in slice 5.
pub fn readAnswer(
    arena: Allocator,
    tag: types.Tag,
    exit: Exit,
    output: Output,
) Allocator.Error!Answer {
    _ = arena;
    _ = tag;
    _ = exit;
    _ = output;
    @panic("built in slice 5");
}
