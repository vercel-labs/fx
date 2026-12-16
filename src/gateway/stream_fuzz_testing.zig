//! Generated provider streams for the stream fuzz tests: text the provider
//! cuts into events at generated points, written as SSE events, and read back
//! through a buffer of generated size.
const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");
const Allocator = std.mem.Allocator;

/// Whole characters of generated text: JSON escapes and UTF-8 of every
/// length. Providers cut text only between characters, since each event is
/// its own JSON document.
const characters = [_][]const u8{ "a", "Z", "0", " ", "\n", "\t", "\"", "\\", "/", "{", "\u{e9}", "\u{4e2d}", "\u{1f600}" };

/// Text made of generated characters, and the offsets where the provider
/// starts a new event.
pub const Text = struct {
    text: std.ArrayList(u8) = .empty,
    cuts: std.ArrayList(usize) = .empty,

    /// Appends `prefix`, generated characters, and `suffix`. With
    /// `json_escaped`, the characters are written as the inside of a JSON
    /// string, and cuts may fall inside an escape sequence, as they can in
    /// streamed tool arguments.
    pub fn generate(self: *Text, alloc: Allocator, smith: *std.testing.Smith, prefix: []const u8, suffix: []const u8, json_escaped: bool) !void {
        try self.text.appendSlice(alloc, prefix);
        for (0..smith.valueRangeAtMost(u8, 0, 24)) |_| {
            try self.maybeCut(alloc, smith);
            const character = characters[smith.index(characters.len)];
            const escaped: ?[]const u8 = if (!json_escaped) null else switch (character[0]) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\t' => "\\t",
                else => null,
            };
            const sequence = escaped orelse {
                try self.text.appendSlice(alloc, character);
                continue;
            };
            try self.text.append(alloc, sequence[0]);
            try self.maybeCut(alloc, smith);
            try self.text.appendSlice(alloc, sequence[1..]);
        }
        try self.maybeCut(alloc, smith);
        try self.text.appendSlice(alloc, suffix);
    }

    fn maybeCut(self: *Text, alloc: Allocator, smith: *std.testing.Smith) !void {
        const len = self.text.items.len;
        if (len == 0 or (self.cuts.items.len > 0 and self.cuts.items[self.cuts.items.len - 1] == len)) return;
        if (smith.boolWeighted(1, 2)) try self.cuts.append(alloc, len);
    }

    /// The text between consecutive cuts. Never empty unless the text is.
    pub fn pieces(self: Text, alloc: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        for (self.cuts.items) |cut| {
            try out.append(alloc, self.text.items[start..cut]);
            start = cut;
        }
        try out.append(alloc, self.text.items[start..]);
        return out.items;
    }
};

/// Writes one SSE event whose data is `fmt` with `piece` as its only
/// argument, written as a JSON string. Sometimes writes a heartbeat comment
/// first, as providers do.
pub fn appendEvent(wire: *std.Io.Writer, smith: *std.testing.Smith, comptime fmt: []const u8, piece: []const u8) !void {
    if (smith.boolWeighted(1, 7)) try wire.writeAll(": ping\n\n");
    try wire.writeAll("data: ");
    try wire.print(fmt, .{std.json.fmt(piece, .{})});
    try wire.writeAll("\n\n");
}

/// A read buffer of generated size, so the network delivers the stream in
/// pieces of any size.
pub fn readBuffer(alloc: Allocator, smith: *std.testing.Smith) ![]u8 {
    return alloc.alloc(u8, smith.valueRangeAtMost(u8, 1, 64));
}

/// Collects the content and reasoning a provider streams, through either its
/// callbacks or an event sink.
pub const Deltas = struct {
    alloc: Allocator,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    /// Set when a delta could not be kept, which fails the test.
    failed: bool = false,

    pub fn onContent(context: *anyopaque, chunk: []const u8) void {
        const self: *Deltas = @ptrCast(@alignCast(context));
        self.append(&self.content, chunk);
    }

    pub fn onReasoning(context: *anyopaque, chunk: []const u8) void {
        const self: *Deltas = @ptrCast(@alignCast(context));
        self.append(&self.reasoning, chunk);
    }

    pub fn sink(self: *Deltas) stream_provider.EventSink {
        return .{ .context = self, .emit_fn = emit };
    }

    fn emit(context: *anyopaque, event: stream_provider.Event) void {
        switch (event) {
            .content_delta => |chunk| onContent(context, chunk),
            .reasoning_delta => |chunk| onReasoning(context, chunk),
            else => {},
        }
    }

    fn append(self: *Deltas, list: *std.ArrayList(u8), chunk: []const u8) void {
        list.appendSlice(self.alloc, chunk) catch {
            self.failed = true;
        };
    }

    /// Checks that the streamed deltas rejoin into exactly the generated text.
    pub fn expectEqual(self: Deltas, content: []const u8, reasoning: []const u8) !void {
        try std.testing.expect(!self.failed);
        try std.testing.expectEqualStrings(content, self.content.items);
        try std.testing.expectEqualStrings(reasoning, self.reasoning.items);
    }
};

/// Checks that the completion holds exactly the generated `read_file` call,
/// or no call when none was streamed.
pub fn expectToolCall(calls: []const types.ToolCall, streamed: bool, id: []const u8, arguments: []const u8) !void {
    if (!streamed) return std.testing.expectEqual(@as(usize, 0), calls.len);
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings(id, calls[0].id);
    try std.testing.expectEqualStrings("read_file", calls[0].name);
    try std.testing.expectEqualStrings(arguments, calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, calls[0].argument_integrity);
}

/// The key the fuzz tests' requests send. Generated filler never holds a
/// byte of it (`heldKeyText`), so a piece of it in an error is a leak.
pub const held_key = "QZJX0VWKY7HQ8PMB3RTF";

/// A second held secret inside `held_key`, as a custom connection's header
/// value can sit inside its token. Masked first, it must not leave the
/// outer bytes of `held_key`, which are longer than a piece
/// (`expectNoPieceOf`).
pub const inner_key = held_key[6..14];

/// Error text that quotes `held_key` whole at generated points: generated
/// filler of printable bytes and whitespace, read from a slice of at most
/// `max_filler` bytes, with up to three copies of the key put between its
/// bytes. The filler never holds a byte of the key, so it holds no `0`
/// either, and no `\u` escape in it can spell a byte of the key.
pub fn heldKeyText(alloc: Allocator, smith: *std.testing.Smith, max_filler: usize) ![]u8 {
    const raw = try alloc.alloc(u8, max_filler);
    const filler = raw[0..smith.slice(raw)];
    for (filler) |*byte| byte.* = fillerByte(byte.*);
    var at: [3]usize = undefined;
    const copies = at[0..smith.valueRangeAtMost(u8, 0, at.len)];
    for (copies) |*point| point.* = smith.valueRangeAtMost(u32, 0, @intCast(filler.len));
    sort_utils.sort(usize, copies, {}, std.sort.asc(usize));
    var text: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    for (copies) |point| {
        try text.appendSlice(alloc, filler[start..point]);
        try text.appendSlice(alloc, held_key);
        start = point;
    }
    try text.appendSlice(alloc, filler[start..]);
    return text.items;
}

/// A generated byte as filler: whitespace from the top of the range, so long
/// runs of it come up, else a printable byte, with each byte of `held_key`
/// read as `.`.
fn fillerByte(byte: u8) u8 {
    const filler: u8 = switch (byte) {
        0xfd => '\t',
        0xfe => '\n',
        0xff => '\r',
        0xc0...0xfc => ' ',
        else => 0x21 + byte % 94,
    };
    return if (std.mem.findScalar(u8, held_key, filler) != null) '.' else filler;
}

/// The fewest bytes in a row of a secret that count as a piece of it.
const piece_bytes = 4;

/// Fails when `text` holds `piece_bytes` or more bytes in a row of `secret`.
/// The failure names only the byte of `text` where the piece starts, as
/// `expected null, found <byte>`, so it shows none of the secret.
pub fn expectNoPieceOf(text: []const u8, secret: []const u8) !void {
    if (secret.len < piece_bytes) return;
    for (0..secret.len - piece_bytes + 1) |start| {
        try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, text, secret[start..][0..piece_bytes]));
    }
}
