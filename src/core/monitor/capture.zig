//! The command worker consumes accepted bytes once, before preview clipping.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const output_log = @import("output_log.zig");
const Matcher = @import("line_match.zig").Matcher;

pub const Config = struct {
    // Agent shutdown joins managed executions before freeing the registry.
    registry: *@import("monitor.zig").Registry,
    id: []const u8,
    until: ?[]const u8,
};

pub const Log = union(enum) { unavailable, pending, written, failed: anyerror };

/// The match is immutable after publication. A snapshot owns its own copy.
pub const Result = struct {
    log: Log = .unavailable,
    matched: ?[]const u8 = null,
};

pub const Capture = struct {
    writer: ?output_log.Writer = null,
    matcher: ?*Matcher = null,
    result: Result = .{},

    pub fn init(arena: std.mem.Allocator, config: Config, session: ?[]const u8) !*Capture {
        const self = try arena.create(Capture);
        self.* = .{};
        if (config.until) |pattern| self.matcher = try Matcher.init(arena, pattern);
        // The folder of the agent whose monitor it is: `session` names the chat, also for a subagent.
        const sid = try config.registry.sessionId(arena) orelse session orelse return self;
        const home = io_mod.homeDir() orelse return self;
        self.writer = output_log.Writer.init(arena, home, sid, config.id, config.registry) catch |err| {
            self.result.log = .{ .failed = err };
            return self;
        };
        self.result.log = .pending;
        return self;
    }

    pub fn accept(self: *Capture, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (self.matcher) |matcher| {
            matcher.feed(bytes);
            self.result.matched = matcher.matched;
        }
        if (self.writer) |*writer| {
            writer.write(bytes) catch |err| {
                writer.close();
                self.writer = null;
                self.result.log = .{ .failed = err };
                return;
            };
            self.result.log = .written;
        }
    }

    pub fn finish(self: *Capture) void {
        if (self.writer) |*writer| writer.close();
        if (self.matcher) |matcher| {
            matcher.finish();
            self.result.matched = matcher.matched;
        }
    }
};
