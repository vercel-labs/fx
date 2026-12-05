//! A `/trace` sink for engine tests: it keeps a copy of each record the engine
//! sends, so a test reads them back with no host. `start` installs it and
//! clears what it kept; the test puts the old sink back with `stop` in a
//! `defer`.
const std = @import("std");
const io_mod = @import("shared").io;
const trace_records = @import("trace_records.zig");

pub const capacity: usize = 64;
const text_bytes: usize = 512;

/// A copied string, cut at `text_bytes`.
pub const Text = struct {
    buf: [text_bytes]u8 = undefined,
    len: usize = 0,

    fn of(value: []const u8) Text {
        var text: Text = .{};
        text.len = @min(value.len, text_bytes);
        @memcpy(text.buf[0..text.len], value[0..text.len]);
        return text;
    }

    pub fn get(self: *const Text) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const TurnStart = struct {
    subagent_id: u64,
    session_id: Text,
    model: Text,
    effort: Text,
    prompt: Text,
    started_at_ms: i64,
};

pub const TurnEnd = struct {
    subagent_id: u64,
    outcome: Text,
};

pub const CatalogEvent = struct {
    failed: bool,
    kind: trace_records.ModelCatalogKind,
    detail: Text,
    cut: bool,
};

pub const OutputLimitStop = struct {
    record: trace_records.OutputLimitRecord,
    model: Text,
    cut_tool: ?Text,

    pub fn cutTool(self: *const OutputLimitStop) ?[]const u8 {
        return if (self.cut_tool) |*tool| tool.get() else null;
    }
};

pub const AutoReview = struct {
    record: trace_records.AutoReviewRecord,
    call_id: Text,
    tool_name: Text,
    action: Text,
    reason: Text,
    rationale: Text,
};

var mutex: std.Io.Mutex = .init;
var network_calls: [capacity]trace_records.NetworkCall = undefined;
var network_count: usize = 0;
var turn_starts: [capacity]TurnStart = undefined;
var turn_start_count: usize = 0;
var turn_ends: [capacity]TurnEnd = undefined;
var turn_end_count: usize = 0;
var catalog_events: [capacity]CatalogEvent = undefined;
var catalog_count: usize = 0;
var output_limit_stops: [capacity]OutputLimitStop = undefined;
var output_limit_count: usize = 0;
var auto_reviews: [capacity]AutoReview = undefined;
var auto_review_count: usize = 0;

fn lock() void {
    mutex.lockUncancelable(io_mod.getIo());
}

fn unlock() void {
    mutex.unlock(io_mod.getIo());
}

fn keep(comptime T: type, list: *[capacity]T, count: *usize, value: T) void {
    lock();
    defer unlock();
    // A test that sends more than `capacity` records reads the first ones.
    if (count.* == capacity) return;
    list[count.*] = value;
    count.* += 1;
}

fn networkCall(call: trace_records.NetworkCall) void {
    keep(trace_records.NetworkCall, &network_calls, &network_count, call);
}

fn subagentTurnStart(start_record: trace_records.SubagentTurnStart) void {
    keep(TurnStart, &turn_starts, &turn_start_count, .{
        .subagent_id = start_record.subagent_id,
        .session_id = Text.of(start_record.session_id),
        .model = Text.of(start_record.model),
        .effort = Text.of(start_record.effort),
        .prompt = Text.of(start_record.prompt),
        .started_at_ms = start_record.started_at_ms,
    });
}

fn subagentTurnEnd(subagent_id: u64, outcome: []const u8) void {
    keep(TurnEnd, &turn_ends, &turn_end_count, .{ .subagent_id = subagent_id, .outcome = Text.of(outcome) });
}

fn modelCatalogEvent(failed: bool, kind: trace_records.ModelCatalogKind, detail: []const u8, cut: bool) void {
    keep(CatalogEvent, &catalog_events, &catalog_count, .{ .failed = failed, .kind = kind, .detail = Text.of(detail), .cut = cut });
}

fn outputLimitStop(record: trace_records.OutputLimitRecord) void {
    keep(OutputLimitStop, &output_limit_stops, &output_limit_count, .{
        .record = record,
        .model = Text.of(record.model),
        .cut_tool = if (record.cut_tool) |tool| Text.of(tool) else null,
    });
}

fn autoReview(record: trace_records.AutoReviewRecord) void {
    keep(AutoReview, &auto_reviews, &auto_review_count, .{
        .record = record,
        .call_id = Text.of(record.call_id),
        .tool_name = Text.of(record.tool_name),
        .action = Text.of(record.action),
        .reason = Text.of(record.reason),
        .rationale = Text.of(record.rationale),
    });
}

const sink = trace_records.Sink{
    .network_call = networkCall,
    .subagent_turn_start = subagentTurnStart,
    .subagent_turn_end = subagentTurnEnd,
    .model_catalog_event = modelCatalogEvent,
    .output_limit_stop = outputLimitStop,
    .auto_review = autoReview,
};

/// Installs the recording sink with nothing kept, and returns the sink to put
/// back with `stop`.
pub fn start() *const trace_records.Sink {
    lock();
    network_count = 0;
    turn_start_count = 0;
    turn_end_count = 0;
    catalog_count = 0;
    output_limit_count = 0;
    auto_review_count = 0;
    unlock();
    return trace_records.install(&sink);
}

pub fn stop(old: *const trace_records.Sink) void {
    _ = trace_records.install(old);
}

pub fn networkCalls() []const trace_records.NetworkCall {
    return network_calls[0..network_count];
}

pub fn turnStarts() []const TurnStart {
    return turn_starts[0..turn_start_count];
}

pub fn turnEnds() []const TurnEnd {
    return turn_ends[0..turn_end_count];
}

pub fn catalogEvents() []const CatalogEvent {
    return catalog_events[0..catalog_count];
}

pub fn outputLimitStops() []const OutputLimitStop {
    return output_limit_stops[0..output_limit_count];
}

pub fn autoReviews() []const AutoReview {
    return auto_reviews[0..auto_review_count];
}
