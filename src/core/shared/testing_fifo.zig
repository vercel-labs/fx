//! Helpers for tests that open a FIFO, so that a regression fails instead of hanging.

const std = @import("std");

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Creates a FIFO at `path`.
pub fn makeFifo(path: [*:0]const u8) !void {
    if (mkfifo(path, 0o600) != 0) return error.MkfifoFailed;
}

/// Opens a FIFO for writing once a bound has passed, so a test that reads it cannot hang.
/// The writer opens without waiting, so it succeeds only when a reader is already blocked on
/// the FIFO, which releases that reader. `fired` reports that the code under test did not
/// return within the bound.
pub const WriterGuard = struct {
    /// How long the code under test may take. A test that starts a process needs more on a busy machine.
    bound_ms: i64 = 2000,
    done: std.Io.Event = .unset,
    fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: std.Thread = undefined,

    pub fn start(self: *WriterGuard, fifo: [*:0]const u8) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{ self, fifo });
    }

    pub fn finish(self: *WriterGuard) void {
        self.done.set(std.testing.io);
        self.thread.join();
    }

    fn run(self: *WriterGuard, fifo: [*:0]const u8) void {
        self.done.waitTimeout(std.testing.io, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(self.bound_ms),
        } }) catch |err| switch (err) {
            error.Timeout => {
                self.fired.store(true, .seq_cst);
                const fd = std.c.open(fifo, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, @as(c_uint, 0));
                if (fd >= 0) _ = std.c.close(fd);
            },
            else => {},
        };
    }
};

/// Opens the read end of a FIFO once a bound has passed. A writer that blocks in open() waits for a
/// reader, so this releases it. `WriterGuard` cannot do that, because its own open never waits. The read
/// end stays open until `finish`, so a write that follows the release cannot raise SIGPIPE.
pub const ReaderGuard = struct {
    /// How long the code under test may take. A test that starts a process needs more on a busy machine.
    bound_ms: i64 = 2000,
    done: std.Io.Event = .unset,
    fired: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: std.Thread = undefined,
    read_fd: c_int = -1,

    pub fn start(self: *ReaderGuard, fifo: [*:0]const u8) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{ self, fifo });
    }

    pub fn finish(self: *ReaderGuard) void {
        self.done.set(std.testing.io);
        self.thread.join();
        if (self.read_fd >= 0) _ = std.c.close(self.read_fd);
    }

    fn run(self: *ReaderGuard, fifo: [*:0]const u8) void {
        self.done.waitTimeout(std.testing.io, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(self.bound_ms),
        } }) catch |err| switch (err) {
            error.Timeout => {
                self.fired.store(true, .seq_cst);
                self.read_fd = std.c.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, @as(c_uint, 0));
            },
            else => {},
        };
    }
};
