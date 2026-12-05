//! Where a session's turn sends its messages: every client of the session,
//! each in the version its capabilities take. The fx host's audience of
//! clients implements it (`sessionSink` in `src/acp/server.zig`), and the
//! turn's senders in `turn_updates.zig` and `src/acp/prompt.zig` reach the
//! clients only through it.
//! A sender holds the sink for one message, with the questions it asks about
//! the clients while it builds that message.
const std = @import("std");
const sh_fx = @import("../fx/sh_fx.zig");
const jsonrpc = @import("../jsonrpc.zig");
const connection = @import("connection.zig");

const Allocator = std.mem.Allocator;
const ConnectionId = connection.ConnectionId;

/// Which clients take a message's `with` params. The others take `without`.
pub const Need = union(enum) {
    /// Every member takes `with`.
    none,
    /// A member takes `with` when it lists this extension.
    extension: sh_fx.Extension,
    /// A member takes `with` when its client shows ACP notices.
    notices,
    /// A member takes `with` when it lists ACP's `session.compaction` capability.
    compaction,
    /// A prompt chunk: a member takes `with` when its listing of `sh.fx/sessionClients` is
    /// `listed`, and it is not `sender`, the connection that sent the prompt.
    prompt_chunk: struct { listed: bool, sender: ?ConnectionId },
    /// A steer chunk: a member takes `with` when its listing of `sh.fx/sessionClients` is
    /// `listed`, and its `sh.fx/steerInput` is `steer_input`.
    steer_chunk: struct { listed: bool, steer_input: bool },
    /// A context notice's text: a member that does not show notices takes `with` when its listing of
    /// `sh.fx/contextNotice` is `listed` and its listing of `sh.fx/fxText` is `fx_text`.
    context_text: struct { listed: bool, fx_text: bool },
    /// fx's own text that a member shows as a notice or reads as a message: a member takes `with`
    /// when it shows notices as `notices` says and its listing of `sh.fx/fxText` is `listed`.
    fx_text_notice: struct { notices: bool, listed: bool },
    /// A tool card: a member takes `with` when its listing of `sh.fx/toolCall` is `tool_call` and
    /// it takes the card's presentation as `presentation` says. Only a member that lists
    /// `sh.fx/toolCall` takes the presentation, and only when it also lists `sh.fx/toolPresentation`.
    tool_card: struct { tool_call: bool, presentation: bool },
    /// A member takes `with` unless it is `sender`, the connection that sent the
    /// prompt, which sees its own prompt in its own client.
    except_sender: ConnectionId,
};

/// A user chunk that fx sends to the other clients: a prompt's text or image, or a steer.
pub const UserChunk = struct {
    /// The connection that sent the prompt or the steer. A listing client gets it as `sh.fx/client`.
    /// Null for a host's steer.
    sender: ?ConnectionId,
    message_id: []const u8,
    content: Content,

    pub const Content = union(enum) {
        text: []const u8,
        image: struct { media_type: []const u8, bytes: []const u8 },
        steer: struct { text: []const u8, request_id: ?jsonrpc.RequestId, input_id: ?[]const u8 },
    };

    /// The bytes the chunk holds, which the running copy counts against its limit.
    pub fn size(self: UserChunk) usize {
        return self.message_id.len + switch (self.content) {
            .text => |text| text.len,
            .image => |image| image.media_type.len + image.bytes.len,
            .steer => |steer| steer.text.len + (if (steer.input_id) |id| id.len else 0),
        };
    }
};

pub const Sink = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        hold: *const fn (context: *anyopaque) void,
        release: *const fn (context: *anyopaque) void,
        deliver: *const fn (context: *anyopaque, alloc: Allocator, method: []const u8, need: Need, with: []const u8, without: ?[]const u8) anyerror!void,
        write_each: *const fn (context: *anyopaque, alloc: Allocator, method: []const u8, need: Need, with: []const u8, without: ?[]const u8) anyerror!void,
        deliver_user_chunk: *const fn (context: *anyopaque, alloc: Allocator, session_id: []const u8, chunk: UserChunk) anyerror!usize,
        keep_progress: *const fn (context: *anyopaque, params: []const u8) void,
        any_lists: *const fn (context: *anyopaque, extension: sh_fx.Extension) bool,
        lacks: *const fn (context: *anyopaque, need: Need) bool,
        reached_nobody: *const fn (context: *anyopaque) bool,
    };

    /// Takes the sink, so no other sender's message comes between this
    /// sender's questions and its message. Give it back with `Held.release`.
    pub fn hold(self: Sink) Held {
        self.vtable.hold(self.context);
        return .{ .sink = self };
    }
};

/// A sink a sender holds.
pub const Held = struct {
    sink: Sink,

    /// Sends one message to every client: `with` to each client `need` covers, `without` to the
    /// others (none when it is null). The turn keeps it, so a client that joins the turn later
    /// sees it in its own version.
    pub fn deliver(self: Held, alloc: Allocator, method: []const u8, need: Need, with: []const u8, without: ?[]const u8) !void {
        return self.sink.vtable.deliver(self.sink.context, alloc, method, need, with, without);
    }

    /// Sends one message as `deliver` does, but nothing keeps it for a client that joins later.
    pub fn writeEach(self: Held, alloc: Allocator, method: []const u8, need: Need, with: []const u8, without: ?[]const u8) !void {
        return self.sink.vtable.write_each(self.sink.context, alloc, method, need, with, without);
    }

    /// Sends a prompt's or a steer's chunk to the clients that take it, each in its version, and
    /// keeps it for a client that joins later. Returns how many versions it built.
    pub fn deliverUserChunk(self: Held, alloc: Allocator, session_id: []const u8, chunk: UserChunk) !usize {
        return self.sink.vtable.deliver_user_chunk(self.sink.context, alloc, session_id, chunk);
    }

    /// Keeps the turn's latest progress for a client that joins later. Nothing is sent.
    pub fn keepProgress(self: Held, params: []const u8) void {
        self.sink.vtable.keep_progress(self.sink.context, params);
    }

    /// Whether some client lists `extension`.
    pub fn anyLists(self: Held, extension: sh_fx.Extension) bool {
        return self.sink.vtable.any_lists(self.sink.context, extension);
    }

    /// Whether some client does not take `need`.
    pub fn lacks(self: Held, need: Need) bool {
        return self.sink.vtable.lacks(self.sink.context, need);
    }

    /// Whether the message just sent reached no client, because every client closed its output.
    pub fn reachedNobody(self: Held) bool {
        return self.sink.vtable.reached_nobody(self.sink.context);
    }

    pub fn release(self: Held) void {
        self.sink.vtable.release(self.sink.context);
    }
};
