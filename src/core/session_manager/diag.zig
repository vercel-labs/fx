//! Diagnostics (D14): every repair or drop the manager makes is reported
//! once through one optional callback, like SQLite's log callback. The
//! adapter forwards events to fx's `debug_trace`; the driver captures them.
//! With no callback the cost is one null check.

const std = @import("std");

/// Only the shutdown thread reports its synchronous work, including the
/// index writes of final replies saved before Session.close. Other workers
/// never see the borrowed sink. The callback must not block or reenter.
pub const CloseTrace = struct {
    context: *anyopaque,
    begin_fn: *const fn (*anyopaque, []const u8) void,

    threadlocal var active: ?CloseTrace = null;

    pub const Scope = struct {
        previous: ?CloseTrace,

        pub fn end(scope: Scope) void {
            active = scope.previous;
        }
    };

    pub fn start(trace: CloseTrace) Scope {
        const previous = active;
        active = trace;
        return .{ .previous = previous };
    }

    pub fn begin(comptime name: []const u8) void {
        if (active) |trace| trace.begin_fn(trace.context, name);
    }
};

pub const Kind = enum {
    /// A torn or bad-checksum final line was cut on open. `count`: bytes cut.
    torn_tail_cut,
    /// A damaged line before the final one, or a newer format version: the
    /// session is readable only up to `offset`.
    opened_read_only,
    /// A session closed before its first turn: `count` held lines were never
    /// written, by design (D2).
    held_lines_dropped,
    /// The index named a session whose folder is gone; the entry was removed.
    index_healed,
    /// The index named a session whose folder or log could not be read, so
    /// its entry could not be checked against the log. The listing goes on
    /// with the entry as it stands (D107).
    index_unreadable,
    /// Rebuild removed `count` leftover `.tmp` or `.trash` entries.
    rebuild_swept,
    /// An index write failed after the session change it records had
    /// succeeded; the entry is stale until the next change or a rebuild.
    index_stale,
    /// The folded state did not fit in one line, so no snapshot was written;
    /// resume folds from the previous one. `count`: the encoded state bytes.
    snapshot_skipped,
    /// A snapshot could not be written: one after an append's or an
    /// import's batch, or one written to keep what a load found (what an
    /// older one lacked, D114, or where the report lines start, D115). The
    /// log was cut back to where the snapshot began, and the session went
    /// on; a later snapshot writes it again. `count`: the line's bytes.
    /// `err`: why the write failed.
    snapshot_write_failed,
    /// A snapshot's place for the report lines (D115) was dropped, and the
    /// open reads them from line 1: its shape can't be read
    /// (`unreadable_shape`), it names a line at or before a fork's fork
    /// point (`fork_point`), or a line at or past the snapshot
    /// (`past_snapshot`). `err`: that reason. `offset`: the snapshot's end.
    reports_from_dropped,
    /// A first page could not come from the recent file, and the listing
    /// reads the whole index instead (D124). `err`: why, such as
    /// `index_replaced` or `too_far_behind`.
    recent_file_unused,
    /// The recent file could not be written; readers list from the index
    /// until a later write. `err`: why the write failed.
    recent_file_not_written,
};

pub const Event = struct {
    kind: Kind,
    /// Borrowed for the duration of the callback; empty for root-wide events.
    session_id: []const u8,
    count: u64 = 0,
    offset: u64 = 0,
    /// The error's name, for an event a failed call caused, or why a drop
    /// was made; else empty.
    err: []const u8 = "",
};

pub const Sink = struct {
    context: ?*anyopaque,
    emit: *const fn (context: ?*anyopaque, event: Event) void,
};

pub fn report(sink: ?Sink, event: Event) void {
    const s = sink orelse return;
    s.emit(s.context, event);
}

/// A test sink that records every event.
pub const Recorder = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    io: std.Io,
    kinds: std.ArrayList(Kind) = .empty,

    pub fn sink(r: *Recorder) Sink {
        return .{ .context = r, .emit = record };
    }

    fn record(context: ?*anyopaque, event: Event) void {
        const r: *Recorder = @ptrCast(@alignCast(context.?));
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        // A lost kind lowers the count a test reads, so that test fails.
        r.kinds.append(r.gpa, event.kind) catch {};
    }

    pub fn count(r: *Recorder, kind: Kind) usize {
        var n: usize = 0;
        for (r.kinds.items) |k| {
            if (k == kind) n += 1;
        }
        return n;
    }

    pub fn deinit(r: *Recorder) void {
        r.kinds.deinit(r.gpa);
    }
};
