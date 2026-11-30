//! What the host gives the engine: fx, or the dev lab. Everything else
//! the host does it does through the engine's API and events: showing input
//! forms, opening sign-in URLs, and rendering status.

const http = @import("io/http.zig");

pub const Host = struct {
    context: *anyopaque,
    /// Loads the trusted roots a server's client needs before a TLS
    /// request. Null uses the system store alone.
    prepare_tls: ?http.PrepareTls = null,
    /// Whether this exact tool call may run. Asked once per call,
    /// before anything about it is sent or any server starts for it. The
    /// tool's description and annotations are the server's, untrusted.
    allow: *const fn (context: *anyopaque, server: []const u8, tool: []const u8, arguments: ?[]const u8) bool,
    /// A line a server's process wrote to stderr, for logs only.
    /// Called from that server's reader task, so it must be safe
    /// to call from any thread, and it must not block for long.
    log: *const fn (context: *anyopaque, server: []const u8, line: []const u8) void,
    /// Called when `Engine` destroys a server slot after its process stopped
    /// (retired on reload, or engine deinit), with `Config.host_tag`.
    slot_destroyed: ?*const fn (context: *anyopaque, host_tag: u64) void = null,
};
